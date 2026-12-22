import test from "node:test";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { openProbe } from "../../../../scripts/m252-rehearsal/delivery-probe.mjs";
import { preparePlan, runHeldUpgrade } from "../../../../scripts/m252-rehearsal/transaction.mjs";

const local = "http://127.0.0.1:63301";
const account = randomUUID();
const conversation = randomUUID();
const scope = { target: local, mode: "client", account, conversation };

test("an unrelated SQL session is neither mutated nor rolled back", async () => {
  const seen = [];
  await assert.rejects(
    runHeldUpgrade(
      async (q) => {
        seen.push(q);
        return "f";
      },
      [],
      {},
    ),
    /offline rehearsal session required/,
  );
  assert.equal(seen.length, 1);
  assert.match(seen[0], /^select current_database\(\)='cgate'/);
  assert.match(seen[0], /inet_server_addr\(\)='127\.0\.0\.1'/);
  assert.match(seen[0], /private\.cx_m252_lab/);
  assert.doesNotMatch(seen[0], /\b(?:rollback|commit|update|insert|delete)\b/i);
});

test("missing or substituted parser receipts stop the offline plan", async () => {
  assert.throws(() => preparePlan([]), /inventory/);
  const bad = Array.from({ length: 29 }, () => ({
    version: "0",
    name: "unexpected",
    statements: [],
  }));
  assert.throws(() => preparePlan(bad), /CLI reference/);
  const seen = [];
  await assert.rejects(
    runHeldUpgrade(
      async (q) => {
        seen.push(q);
        return "t";
      },
      bad,
      {},
    ),
    /CLI reference/,
  );
  assert.deepEqual(seen.slice(1), ["ROLLBACK;"]);
});

test("release operations share the guard even with autocommit and continue-on-error", () => {
  const handoff = readFileSync(
    new URL("../../../../scripts/m252-rehearsal/handoff.sql", import.meta.url),
    "utf8",
  )
    .replace(/^--.*$/gm, "")
    .trim();
  assert.match(handoff, /^DO \$handoff\$/);
  assert.match(handoff, /END \$handoff\$;\s*COMMIT;$/);
  const [block, rest] = handoff.split("END $handoff$;");
  assert.equal(rest.trim(), "COMMIT;");
  const guard = block.indexOf("offline migration holder only");
  assert.ok(
    guard > block.indexOf("private.cx_m252_lab()") && block.includes("private.cx_m252_lab()"),
  );
  for (const action of ["DROP EVENT TRIGGER", "DROP TRIGGER", "ALTER DATABASE", "cron.alter_job"]) {
    assert.ok(block.indexOf(action) > guard);
  }
});

test("observer rejects other targets, identities and shared clients before any subscription", async () => {
  const other = "https://example.invalid";
  const sdk = {
    supabaseUrl: local,
    getChannels: () => [],
    auth: { getUser: async () => ({ data: { user: { id: randomUUID() } } }) },
  };
  await assert.rejects(
    openProbe({ ...sdk, supabaseUrl: other }, { ...scope, target: other }),
    /wrong target/,
  );
  await assert.rejects(openProbe({ ...sdk, supabaseUrl: other }, scope), /wrong target/);
  await assert.rejects(openProbe({ ...sdk, getChannels: () => [{}] }, scope), /separate observer/);
  await assert.rejects(openProbe(sdk, { ...scope, mode: "unknown" }), /unknown mode/);
  await assert.rejects(openProbe(sdk, scope), /wrong account/);
});

test("an authorized read alone or a repeated signal cannot prove delivery", async () => {
  const id = randomUUID();
  let receive;
  const observer = await openProbe(
    {
      supabaseUrl: local,
      getChannels: () => [],
      auth: { getUser: async () => ({ data: { user: { id: account } } }) },
      channel(topic, { config }) {
        assert.equal(topic, "client-chat:" + account + ":" + conversation);
        assert.equal(config.private, true);
        return {
          on(type, { event }, callback) {
            assert.equal(type, "broadcast");
            assert.equal(event, "INSERT");
            receive = callback;
          },
          subscribe(cb) {
            cb("SUBSCRIBED");
          },
        };
      },
      from(table) {
        assert.equal(table, "messages");
        return {
          select: () => ({
            eq: (field, value) => {
              assert.equal(field, "id");
              assert.equal(value, id);
              return {
                eq: (key, filter) => {
                  assert.equal(key, "conversation_id");
                  assert.equal(filter, conversation);
                  return { data: [{ id }] };
                },
              };
            },
          }),
        };
      },
    },
    scope,
  );
  await assert.rejects(observer.confirm(id), /missing or repeated/);
  receive({ payload: { id } });
  assert.deepEqual(await observer.confirm(id), { authorized: true, signals: 1 });
  receive({ payload: { id } });
  await assert.rejects(observer.confirm(id), /missing or repeated/);
});
