import { betterAuth } from 'better-auth';
import type { Context, Next } from 'hono';
import { getPool, query, runWithRequestUser } from './db.js';
import { logSafeError } from './logSafeError.js';

export interface AuthUser {
  id: string;
  email: string;
  name: string;
  image?: string | null;
}

export type AppEnv = {
  Variables: {
    user: AuthUser;
  };
};

const authSecret = process.env.BETTER_AUTH_SECRET;
if (!authSecret?.trim() || Buffer.byteLength(authSecret, 'utf8') < 32) {
  throw new Error('BETTER_AUTH_SECRET deve estar configurado com pelo menos 32 bytes.');
}

let authInstance: ReturnType<typeof createAuth> | null = null;

function createAuth() {
  const isProduction = process.env.NODE_ENV === 'production';
  const productionOrigin = 'https://educacao-eficiente.vercel.app';
  const baseURL =
    process.env.BETTER_AUTH_URL ||
    (process.env.VERCEL_URL ? `https://${process.env.VERCEL_URL}` : undefined) ||
    (isProduction ? productionOrigin : 'http://localhost:5173');

  const googleClientId = process.env.GOOGLE_CLIENT_ID;
  const googleClientSecret = process.env.GOOGLE_CLIENT_SECRET;

  return betterAuth({
    database: getPool(),
    baseURL,
    secret: authSecret,
    logger: {
      log: (level, _message, ...args: unknown[]) => {
        if (level === 'error' || level === 'warn') {
          logSafeError('Better Auth', args.find((arg) => arg instanceof Error), { level });
        }
      },
    },
    trustedOrigins: (request) => {
      const origins = new Set([baseURL, productionOrigin]);
      if (!isProduction) {
        origins.add('http://localhost:5173');
        origins.add('http://localhost:4173');
        const origin = request?.headers.get('origin');
        if (origin && /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(origin)) {
          origins.add(origin);
        }
      }
      return [...origins];
    },
    emailAndPassword: {
      enabled: true,
      minPasswordLength: 6,
      autoSignIn: true,
    },
    socialProviders:
      googleClientId && googleClientSecret
        ? {
            google: {
              clientId: googleClientId,
              clientSecret: googleClientSecret,
            },
          }
        : undefined,
    databaseHooks: {
      user: {
        create: {
          after: async (user) => {
            try {
              const name = user.name?.trim() || user.email?.split('@')[0] || 'Estudante';
              await runWithRequestUser(user.id, () =>
                query(
                  `insert into public.profiles (id, name, avatar_url)
                   values ($1, $2, $3)
                   on conflict (id) do nothing`,
                  [user.id, name, user.image ?? null],
                ),
              );
            } catch (err) {
              logSafeError('Failed to auto-create profile', err);
            }
          },
        },
      },
    },
  });
}

export function getAuth() {
  if (!authInstance) authInstance = createAuth();
  return authInstance;
}

export async function getOptionalUser(c: Context): Promise<AuthUser | null> {
  try {
    const session = await getAuth().api.getSession({ headers: c.req.raw.headers });
    if (!session?.user) return null;
    return {
      id: session.user.id,
      email: session.user.email,
      name: session.user.name,
      image: session.user.image ?? null,
    };
  } catch {
    return null;
  }
}

export async function requireAuth(c: Context<AppEnv>, next: Next) {
  const user = await getOptionalUser(c);
  if (!user) {
    return c.json({ error: 'Sessão expirada ou não autenticada. Faça login novamente.' }, 401);
  }
  c.set('user', user);
  await runWithRequestUser(user.id, next);
}
