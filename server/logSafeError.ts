type LogMeta = Readonly<Record<string, string | number | boolean>>;

// A metadata field must come from the application, never from request or provider data.
export function logSafeError(context: string, err: unknown, meta?: LogMeta): void {
  const { code, status } =
    err && typeof err === 'object' ? (err as { code?: unknown; status?: unknown }) : {};
  console.error(context, {
    code: typeof code === 'string' && /^(?:[A-Z][A-Z0-9_]{1,39}|[0-9][A-Z0-9]{4})$/.test(code)
      ? code
      : undefined,
    status: typeof status === 'number' && Number.isInteger(status) && status >= 100 && status <= 599
      ? status
      : undefined,
    meta,
  });
}
