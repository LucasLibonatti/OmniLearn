import type { HttpBindings } from '@hono/node-server';
import { Hono } from 'hono';
import { isIP } from 'node:net';
import { getOptionalUser, type AppEnv } from '../auth.js';
import { getPool, query, queryOne, withUserContext } from '../db.js';
import { logSafeError } from '../logSafeError.js';

export const accountRoutes = new Hono<AppEnv>();

/** LGPD Art. 18, II e V: exportação estruturada em JSON de todos os dados pessoais do titular. */
accountRoutes.get('/export', async (c) => {
  const user = c.get('user');
  const [profile, subjects, materials, sessions, answers, achievements, supportMessages] = await Promise.all([
    queryOne(
      `select id, name, xp, streak, last_study_date, daily_goal, terms_version, terms_accepted_at, privacy_accepted_at, created_at
       from public.profiles where id = $1`,
      [user.id],
    ),
    query(`select id, name, topic, archived, created_at from public.subjects where user_id = $1 order by created_at desc`, [
      user.id,
    ]),
    query(
      `select id, subject_id, file_name, pages, status, char_count, created_at from public.materials where user_id = $1 order by created_at desc`,
      [user.id],
    ),
    query(
      `select id, subject_id, mode, topic_filter, planned_questions, minutes, started_at, finished_at, correct, total, xp_gained
       from public.sessions where user_id = $1 order by started_at desc`,
      [user.id],
    ),
    query(
      `select id, question_id, session_id, correct, xp_gained, attempt_text, time_ms, answered_at
       from public.answers where user_id = $1 order by answered_at desc`,
      [user.id],
    ),
    query(
      `select ua.achievement_id, a.title, ua.unlocked_at
       from public.user_achievements ua
       join public.achievements a on a.id = ua.achievement_id
       where ua.user_id = $1`,
      [user.id],
    ),
    query(
      `select id, subject, message, created_at
       from public.support_messages
       where user_id = $1
       order by created_at desc`,
      [user.id],
    ),
  ]);

  return c.json({
    exported_at: new Date().toISOString(),
    service: 'OmniLearn',
    legal_basis: 'LGPD — Art. 18, II e V (Acesso e Portabilidade)',
    user: { id: user.id, name: user.name, email: user.email },
    profile,
    subjects,
    materials,
    sessions,
    answers,
    achievements,
    support_messages: supportMessages,
  });
});

/** LGPD Art. 18, VI: eliminação definitiva da conta e de TODOS os dados associados. */
accountRoutes.delete('/', async (c) => {
  const user = c.get('user');
  try {
    // O pool do Better Auth exclui o usuário e as FKs removem os dados de domínio.
    await getPool().query(`delete from public."user" where id = $1`, [user.id]);
    return c.json({ ok: true });
  } catch (err) {
    logSafeError('delete account error', err);
    return c.json({ error: 'Não foi possível excluir sua conta agora. Tente novamente.' }, 500);
  }
});

const SUPPORT_WINDOW_MS = 60_000;
const SUPPORT_REQUESTS_PER_WINDOW = 5;
const supportRequestsByIp = new Map<string, number[]>();
let nextSupportSweep = 0;
const SUPPORT_EMAIL = /^[a-z0-9!#$%&'*+\/=?^_`{|}~-]+(?:\.[a-z0-9!#$%&'*+\/=?^_`{|}~-]+)*@(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/i;

export const supportRoute = new Hono<{ Bindings: HttpBindings }>();

supportRoute.post('/', async (c) => {
  const address = process.env.VERCEL === '1'
    ? c.req.header('x-vercel-forwarded-for')
    : c.env?.incoming?.socket.remoteAddress;
  const ip = address && isIP(address) ? address : 'unknown';
  const now = Date.now();
  const cutoff = now - SUPPORT_WINDOW_MS;
  if (now >= nextSupportSweep) {
    for (const [key, timestamps] of supportRequestsByIp) {
      if (timestamps[timestamps.length - 1] <= cutoff) supportRequestsByIp.delete(key);
    }
    nextSupportSweep = now + SUPPORT_WINDOW_MS;
  }
  const timestamps = (supportRequestsByIp.get(ip) ?? []).filter((timestamp) => timestamp > cutoff);
  if (timestamps.length >= SUPPORT_REQUESTS_PER_WINDOW) {
    c.header('Retry-After', String(Math.ceil((timestamps[0] - cutoff) / 1000)));
    return c.json({ error: 'Muitas solicitações de suporte. Tente novamente em instantes.' }, 429);
  }
  timestamps.push(now);
  supportRequestsByIp.set(ip, timestamps);

  const user = await getOptionalUser(c);
  const body = (await c.req.json().catch(() => null)) as Record<string, unknown> | null;
  const message = typeof body?.message === 'string' ? body.message.trim() : '';
  if (message.length < 5) {
    return c.json({ error: 'Escreva um pouco mais sobre o que você precisa.' }, 400);
  }
  if (message.length > 5000) {
    return c.json({ error: 'Mensagem muito longa (máximo 5.000 caracteres).' }, 400);
  }
  const suppliedEmail = body?.email;
  const email = user?.email ?? (typeof suppliedEmail === 'string' ? suppliedEmail.trim() : '');
  if (
    (!user && suppliedEmail != null && typeof suppliedEmail !== 'string') ||
    (email && (email.length > 160 || email.indexOf('@') > 64 || !SUPPORT_EMAIL.test(email)))
  ) {
    return c.json({ error: 'Informe um e-mail válido.' }, 400);
  }
  await withUserContext(user?.id ?? null, (client) =>
    client.query(
      `insert into public.support_messages (user_id, name, email, subject, message)
       values ($1, $2, $3, $4, $5)`,
      [
        user?.id ?? null,
        (typeof body?.name === 'string' && body.name.trim().slice(0, 120)) || null,
        email || null,
        (typeof body?.subject === 'string' && body.subject.trim().slice(0, 160)) || null,
        message,
      ],
    ),
  );
  return c.json({ ok: true }, 201);
});
