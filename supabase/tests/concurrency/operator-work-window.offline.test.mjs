import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { acquireWorkerWindow, exerciseWorkerHeartbeats } from "./operator-work-window.mjs";

const user = "00000000-0000-4000-8000-000000000001";
const operator = "00000000-0000-4000-8000-000000000002";
const token = "00000000-0000-4000-8000-000000000003";
const grant = { acquired: true, user_id: user, window_token: token };
const nextToken = "00000000-0000-4000-8000-000000000004";
const replacement = { ...grant, window_token: nextToken };

// Model independent psql connections. COMMIT discards request-local settings.
function connection({
  available = true,
  latest = "20261217112000",
  reply = grant,
  onHeartbeat,
} = {}) {
  let active = false;
  let header;
  const events = [];
  return {
    events,
    async ok(sql) {
      if (sql.startsWith("BEGIN;")) {
        assert.equal(active, false);
        assert.match(sql, /SET LOCAL ROLE authenticated/);
        const [, claims] = sql.match(/SET LOCAL request\.jwt\.claims='([^']+)'/) ?? [];
        assert.deepEqual(JSON.parse(claims), { sub: user, role: "authenticated" });
        active = true;
      }
      assert.ok(active);
      if (sql.includes("request.headers")) {
        const [, json] = sql.match(/SET LOCAL "?request\.headers"?\s*=\s*'([^']+)'/) ?? [];
        header = JSON.parse(json)["x-operator-window"];
        events.push(["header", header]);
      }
      if (sql === "COMMIT;" || sql === "ROLLBACK;") {
        active = false;
        header = undefined;
        events.push([sql === "COMMIT;" ? "commit" : "rollback"]);
      }
    },
    async query(sql) {
      assert.ok(active);
      assert.equal(sql, "SELECT public.operator_heartbeat();");
      events.push(["denied-heartbeat", header]);
      return { failed: "true", sqlstate: "42501", message: "operator_work_window_required" };
    },
    async json(sql) {
      if (sql.includes("to_regprocedure")) {
        assert.match(sql, /public\.acquire_operator_work_window\(\)/);
        assert.match(sql, /supabase_migrations\.schema_migrations/);
        return { available, latest };
      }
      assert.ok(active);
      if (sql.includes("auth.uid()")) return { role: "authenticated", uid: user };
      if (sql === "SELECT public.acquire_operator_work_window();") {
        events.push(["acquire", header]);
        if (reply instanceof Error) throw reply;
        return reply;
      }
      if (sql.includes("public.release_operator_work_window()")) {
        assert.equal(sql, "SELECT to_json(public.release_operator_work_window());");
        events.push(["release", header]);
        return false;
      }
      assert.equal(sql, "SELECT public.operator_heartbeat();");
      events.push(["heartbeat", header]);
      await onHeartbeat?.();
      return { operator_id: operator, presence_status: "online" };
    },
  };
}

test("a retry begins a fresh authenticated transaction with the same issued capability", async () => {
  const session = connection();
  const worker = await acquireWorkerWindow(session, user);
  for (let request = 0; request < 2; request++) {
    await worker.begin(session);
    await session.ok("COMMIT;");
  }
  assert.deepEqual(session.events, [
    ["acquire", undefined],
    ["commit"],
    ["header", token],
    ["commit"],
    ["header", token],
    ["commit"],
  ]);
});

test("a replacement revokes the old connection before two heartbeats for the new owner", async () => {
  let inFlight = 0;
  let peak = 0;
  const onHeartbeat = async () => {
    peak = Math.max(peak, ++inFlight);
    await setImmediate();
    inFlight--;
  };
  const first = connection({ onHeartbeat });
  const second = connection({ reply: replacement, onHeartbeat });
  await exerciseWorkerHeartbeats(first, second, user, operator);
  assert.equal(peak, 2, "both requests must be in flight before either completes");
  const liveRequest = [["header", nextToken], ["heartbeat", nextToken], ["commit"]];
  assert.deepEqual(first.events, [
    ["acquire", undefined],
    ["commit"],
    ["header", token],
    ["release", token],
    ["denied-heartbeat", token],
    ["rollback"],
    ...liveRequest,
  ]);
  assert.deepEqual(second.events, [["acquire", undefined], ["commit"], ...liveRequest]);
});

test("a reused, refused, malformed or wrong-user takeover fails before either heartbeat", async () => {
  for (const reply of [
    grant,
    { acquired: false },
    { acquired: false, window_token: token },
    { ...replacement, user_id: operator },
    { ...replacement, window_token: "invalid" },
    {},
  ]) {
    const first = connection();
    const second = connection({ reply });
    await assert.rejects(exerciseWorkerHeartbeats(first, second, user, operator), /grant/);
    assert.ok(![...first.events, ...second.events].some(([name]) => name.includes("heartbeat")));
  }
});

test("only pre-window stages may lack the RPC; an installed RPC is always exercised", async () => {
  const old = { available: false, latest: "20261019071718" };
  const first = connection(old);
  const second = connection(old);
  await exerciseWorkerHeartbeats(first, second, user, operator);
  for (const session of [first, second]) {
    assert.deepEqual(session.events, [["heartbeat", undefined], ["commit"]]);
  }
  for (const latest of [null, "20261217090000", "20261217103500"]) {
    await assert.rejects(acquireWorkerWindow(connection({ available: false, latest }), user));
  }
  const staged = connection({ latest: old.latest });
  await acquireWorkerWindow(staged, user);
  assert.deepEqual(staged.events, [["acquire", undefined], ["commit"]]);
});

test("a busy, malformed or wrong-user grant cannot silently select legacy mode", async () => {
  for (const reply of [
    { acquired: false },
    { ...grant, user_id: operator },
    { ...grant, window_token: "invalid" },
    null,
  ]) {
    await assert.rejects(acquireWorkerWindow(connection({ reply }), user), /grant/);
  }
});

test("an installed RPC failure is not a legacy stage, even with an older inventory", async () => {
  const session = connection({ latest: "20261019071718", reply: new Error("permission denied") });
  await assert.rejects(acquireWorkerWindow(session, user), /permission denied/);
  assert.deepEqual(session.events, [["acquire", undefined]]);
});
