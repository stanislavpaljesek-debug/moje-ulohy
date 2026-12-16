import { assertEquals } from "jsr:@std/assert@1";
import { type OutboxItem, type OutboxStore, processOutbox } from "./outbox.ts";

function item(id: number, target: OutboxItem["target"]): OutboxItem {
  return { id, owner_id: "u", target, entity: "task", entity_id: `t${id}`, action: "upsert", payload: {}, attempts: 1 };
}

function memoryStore(items: OutboxItem[]) {
  const done: number[] = [];
  const failed: Array<[number, string]> = [];
  const store: OutboxStore = {
    claim: async (limit) => items.slice(0, limit),
    complete: async (id) => { done.push(id); },
    fail: async (id, err) => { failed.push([id, err]); },
  };
  return { store, done, failed };
}

Deno.test("úspešná položka sa označí ako dokončená", async () => {
  const { store, done, failed } = memoryStore([item(1, "calendar")]);
  const r = await processOutbox(store, { calendar: async () => {} });
  assertEquals(r, { claimed: 1, done: 1, failed: 0, errors: [] });
  assertEquals(done, [1]);
  assertEquals(failed, []);
});

Deno.test("chyba handlera nepreruší ostatné položky", async () => {
  const { store, done, failed } = memoryStore([item(1, "calendar"), item(2, "fcm")]);
  const r = await processOutbox(store, {
    calendar: async () => { throw new Error("Google 503"); },
    fcm: async () => {},
  });
  assertEquals(r.done, 1);
  assertEquals(r.failed, 1);
  assertEquals(done, [2]);
  assertEquals(failed, [[1, "Google 503"]]);
});

Deno.test("chýbajúci handler = chyba s odložením, nie strata položky", async () => {
  const { store, failed } = memoryStore([item(3, "webpush")]);
  const r = await processOutbox(store, {});
  assertEquals(r.failed, 1);
  assertEquals(failed[0][0], 3);
});
