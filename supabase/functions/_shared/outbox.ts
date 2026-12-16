/** Spracovanie outboxu oddelené od Supabase, aby sa dalo testovať bez siete. */

export type OutboxItem = {
  id: number;
  owner_id: string;
  target: "calendar" | "fcm" | "webpush";
  entity: string;
  entity_id: string;
  action: "upsert" | "delete" | "notify";
  payload: Record<string, unknown>;
  attempts: number;
};

export type Handler = (item: OutboxItem) => Promise<void>;

export interface OutboxStore {
  claim(limit: number): Promise<OutboxItem[]>;
  complete(id: number): Promise<void>;
  fail(id: number, error: string): Promise<void>;
}

export class NotConfiguredError extends Error {}

export type RunResult = { claimed: number; done: number; failed: number; errors: string[] };

export async function processOutbox(
  store: OutboxStore,
  handlers: Partial<Record<OutboxItem["target"], Handler>>,
  limit = 20,
): Promise<RunResult> {
  const items = await store.claim(limit);
  const result: RunResult = { claimed: items.length, done: 0, failed: 0, errors: [] };
  for (const item of items) {
    const handler = handlers[item.target];
    try {
      if (!handler) throw new NotConfiguredError(`Cieľ ${item.target} ešte nie je nakonfigurovaný`);
      await handler(item);
      await store.complete(item.id);
      result.done++;
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      await store.fail(item.id, msg);
      result.failed++;
      result.errors.push(`#${item.id}: ${msg}`);
    }
  }
  return result;
}
