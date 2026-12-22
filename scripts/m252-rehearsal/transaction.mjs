// No connection factory or CLI entry point. Supply a single, already fenced
// psql session (ON_ERROR_STOP, unaligned, tuples only) and verified snapshot.
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const reference = "f5e678cb0e3dc6d2b3da9217b2ac90258fc45b75";
const cwd = fileURLToPath(new URL("../../", import.meta.url));
const hash = (b) => createHash("sha256").update(b).digest("hex");
const git = (...args) =>
  execFileSync("git", args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
const sql = (file) =>
  readFileSync(new URL(file + ".sql", import.meta.url), "utf8")
    .trim()
    .replace(/;$/, "");
function check(ok, step) {
  if (!ok) throw new Error("M252 stopped: " + step);
}
// Bind the approved source and destination code manifests without publishing
// the source project's migration inventory. Never learn the pin from a live query.
const planPin = "44a758d51c6c30a8aa3bc2d24f13a239a0917751e2666c4f691aa00d45f95c05";
const newLedger = "6e15aa20d08d653e1e3362c3a9d8960775ed1103d5c5d0e6b846ade1801b99c0";

// Receipts are the exact parser output of the isolated CLI control, not
// guessed semicolon splits. Execute Git bytes, never arbitrary receipt SQL.
export function preparePlan(receipts) {
  const paths = git("ls-tree", "-r", "--name-only", reference, "--", "supabase/migrations")
    .trim()
    .split("\n")
    .filter((p) => p.endsWith(".sql"));
  check(paths.length === 252 && receipts.length === 29, "inventory");
  const rows = receipts.map((r) => [r.version, r.name, r.statements]);
  check(
    hash(JSON.stringify(rows)) ===
      "26c7c46d75b02ddb3648da945f5009ab00abefdf899e501826be62d085d12ab1",
    "CLI reference",
  );
  return paths.slice(223).map((path, i) => {
    const [version, name, statements] = rows[i];
    check(path === "supabase/migrations/" + version + "_" + name + ".sql", "order");
    const source = git("cat-file", "blob", reference + ":" + path);
    const json = JSON.stringify(statements);
    check(
      !/^\s*(?:BEGIN;|COMMIT;|ROLLBACK;|\\)/im.test(source) && !json.includes("$receipt$"),
      "transaction boundary",
    );
    return (
      source +
      "\n;\ninsert into supabase_migrations.schema_migrations(version,name,statements) values ('" +
      version +
      "','" +
      name +
      "',array(select jsonb_array_elements_text($receipt$" +
      json +
      "$receipt$::jsonb)));\n"
    );
  });
}
function reader(run) {
  return async (query) =>
    JSON.parse(await run("select coalesce(json_agg(t),'[]') from (\n" + query + "\n)t;"));
}
async function checkLedger(run, installed, oldLedger) {
  check(
    /^[a-f0-9]{64}$/.test(oldLedger) &&
      hash(JSON.stringify([reference, oldLedger, newLedger])) === planPin,
    "unapproved source ledger",
  );
  const h = await run(
    "select count(*),encode(sha256(convert_to(jsonb_agg(jsonb_build_array(version,name,statements) order by version)::text,'UTF8')),'hex') from supabase_migrations.schema_migrations group by version>'20261204103034' order by version>'20261204103034';",
  );
  check(h === "117|" + oldLedger + (installed ? "\n29|" + newLedger : ""), "history");
}
async function checkData(run, snapshot, installed) {
  const rows = reader(run);
  const [actual] = await rows(sql("assignment-result"));
  const { approval, groups } = snapshot;
  check(
    approval.source === reference &&
      actual.total === (installed ? 17 : 11) &&
      actual.fingerprint === (installed ? approval.expected_sha256 : approval.existing_sha256) &&
      actual.visibility === approval.visibility_sha256,
    "assignment or visibility drift",
  );
  const preserved = await rows(sql("../m252-retention-checkpoint"));
  check(
    groups.length === 22 &&
      preserved.length === 22 &&
      groups.every(
        (g, i) =>
          g.area === preserved[i].area &&
          String(g.rows_checked) === String(preserved[i].rows_checked) &&
          g.fingerprint === preserved[i].fingerprint,
      ),
    "retention",
  );
  await checkLedger(run, installed, approval.history_sha256);
}
async function guard(run, expectedGuards) {
  // An open database with no active writers is not a fence. Re-read the
  // activity snapshot; inspect the guard independently on the control plane.
  await run("select pg_stat_clear_snapshot();");
  const state = await run(sql("transaction-gate").replace(":guards", String(expectedGuards)) + ";");
  check(
    /^\d+\|\d+\|cli_login_postgres\|postgres$/.test(state),
    "writer admission, identity or locks",
  );
  return state;
}
async function presence(run, digest, absent) {
  check(/^[a-f0-9]{64}$/.test(digest), "presence reference");
  const query = sql("presence-gate")
    .replaceAll(":'original_digest'", "'" + digest + "'")
    .replaceAll(":'expected'", absent ? "'absent'" : "'original-or-absent'");
  const [result] = await reader(run)(query);
  check(result?.can_continue === true, "unapproved presence change");
  return result.total === 0;
}
export async function checkInstalled(run, snapshot) {
  await checkData(run, snapshot, true);
  check(
    (await run(
      `select public.get_character_write_state()='{"paused":true,"contract":"character-web/m252"}'::jsonb;`,
    )) === "t",
    "maintenance not armed",
  );
  await presence(run, snapshot.presenceDigest, true);
}

// The controller owns admission, draining, final backup, and eventual release.
// Never reopen on an error, including loss of the COMMIT acknowledgement.
export async function runHeldUpgrade(run, receipts, snapshot) {
  // Refuse unrelated sessions before even taking responsibility for rollback.
  const location = await run(
    "select current_database()='cgate' and inet_server_addr()='127.0.0.1'::inet and session_user='cli_login_postgres' and current_user='postgres' and to_regprocedure('private.cx_m252_lab()') is not null;",
  );
  check(location === "t", "offline rehearsal session required");
  let committing = false;
  try {
    const plan = preparePlan(receipts);
    const start = await guard(run, 116);
    await checkData(run, snapshot, false);
    const absent = await presence(run, snapshot.presenceDigest, false);
    const [preview] = await reader(run)(sql("../m252-assignment-preview"));
    check(
      preview.eligible === 5 &&
        preview.active_characters === 3 &&
        preview.new_pairs === 6 &&
        preview.fingerprint === snapshot.approval.expected_sha256,
      "M238 scope",
    );
    await run(plan.slice(0, 14).join("\n"));
    await presence(run, snapshot.presenceDigest, absent);
    await run(plan.slice(14).join("\n") + "\nselect private.set_planned_maintenance(true);");
    await checkInstalled(run, snapshot);
    check((await guard(run, 123)) === start, "connection or transaction changed");
    committing = true;
    check(
      (await run("COMMIT;\nselect pg_backend_pid();")) === start.split("|")[0],
      "commit acknowledgement",
    );
  } catch (error) {
    if (committing)
      throw new Error(
        "M252 commit uncertain: keep closed and reconcile history, guards and data before any retry.",
      );
    try {
      await run("ROLLBACK;");
    } catch {
      throw new Error("M252 connection lost: keep closed and verify rollback independently.");
    }
    throw error;
  }
}
