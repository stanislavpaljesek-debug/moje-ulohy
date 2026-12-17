import { adminClient } from "../_shared/admin.ts";
import { json } from "../_shared/auth.ts";

Deno.serve(async () => {
  const started = Date.now();
  const { error } = await adminClient().from("sync_logs").select("id", { head: true, count: "exact" }).limit(1);
  return json({ ok: !error, db: error ? error.message : "ok", ms: Date.now() - started }, error ? 503 : 200);
});
