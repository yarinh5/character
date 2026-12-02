BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(30);

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at)
VALUES
  ('00000000-0000-4000-8000-0000000d0611', 'authenticated', 'authenticated', 'p06-release-admin@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000d0612', 'authenticated', 'authenticated', 'p06-release-client@example.invalid', now());
INSERT INTO public.user_roles (user_id, role)
VALUES ('00000000-0000-4000-8000-0000000d0611', 'admin');
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES ('00000000-0000-4000-8000-0000000d0613', 'P06 release fixture', TRUE, TRUE, 'available');
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES ('00000000-0000-4000-8000-0000000d0614', '00000000-0000-4000-8000-0000000d0612',
        '00000000-0000-4000-8000-0000000d0613', 'open');
INSERT INTO public.conversation_deletion_requests (id, conversation_id, requested_by, idempotency_key, reason)
VALUES ('00000000-0000-4000-8000-0000000d0616', '00000000-0000-4000-8000-0000000d0614',
        '00000000-0000-4000-8000-0000000d0611', '00000000-0000-4000-8000-0000000d0617',
        'Rollback-only synthetic recovery fixture');

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
DO $fixture$
DECLARE
  event_id CONSTANT UUID := '00000000-0000-4000-8000-0000000d0615';
BEGIN
  PERFORM public.begin_restore_recovery_for_server(
    event_id, 'release-fixture-lock', 'release-fixture-authority', 'release-fixture-snapshot',
    now(), '00000000-0000-4000-8000-0000000d0611', repeat('a', 64)
  );
  PERFORM public.import_restore_recovery_manifest_for_server(
    event_id, 1, 'partial-release-fixture', 'release-fixture-authority',
    1, NULL, repeat('b', 64), now(), now(), FALSE
  );
  PERFORM public.stage_restore_deletion_replay_for_server(
    event_id, 1, 'partial-release-fixture', 'conversation',
    '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('c', 64), FALSE
  );
  PERFORM public.finalize_restore_recovery_import_for_server(event_id, 1);
END;
$fixture$;

SELECT throws_ok(
  $$ SELECT public.authorize_restore_deletion_replay_for_server(
       '00000000-0000-4000-8000-0000000d0615', 2, repeat('d', 64)) $$,
  'P0001', 'recovery_replay_coverage_incomplete', 'partial coverage cannot authorize deletion replay'
);
RESET ROLE;

-- Model a replay lease granted before the new coverage check. No deletion runs in this fixture.
UPDATE private.restore_recovery_control SET recovery_deletion_replay_enabled = TRUE WHERE singleton;
SET LOCAL ROLE service_role;
SELECT throws_ok(
  $$ SELECT * FROM public.claim_restore_deletion_replay_for_server('00000000-0000-4000-8000-0000000d0615') $$,
  'P0001', 'recovery_replay_coverage_incomplete', 'a legacy enable flag cannot start a claim under partial coverage'
);
RESET ROLE;
UPDATE private.restore_recovery_deletion_replay
SET status = 'processing', claim_token = '00000000-0000-4000-8000-0000000d0618',
    attempt_count = 1, lease_expires_at = now() + interval '1 minute'
WHERE event_id = '00000000-0000-4000-8000-0000000d0615';
INSERT INTO private.deletion_completion_ledger
  (request_kind, request_id, policy_version, active_system_completed_at, evidence_hash)
