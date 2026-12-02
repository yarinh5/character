import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import test from "node:test";

// Structural checks of the SQL actually supplied for future PostgreSQL tests.
// They do not execute PL/pgSQL or model a database/concurrent transaction.
const repository = process.env.HANDLING_CLAIM_EXPIRY_TEST_ROOT
  ? pathToFileURL(resolve(process.env.HANDLING_CLAIM_EXPIRY_TEST_ROOT) + "/")
  : new URL("../../../../", import.meta.url);
const migrations = new URL("supabase/migrations/", repository);
const names = readdirSync(migrations)
  .filter((name) => name.endsWith(".sql"))
  .sort();
const read = (name) => readFileSync(new URL(name, migrations), "utf8").replace(/\r\n/g, "\n");
function definition(sql, name) {
  const start = sql.search(
    new RegExp("^CREATE (?:OR REPLACE )?FUNCTION " + name.replace(".", "\\.") + "\\(", "m"),
  );
  if (start < 0) return undefined;
  const end = sql.indexOf("\n$$;", start);
  assert.ok(end > start, "complete function " + name);
  return sql.slice(start, end + 4);
}
function effective(name) {
  let result;
  for (const file of names) result = definition(read(file), name) ?? result;
  assert.ok(result, name);
  return result;
}

const claim = effective("public.claim_new_conversation");
const allocation = effective("private.allocate_new_conversations");
const authority = effective("private.acquire_operator_send_authority");
const transfer = effective("public.admin_reassign_conversation");
const fixture = readFileSync(
  new URL("supabase/tests/database/v4_3/handling_claim_expiry.test.sql", repository),
  "utf8",
);

test("a new waiting cycle can get a first-response window without changing the business projection", () => {
  const deadline = effective("private.late_claim_deadline");
  assert.match(deadline, /COALESCE\(_previous_deadline, _business_deadline\) <= _accepted_at/);
  assert.match(deadline, /_accepted_at \+ interval '180 seconds'/);
  assert.match(deadline, /ELSE _previous_deadline/);
  for (const body of [claim, allocation, authority, transfer]) {
    assert.match(body, /private\.late_claim_deadline\(/);
    assert.match(body, /needs_handling/);
    assert.match(body, /pending_since/);
    assert.doesNotMatch(
      body,
      /(?:SET|,)\s+(?:pending_since|last_business_message_at|inactivity_expires_at)\s*=/i,
    );
  }
});

test("all active-cycle expiry checks use the effective deadline", () => {
  for (const name of [
    "private.finish_handling_cycle",
    "private.return_stale_work_items_to_new",
    "private.acquire_operator_send_authority",
    "public.admin_reassign_conversation",
    "private.assert_operator_can_manage_conversation_media",
    "public.resolve_character_media_preview_path_for_server",
  ])
    assert.match(
      effective(name),
      /COALESCE\(_?conversation\.late_claim_expires_at, _?conversation\.inactivity_expires_at\)/,
    );
  const projection = effective("private.prepare_message_handling_shadow");
  assert.match(
    projection,
    /late_claim_expires_at = CASE\s+WHEN _classification\.handling_effect IN \('client_request', 'staff_response'\) THEN NULL\s+ELSE late_claim_expires_at/,
  );
});

test("eligibility and the separate capacity recheck precede assignment", () => {
  assert.ok(allocation.includes("AND conversation.inactivity_expires_at IS NOT NULL"));
  const limit = allocation.indexOf("LIMIT _max_assignments");
  assert.ok(allocation.indexOf("ORDER BY conversation.pending_since ASC") < limit);
  const lock = allocation.indexOf("FOR UPDATE OF operator SKIP LOCKED");
  const capacity = allocation.indexOf(") >= 5 THEN", lock);
  const write = allocation.indexOf("UPDATE public.conversations");
  assert.ok(lock >= 0 && capacity > lock && write > capacity);
  for (const body of [claim, allocation]) {
    assert.match(body, /operator_client_blocks/);
    assert.match(body, /presence_status/);
    assert.match(body, /last_seen_at/);
    assert.match(body, /availability_status/);
    assert.doesNotMatch(body, /conversation_locks|conversation_locked_by_other_operator/);
    assert.match(body, /BEGIN\s+PERFORM private\.acquire_handling_writer_barrier\(\)/);
  }
});

test("replaying an existing claim returns its original token without extending its deadline", () => {
  const replay = claim.slice(
    claim.indexOf("IF _work_item.status IN"),
    claim.indexOf("IF _work_item.status <>"),
  );
  assert.match(replay, /'already_claimed', true/);
  assert.match(replay, /'cycle_id', _cycle\.id/);
  assert.doesNotMatch(replay, /\b(?:UPDATE|INSERT|DELETE)\b|late_claim_deadline/i);
  assert.match(authority, /_expected_cycle_id IS DISTINCT FROM _cycle\.id/);
});

test("Postgres scenarios cover real pending messages, delayed acceptance, timeout and rejection", () => {
  for (const label of [
    "explicit missing expiry",
    "explicit missing expiry has no claim side effects",
    "explicit missing pending has no claim side effects",
    "explicit elapsed NEW",
    "explicit boundary NEW",
    "eligible claim with foreign legacy lock",
    "foreign cycle blocks claim",
    "The timed-out token cannot send after replacement",
    "heartbeat does not renew an active late claim",
    "The valid late cycle can deliver its first response",
  ])
    assert.ok(fixture.includes(label), label);
  assert.match(
    fixture,
    /INSERT INTO public\.messages \(id, conversation_id, sender_type, sender_id, content, created_at\)/,
  );
  assert.match(fixture, /'client'::public\.sender_type/);
  assert.match(fixture, /public\.run_handling_allocation\(500\)/);
  assert.match(fixture, /public\.operator_heartbeat\(\)/);
  const count = [...fixture.matchAll(/^SELECT (?:is|ok|lives_ok|throws_ok|throws_like)\(/gm)]
    .length;
  assert.match(fixture, /^BEGIN;/);
  assert.match(fixture, /SELECT \* FROM finish\(\);\s+ROLLBACK;\s*$/);
  assert.ok(count >= 43, "retain the covered PostgreSQL scenarios");
  assert.equal(count, Number(fixture.match(/^SELECT plan\((\d+)\);/m)[1]));
});
