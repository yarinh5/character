import assert from "node:assert/strict";
import test from "node:test";
import { evaluate, localRpc, routeAlerts } from "./support-failure-alerts.mjs";

const now = Date.parse("2026-12-12T12:06:00Z");
const owner = "00000000-0000-4000-8000-000000000001";
const deputy = "00000000-0000-4000-8000-000000000002";
const record = (verb, path, code, age = 1) =>
  `${new Date(now - age).toISOString()} 172.17.0.2 - - [12/Dec/2026:12:05:59 +0000] "${verb} ${path} HTTP/1.1" ${code} 42 "-" "test"`;
const failure = record("POST", "/rest/v1/rpc/send_client_message", 504);

test("groups only recent access records and emits no paths, tokens, identities or content", async () => {
  const media = record(
    "PUT",
    "/storage/v1/object/upload/sign/client-media/private.jpg?token=secret",
    503,
  );
  const auth = record("GET", "/auth/v1/verify?token=secret", 502);
  const alerts = await evaluate(
    [
      failure,
      failure,
      record("POST", "/rest/v1/rpc/send_operator_message", 500),
      auth,
      auth,
      record("POST", "/auth/v1/signup", 503),
      media,
      media,
      record("POST", "/functions/v1/client-media-finalize", 409),
      record("POST", "/auth/v1/signup", 500, 300_000),
      record("POST", "/auth/v1/signup", 500, -10),
    ],
    now,
  );
  assert.deepEqual(
    alerts,
    ["send", "verification", "media"].map((signal) => ({ signal, count: 3, windowEnd: now })),
  );
});

test("does not page for normal denials, preflights, unmonitored routes or an isolated error", async () => {
  const lines = [
    failure,
    failure,
    record("POST", "/rest/v1/rpc/send_client_message", 402),
    record("POST", "/rest/v1/rpc/send_operator_message", 403),
    record("POST", "/functions/v1/client-media-upload-intent", 409),
    record("GET", "/auth/v1/verify?token=expired", 400),
    record("OPTIONS", "/functions/v1/client-media-finalize", 503),
    record("GET", "/other", 500) + ' "POST /rest/v1/rpc/send_client_message HTTP/1.1" 500 ',
  ];
  assert.deepEqual(await evaluate(lines, now), []);
  await assert.rejects(evaluate(["upstream unavailable"], now), /no_recent_gateway_records/);
});

test("media viewing counts upstream failures, not expired URLs or denied access", async () => {
  const path = "/storage/v1/object/sign/client-media/private.webp?token=secret";
  const alerts = await evaluate(
    [
      record("POST", "/functions/v1/media-view-url", 503),
      record("GET", path, 502),
      record("GET", path, 500),
      record("GET", path, 400),
      record("GET", path, 403),
    ],
    now,
  );
  assert.deepEqual(alerts, [{ signal: "media", count: 3, windowEnd: now }]);
});

test("routes to configured owner with a stable per-signal key across overlapping polls", async () => {
  const calls = [];
  const rpc = (name, args) => {
    if (name === "get_support_operations_config")
      return [{ business_owner_admin_id: owner, deputy_admin_id: deputy }];
    assert.equal(name, "admin_create_support_incident");
    calls.push(args);
    return [{ id: owner, escalation_status: "pending_delivery" }];
  };
  for (const [signal, end] of [
    ["send", now],
    ["send", now + 60_000],
    ["media", now],
  ]) {
    const [result] = await routeAlerts([{ signal, count: 3, windowEnd: end }], rpc);
    assert.equal(result.escalation, "pending_delivery");
  }
  assert.equal(calls[0]._owner_admin_id, owner);
  assert.equal(calls[0]._idempotency_key, calls[1]._idempotency_key);
  assert.notEqual(calls[0]._idempotency_key, calls[2]._idempotency_key);
});

test("no incident is claimed without routing configuration or a server receipt", async () => {
  const alerts = [{ signal: "send", count: 3, windowEnd: now }];
  for (const fallback of [null, owner]) {
    await assert.rejects(
      routeAlerts(alerts, () => [{ business_owner_admin_id: owner, deputy_admin_id: fallback }]),
      /distinct_deputy/,
    );
  }
  await assert.rejects(
    routeAlerts(alerts, (name) =>
      name === "get_support_operations_config"
        ? [{ business_owner_admin_id: owner, deputy_admin_id: deputy }]
        : [],
    ),
    /incident_not_confirmed/,
  );
});

test("transport only sends to explicit loopback, refuses redirects and reports RPC failure", async () => {
  const env = {
    SUPPORT_LOCAL_API_ORIGIN: "http://127.0.0.1:5555",
    SUPPORT_ADMIN_ACCESS_TOKEN: "synthetic",
    SUPPORT_PUBLISHABLE_KEY: "synthetic",
  };
  for (const origin of [
    "https://example.test",
    "http://user@127.0.0.1:5555",
    "http://127.0.0.1:5555/private",
  ])
    assert.throws(() => localRpc({ ...env, SUPPORT_LOCAL_API_ORIGIN: origin }), /local_origin/);
  const rpc = localRpc(env, (url, options) => {
    assert.equal(
      url.href,
      env.SUPPORT_LOCAL_API_ORIGIN + "/rest/v1/rpc/get_support_operations_config",
    );
    assert.equal(options.redirect, "error");
    return { ok: false, status: 403 };
  });
  await assert.rejects(rpc("get_support_operations_config", {}), /support_rpc_http_403/);
});