VALUES ('conversation', '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('c', 64));

-- Exercise the internal completion primitive as the migration owner.
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SELECT throws_ok(
  $$ SELECT public.complete_restore_deletion_replay_for_server(
       '00000000-0000-4000-8000-0000000d0615', 'conversation',
       '00000000-0000-4000-8000-0000000d0616', '00000000-0000-4000-8000-0000000d0618') $$,
  'P0001', 'recovery_replay_coverage_incomplete',
  'an in-flight claim cannot certify a manifest that lacks coverage'
);
RESET ROLE;

SELECT is(
  (SELECT status FROM private.restore_recovery_requirements WHERE requirement_name = 'deletion_replay'
     AND event_id = '00000000-0000-4000-8000-0000000d0615'),
  'missing', 'deletion coverage remains missing'
);
SELECT is(
  (SELECT status FROM private.restore_recovery_deletion_replay
   WHERE event_id = '00000000-0000-4000-8000-0000000d0615'),
  'processing', 'the rejected completion did not mutate the in-flight claim'
);
SELECT throws_ok(
  $$ DO $legacy$
       DECLARE eid CONSTANT UUID := '00000000-0000-4000-8000-0000000d0615';
       BEGIN
         UPDATE private.restore_recovery_deletion_replay
         SET lease_expires_at = clock_timestamp() - interval '1 second' WHERE event_id = eid;
         UPDATE private.restore_recovery_requirements SET status = 'verified' WHERE event_id = eid;
         UPDATE private.restore_recovery_events SET status = 'approved_pending_external_release',
           approval_event_id = eid, approval_version = version,
           approved_by = '00000000-0000-4000-8000-0000000d0611', approved_at = now() WHERE id = eid;
         PERFORM public.complete_restore_recovery_release_for_server(eid, 2, 'release-fixture-lock', repeat('a', 64));
         RAISE EXCEPTION 'expected_coverage_rejection';
       END;
     $legacy$ $$,
  'P0001', 'recovery_replay_coverage_incomplete', 'a historical approval cannot release partial coverage'
);

-- Clear only the synthetic lease and receipt to exercise the normal claim path under complete coverage.
UPDATE private.restore_recovery_deletion_replay
SET status = 'pending', claim_token = NULL, lease_expires_at = NULL, attempt_count = 0, completed_at = NULL
WHERE event_id = '00000000-0000-4000-8000-0000000d0615';
DELETE FROM private.deletion_completion_ledger WHERE request_id = '00000000-0000-4000-8000-0000000d0616';

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
DO $fixture$
DECLARE
  event_id CONSTANT UUID := '00000000-0000-4000-8000-0000000d0615';
  category TEXT;
BEGIN
  PERFORM public.import_restore_recovery_manifest_for_server(
    event_id, 2, 'complete-release-fixture', 'release-fixture-authority',
    2, repeat('b', 64), repeat('e', 64), now(), now(), TRUE
  );
  PERFORM public.stage_restore_deletion_replay_for_server(
    event_id, 2, 'complete-release-fixture', 'conversation',
    '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('c', 64), FALSE
  );
  FOR category IN SELECT unnest(ARRAY['credit_ledger', 'gift_purchases', 'credit_requests']) LOOP
    PERFORM public.record_restore_reconciliation_for_server(
      event_id, 2, 'complete-release-fixture', category, 'matched', 0, 0, 0, repeat('f', 64)
    );
  END LOOP;
  PERFORM public.finalize_restore_recovery_import_for_server(event_id, 2);
END;
$fixture$;

SELECT lives_ok(
  $$ SELECT public.authorize_restore_deletion_replay_for_server(
       '00000000-0000-4000-8000-0000000d0615', 3, repeat('d', 64)) $$,
  'complete coverage can be separately authorized for replay'
);
CREATE TEMP TABLE release_test_claim ON COMMIT DROP AS
SELECT * FROM public.claim_restore_deletion_replay_for_server('00000000-0000-4000-8000-0000000d0615');
SELECT is((SELECT count(*) FROM release_test_claim), 1::BIGINT, 'the expected replay is claimed once');
RESET ROLE;
SELECT throws_ok(
  $$ SELECT public.complete_restore_deletion_replay_for_server(event_id, request_kind, request_id, claim_token)
     FROM release_test_claim $$,
  'P0001', 'recovery_deletion_completion_unverified', 'completion requires a local receipt'
);
RESET ROLE;
INSERT INTO private.deletion_completion_ledger
  (request_kind, request_id, policy_version, active_system_completed_at, evidence_hash)
VALUES ('conversation', '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('c', 64));

SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SELECT lives_ok(
  $$ SELECT public.complete_restore_deletion_replay_for_server(event_id, request_kind, request_id, claim_token)
     FROM release_test_claim $$,
  'a valid claim and matching local receipt can complete the replay'
);
RESET ROLE;
SELECT results_eq(
  $$ SELECT status, evidence_source, evidence_hash FROM private.restore_recovery_requirements
     WHERE event_id = '00000000-0000-4000-8000-0000000d0615' AND requirement_name = 'deletion_replay' $$,
  $$ VALUES ('verified'::TEXT, 'complete-release-fixture'::TEXT, repeat('e', 64)) $$,
  'verified deletion evidence is anchored to the complete manifest'
);
SELECT is(
  (SELECT metadata->>'authorization_evidence_hash' FROM public.audit_logs
   WHERE entity_id = '00000000-0000-4000-8000-0000000d0615' AND action = 'recovery.restore.replay_authorized'),
  repeat('d', 64), 'separate replay authorization evidence remains in the audit log'
);
SELECT is((SELECT access_state FROM private.restore_recovery_control WHERE singleton), 'blocked',
          'completed replay does not reopen the gate');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0611"}';
SELECT is(public.admin_verify_restore_personal_data('00000000-0000-4000-8000-0000000d0615', 3,
  'synthetic fixture', repeat('a', 64), 'Rollback-only PII verification'), 4, 'admin review advances the version');
SELECT is(public.admin_approve_restore_recovery('00000000-0000-4000-8000-0000000d0615', 4,
  'Rollback-only approval'), 4, 'admin approval stays bound to the reviewed version');
RESET ROLE;
SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SELECT throws_ok(
  $$ SELECT public.complete_restore_recovery_release_for_server(
       '00000000-0000-4000-8000-0000000d0615', 3, 'release-fixture-lock', repeat('a', 64)) $$,
  'P0001', 'restore_recovery_release_not_authorized', 'stale release cannot open the gate'
);
SELECT throws_ok(
  $$ SELECT public.complete_restore_recovery_release_for_server(
       '00000000-0000-4000-8000-0000000d0615', 4, 'release-fixture-lock', NULL) $$,
  'P0001', 'restore_recovery_release_not_authorized', 'release requires an explicit evidence digest'
);
SELECT throws_ok(
  $$ SELECT public.complete_restore_recovery_release_for_server(
       '00000000-0000-4000-8000-0000000d0615', 4, 'release-fixture-lock', repeat('z', 64)) $$,
  'P0001', 'restore_recovery_release_not_authorized', 'malformed evidence cannot authorize release'
);
RESET ROLE;
SELECT is((SELECT access_state FROM private.restore_recovery_control WHERE singleton), 'blocked',
          'rejected evidence leaves recovery blocked');
SET LOCAL ROLE service_role;
SELECT is(public.complete_restore_recovery_release_for_server(
  '00000000-0000-4000-8000-0000000d0615', 4, 'release-fixture-lock', repeat('a', 64)),
  'reopened', 'only the current approved release can reopen the gate');
RESET ROLE;
SELECT results_eq(
  $$ SELECT access_state, current_event_id, recovery_deletion_replay_enabled FROM private.restore_recovery_control WHERE singleton $$,
  $$ VALUES ('open'::TEXT, NULL::UUID, FALSE) $$,
  'release reopens access and leaves replay disabled'
);

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
DO $fixture$
DECLARE
  eid CONSTANT UUID := '00000000-0000-4000-8000-0000000d0625';
  rid CONSTANT UUID := '00000000-0000-4000-8000-0000000d0616';
BEGIN
  PERFORM public.begin_restore_recovery_for_server(
    eid, 'receipt-fixture-lock', 'release-fixture-authority', 'receipt-fixture-snapshot',
    now(), '00000000-0000-4000-8000-0000000d0611', repeat('a', 64)
  );
  PERFORM public.import_restore_recovery_manifest_for_server(
    eid, 1, 'receipt-first', 'release-fixture-authority',
    1, NULL, repeat('1', 64), now(), now(), TRUE
  );
  PERFORM public.stage_restore_deletion_replay_for_server(
    eid, 1, 'receipt-first', 'conversation', rid, 'p04-2026-11-11', now(), repeat('c', 64), FALSE
  );
  PERFORM public.finalize_restore_recovery_import_for_server(eid, 1);
END;
$fixture$;
RESET ROLE;
SELECT is(
  (SELECT status FROM private.restore_recovery_deletion_replay
   WHERE event_id = '00000000-0000-4000-8000-0000000d0625'),
  'already_applied', 'a valid restored receipt does not require another deletion'
);

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SELECT public.import_restore_recovery_manifest_for_server(
  '00000000-0000-4000-8000-0000000d0625', 2, 'receipt-successor', 'release-fixture-authority',
  2, repeat('1', 64), repeat('2', 64), now(), now(), TRUE
);
SELECT throws_ok(
  $$ SELECT public.stage_restore_deletion_replay_for_server(
       '00000000-0000-4000-8000-0000000d0625', 2, 'receipt-first', 'conversation',
       '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('c', 64), FALSE) $$,
  'P0001', 'restore_replay_manifest_stale', 'staging cannot reuse a superseded manifest'
);
SELECT public.stage_restore_deletion_replay_for_server(
  '00000000-0000-4000-8000-0000000d0625', 2, 'receipt-successor', 'conversation',
  '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('2', 64), FALSE
);
SELECT * FROM public.finalize_restore_recovery_import_for_server('00000000-0000-4000-8000-0000000d0625', 2);
RESET ROLE;
SELECT results_eq(
  $$ SELECT status, completed_at, authoritative_evidence_hash FROM private.restore_recovery_deletion_replay
     WHERE event_id = '00000000-0000-4000-8000-0000000d0625' $$,
  $$ VALUES ('pending'::TEXT, NULL::TIMESTAMPTZ, repeat('2', 64)) $$,
  'changed successor evidence does not inherit terminal state or completion time'
);
SELECT is(
  (SELECT status FROM private.restore_recovery_requirements
   WHERE requirement_name = 'deletion_replay' AND event_id = '00000000-0000-4000-8000-0000000d0625'),
  'pending', 'the changed receipt keeps recovery blocked pending replay'
);

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SELECT public.import_restore_recovery_manifest_for_server(
  '00000000-0000-4000-8000-0000000d0625', 3, 'receipt-hold', 'release-fixture-authority',
  3, repeat('2', 64), repeat('3', 64), now(), now(), TRUE
);
SELECT public.stage_restore_deletion_replay_for_server(
  '00000000-0000-4000-8000-0000000d0625', 3, 'receipt-hold', 'conversation',
  '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('c', 64), TRUE
);
SELECT * FROM public.finalize_restore_recovery_import_for_server('00000000-0000-4000-8000-0000000d0625', 3);
RESET ROLE;
SELECT is(
  (SELECT status FROM private.restore_recovery_deletion_replay
   WHERE event_id = '00000000-0000-4000-8000-0000000d0625'),
  'held', 'a successor hold blocks even when a local receipt still matches'
);
SELECT is((SELECT access_state FROM private.restore_recovery_control WHERE singleton), 'blocked',
          'the successor remains blocked');

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
DO $fixture$
DECLARE
  eid CONSTANT UUID := '00000000-0000-4000-8000-0000000d0625';
  rid CONSTANT UUID := '00000000-0000-4000-8000-0000000d0616';
BEGIN
  PERFORM public.import_restore_recovery_manifest_for_server(
    eid, 4, 'receipt-claim', 'release-fixture-authority',
    4, repeat('3', 64), repeat('4', 64), now(), now(), TRUE
  );
  PERFORM public.stage_restore_deletion_replay_for_server(
    eid, 4, 'receipt-claim', 'conversation', rid, 'p04-2026-11-11', now(), repeat('4', 64), FALSE
  );
  PERFORM public.finalize_restore_recovery_import_for_server(eid, 4);
  PERFORM public.authorize_restore_deletion_replay_for_server(eid, 5, repeat('a', 64));
END;
$fixture$;
CREATE TEMP TABLE receipt_test_claim ON COMMIT DROP AS
SELECT * FROM public.claim_restore_deletion_replay_for_server('00000000-0000-4000-8000-0000000d0625');
SELECT lives_ok(
  $$ SELECT public.stage_restore_deletion_replay_for_server(
       '00000000-0000-4000-8000-0000000d0625', 5, 'receipt-claim', 'conversation',
       '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('4', 64), FALSE) $$,
  'identical staging of an in-flight entry is idempotent'
);
SELECT throws_ok(
  $$ SELECT public.stage_restore_deletion_replay_for_server(
       '00000000-0000-4000-8000-0000000d0625', 5, 'receipt-claim', 'conversation',
       '00000000-0000-4000-8000-0000000d0616', 'p04-2026-11-11', now(), repeat('4', 64), TRUE) $$,
  'P0001', 'recovery_deletion_claim_in_flight', 'staging cannot overwrite a live claim'
);
RESET ROLE;
GRANT SELECT ON TABLE receipt_test_claim TO postgres;
SELECT results_eq(
  $$ SELECT claim_token, lease_expires_at, attempt_count FROM private.restore_recovery_deletion_replay
     WHERE event_id = '00000000-0000-4000-8000-0000000d0625' $$,
  $$ SELECT claim_token, lease_expires_at, attempt_count FROM receipt_test_claim $$,
  'staging leaves the existing token, lease and attempt budget unchanged'
);

SELECT * FROM finish();
ROLLBACK;
