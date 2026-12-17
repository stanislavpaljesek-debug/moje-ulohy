import { adminClient } from "../_shared/admin.ts";
import { isInternalCall, json } from "../_shared/auth.ts";
import { type OutboxItem, type OutboxStore, processOutbox } from "../_shared/outbox.ts";

// Spúšťa pg_cron každú minútu (pozri supabase/deploy/cron.sql). Handlery pribudnú v etape 3 (kalendár) a 4 (FCM).
Deno.serve(async (req) => {
  if (!isInternalCall(req, Deno.env.get("INTERNAL_CRON_SECRET"))) return json({ error: "unauthorized" }, 401);
  const db = adminClient();
  const started = new Date().toISOString();

  const store: OutboxStore = {
    async claim(limit) {
      const { data, error } = await db.rpc("outbox_claim", { p_limit: limit });
      if (error) throw new Error(error.message);
      return (data ?? []) as OutboxItem[];
    },
    async complete(id) {
      const { error } = await db.rpc("outbox_complete", { p_id: id });
      if (error) throw new Error(error.message);
    },
    async fail(id, msg) {
      const { error } = await db.rpc("outbox_fail", { p_id: id, p_error: msg });
      if (error) throw new Error(error.message);
    },
  };

  try {
    const r = await processOutbox(store, {});
    if (r.claimed > 0) {
      await db.from("sync_logs").insert({
        subsystem: "system", direction: "out", started_at: started, finished_at: new Date().toISOString(),
        status: r.failed ? "warning" : "ok", items_out: r.done, details: r,
      });
    }
    return json(r);
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    await db.from("sync_logs").insert({ subsystem: "system", direction: "out", status: "error", error_message: msg });
    return json({ error: msg }, 500);
  }
});
