import { createHash } from "node:crypto";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const minute = 60_000;
const titles = {
  send: "Repeated message send failures",
  verification: "Repeated email verification service failures",
  media: "Repeated chat media failures",
};
// Match the access record, never a URL in the referrer, payload or user agent.
const access =
  /^(\S+)\s+[\da-f.:]+ - \S+ \[[^\]]+\] "(GET|POST|PUT|PATCH|DELETE|OPTIONS|HEAD) ([^\s"]+) HTTP\/[\d.]+" (\d{3})\s/i;
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

function classify(method, target, status) {
  const path = target.split("?", 1)[0];
  if (method === "POST" && path === "/functions/v1/client-media-finalize" && status === 409)
    return "media"; // Includes client/input conflicts; this is a triage signal, not a diagnosis.
  if (status < 500 || status > 599) return;
  if (
    method === "POST" &&
    /^\/rest\/v1\/rpc\/send_(client|operator)(_sticker)?_message$/.test(path)
  )
    return "send";
  if (
    (method === "POST" && /^\/auth\/v1\/(signup|resend|verify)$/.test(path)) ||
    (method === "GET" && path === "/auth/v1/verify")
  )
    return "verification";
  if (
    (method === "POST" &&
      (/^\/functions\/v1\/(client-media-(upload-intent|finalize)|media-view-url)$/.test(path) ||
        /^\/rest\/v1\/rpc\/send_operator_(locked_|gift_)?media_message$/.test(path))) ||
    (method === "GET" && path.startsWith("/storage/v1/object/sign/client-media/")) ||
    ((method === "PUT" || method === "POST") &&
      path.startsWith("/storage/v1/object/upload/sign/client-media/"))
  )
    return "media";
}

export async function evaluate(lines, now = Date.now()) {
  let records = 0;
  const counts = { send: 0, verification: 0, media: 0 };
  for await (const line of lines) {
    const match = access.exec(line);
    if (!match) continue;
    const [, timestamp, method, target, status] = match;
    const time = Date.parse(timestamp);
    if (!Number.isFinite(time) || time <= now - 5 * minute || time > now) continue;
    records++;
    const signal = classify(method, target, Number(status));
    if (signal) counts[signal]++;
  }
  if (!records) throw new Error("no_recent_gateway_records");
  return Object.entries(counts)
    .filter(([, count]) => count >= 3)
    .map(([signal, count]) => ({ signal, count, windowEnd: now }));
}

export async function routeAlerts(alerts, rpc) {
  if (!alerts.length) return [];
  const [config] = await rpc("get_support_operations_config", {});
  const owner = config?.business_owner_admin_id;
  if (!uuid.test(owner) || !uuid.test(config.deputy_admin_id) || owner === config.deputy_admin_id)
    throw new Error("business_owner_and_distinct_deputy_required");
  const results = [];
  for (const { signal, count, windowEnd } of alerts) {
    const bucket = Math.floor(windowEnd / (15 * minute));
    const hex = createHash("sha256").update(`support-gateway-v1:${signal}:${bucket}`).digest("hex");
    const key = `${hex.slice(0, 8)}-${hex.slice(8, 12)}-8${hex.slice(13, 16)}-a${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
    const [incident] = await rpc("admin_create_support_incident", {
      _incident_type: "outage",
      _severity: "high",
      _title: titles[signal],
      _details: `${count} matching gateway responses in 5 minutes ending ${new Date(windowEnd).toISOString()}. Investigate before escalation.`,
      _owner_admin_id: owner,
      _ticket_ids: [],
      _idempotency_key: key,
    });
    if (!uuid.test(incident?.id)) throw new Error("incident_not_confirmed");
    results.push({ signal, incidentId: incident.id, escalation: incident.escalation_status });
  }
  return results;
}

// An authenticated operator session, never a browser reporting API or a service-role key.
export function localRpc(env, request = fetch) {
  const url = new URL(env.SUPPORT_LOCAL_API_ORIGIN);
  if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(url.origin) || url.href !== url.origin + "/")
    throw new Error("explicit_local_origin_required");
  if (!env.SUPPORT_ADMIN_ACCESS_TOKEN || !env.SUPPORT_PUBLISHABLE_KEY)
    throw new Error("local_admin_session_required");
  return async (name, args) => {
    const response = await request(new URL("/rest/v1/rpc/" + name, url), {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(10_000),
      headers: {
        "Content-Type": "application/json",
        apikey: env.SUPPORT_PUBLISHABLE_KEY,
        Authorization: `Bearer ${env.SUPPORT_ADMIN_ACCESS_TOKEN}`,
      },
      body: JSON.stringify(args),
    });
    if (!response.ok) throw new Error(`support_rpc_http_${response.status}`);
    return response.json();
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const mode = process.argv.slice(2);
    if (mode.length !== 1 || !["--preview", "--record-local"].includes(mode[0]))
      throw new Error("expected_preview_or_record_local");
    const alerts = await evaluate(createInterface({ input: process.stdin, crlfDelay: Infinity }));
    console.log(
      JSON.stringify(
        mode[0] === "--preview" ? alerts : await routeAlerts(alerts, localRpc(process.env)),
      ),
    );
  } catch (error) {
    // Do not echo raw access records, HTTP bodies, URLs or authentication data.
    const safe =
      /^(no_recent_gateway_records|business_owner_and_distinct_deputy_required|explicit_local_origin_required|local_admin_session_required|incident_not_confirmed|expected_preview_or_record_local|support_rpc_http_\d{3})$/;
    console.error(safe.test(error.message) ? error.message : "support_monitor_failed");
    process.exitCode = 1;
  }
}
