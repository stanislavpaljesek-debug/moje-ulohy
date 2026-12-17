export function requireEnv(name: string): string {
  const v = Deno.env.get(name);
  if (!v) throw new Error(`Chýba premenná prostredia ${name}`);
  return v;
}
