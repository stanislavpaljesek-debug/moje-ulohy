/** Overenie interného volania (pg_cron, administrácia) zdieľaným tajomstvom v hlavičke. */
export function isInternalCall(req: Request, secret: string | undefined): boolean {
  if (!secret) return false;
  const got = req.headers.get("x-internal-secret") ?? "";
  if (got.length !== secret.length) return false;
  let diff = 0;
  for (let i = 0; i < got.length; i++) diff |= got.charCodeAt(i) ^ secret.charCodeAt(i);
  return diff === 0;
}

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });
}
