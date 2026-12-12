BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(36);

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at) VALUES
  ('00000000-0000-4000-8000-0000000d0631', 'authenticated', 'authenticated', 'p06-execution-admin@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000d0632', 'authenticated', 'authenticated', 'p06-execution-client@example.invalid', now());
INSERT INTO public.user_roles (user_id, role)
VALUES ('00000000-0000-4000-8000-0000000d0631', 'admin');
INSERT INTO public.characters (id, name, is_active, is_visible) VALUES
  ('00000000-0000-4000-8000-0000000d0633', 'Replay target', TRUE, TRUE),
  ('00000000-0000-4000-8000-0000000d0634', 'Replay control', TRUE, TRUE);
INSERT INTO public.conversations (id, client_id, character_id, status) VALUES
  ('00000000-0000-4000-8000-0000000d0635', '00000000-0000-4000-8000-0000000d0632', '00000000-0000-4000-8000-0000000d0633', 'open'),
  ('00000000-0000-4000-8000-0000000d0636', '00000000-0000-4000-8000-0000000d0632', '00000000-0000-4000-8000-0000000d0634', 'open');
INSERT INTO public.messages (id, conversation_id, sender_type, sender_id, content) VALUES
  ('00000000-0000-4000-8000-0000000d0637', '00000000-0000-4000-8000-0000000d0635', 'client', '00000000-0000-4000-8000-0000000d0632', 'Synthetic target content'),
  ('00000000-0000-4000-8000-0000000d0638', '00000000-0000-4000-8000-0000000d0636', 'client', '00000000-0000-4000-8000-0000000d0632', 'Synthetic unrelated content');
INSERT INTO public.notifications (user_id, type, title, body, conversation_id)
SELECT '00000000-0000-4000-8000-0000000d0631', 'new_message', 'Replay excerpt', content, conversation_id
FROM public.messages WHERE id IN ('00000000-0000-4000-8000-0000000d0637', '00000000-0000-4000-8000-0000000d0638');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0631"}';
CREATE TEMP TABLE replay_execution_request ON COMMIT DROP AS
SELECT id FROM public.request_conversation_deletion(
  '00000000-0000-4000-8000-0000000d0635', 'Synthetic restored deletion request',
  '00000000-0000-4000-8000-0000000d0639', TRUE
);
GRANT SELECT ON replay_execution_request TO service_role;
RESET ROLE;

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
DO $fixture$
DECLARE
  eid CONSTANT UUID := '00000000-0000-4000-8000-0000000d0640';
BEGIN
  PERFORM public.begin_restore_recovery_for_server(
    eid, 'execution-fixture-lock', 'execution-fixture-authority', 'execution-fixture-snapshot',
    now(), '00000000-0000-4000-8000-0000000d0631', repeat('a', 64)
  );
  PERFORM public.import_restore_recovery_manifest_for_server(
    eid, 1, 'execution-fixture-manifest', 'execution-fixture-authority',
    1, NULL, repeat('b', 64), now(), now(), TRUE
  );
  PERFORM public.stage_restore_deletion_replay_for_server(
    eid, 1, 'execution-fixture-manifest', 'conversation',
    (SELECT id FROM replay_execution_request), 'p04-2026-11-11', now(), repeat('c', 64), FALSE
  );
  PERFORM public.finalize_restore_recovery_import_for_server(eid, 1);
  PERFORM public.authorize_restore_deletion_replay_for_server(eid, 2, repeat('d', 64));
END;
$fixture$;
SELECT throws_ok(
  $$ SELECT * FROM public.claim_current_restore_deletion_replay_for_server('00000000-0000-4000-8000-0000000d0640', 1) $$,
  'P0001', 'restore_recovery_event_stale', 'a stale signed replay cannot take a queue claim'
);
CREATE TEMP TABLE replay_execution_claim ON COMMIT DROP AS
SELECT * FROM public.claim_current_restore_deletion_replay_for_server('00000000-0000-4000-8000-0000000d0640', 2);
SELECT throws_ok(
  $$ SELECT public.import_restore_recovery_manifest_for_server(
       '00000000-0000-4000-8000-0000000d0640', 2, 'execution-successor', 'execution-fixture-authority',
       2, repeat('b', 64), repeat('e', 64), now(), now(), TRUE
     ) $$,
  'P0001', 'recovery_deletion_claim_in_flight', 'manifest changes cannot supersede an in-flight worker'
);

SELECT function_privs_are('public', 'claim_restore_deletion_workflow_step_for_server',
  ARRAY['uuid','integer','text','uuid','uuid'], 'service_role', ARRAY['EXECUTE'], 'service can claim replay workflow work');
SELECT function_privs_are('public', 'claim_restore_deletion_workflow_step_for_server',
  ARRAY['uuid','integer','text','uuid','uuid'], 'authenticated', ARRAY[]::TEXT[], 'browser roles cannot claim replay workflow work');
SELECT throws_ok(
  $$ SELECT public.claim_restore_deletion_workflow_step_for_server(event_id, 1, request_kind, request_id, claim_token)
     FROM replay_execution_claim $$,
  'P0001', 'restore_recovery_event_stale', 'the wrong event version grants no workflow step'
);
SELECT throws_ok(
  $$ SELECT public.claim_restore_deletion_workflow_step_for_server(event_id, 2, request_kind, request_id, gen_random_uuid())
     FROM replay_execution_claim $$,
  'P0001', 'recovery_deletion_claim_stale', 'the wrong lease token grants no workflow step'
);
SELECT throws_ok(
  $$ SELECT public.claim_restore_deletion_workflow_step_for_server(event_id, 2, request_kind, gen_random_uuid(), claim_token)
     FROM replay_execution_claim $$,
  'P0001', 'recovery_deletion_claim_stale', 'the lease cannot be used for a different request'
);
SELECT is_empty(
  $$ SELECT step.step_name FROM replay_execution_claim replay
     CROSS JOIN LATERAL public.claim_restore_deletion_workflow_step_for_server(
       replay.event_id, 2, replay.request_kind, replay.request_id, replay.claim_token
     ) step $$,
  'the ordinary irreversible deletion opt-in still applies'
);
RESET ROLE;
UPDATE public.system_settings SET value = 'true'::JSONB WHERE key = 'conversation_deletion_irreversible_enabled';
INSERT INTO private.deletion_holds (subject_kind, subject_id, record_type, reason, review_at)
VALUES ('conversation', '00000000-0000-4000-8000-0000000d0635', '*', 'Synthetic local hold', now() + interval '1 day');
SET LOCAL ROLE service_role;
SELECT throws_ok(
  $$ SELECT public.claim_restore_deletion_workflow_step_for_server(event_id, 2, request_kind, request_id, claim_token)
     FROM replay_execution_claim $$,
  'P0001', 'recovery_deletion_local_hold', 'a local hold vetoes even an authorized replay'
);
RESET ROLE;
UPDATE private.deletion_holds SET released_at = clock_timestamp()
WHERE subject_id = '00000000-0000-4000-8000-0000000d0635';
UPDATE private.restore_recovery_deletion_replay SET policy_version = 'synthetic-mismatched-policy'
WHERE event_id = '00000000-0000-4000-8000-0000000d0640';
SET LOCAL ROLE service_role;
SELECT throws_ok(
  $$ SELECT public.claim_restore_deletion_workflow_step_for_server(event_id, 2, request_kind, request_id, claim_token)
     FROM replay_execution_claim $$,
  'P0001', 'recovery_deletion_request_unverified', 'a restored request must match the signed policy version'
);
RESET ROLE;
UPDATE private.restore_recovery_deletion_replay SET policy_version = 'p04-2026-11-11'
WHERE event_id = '00000000-0000-4000-8000-0000000d0640';
SET LOCAL ROLE service_role;
SELECT is_empty(
  $$SELECT * FROM public.claim_conversation_deletion_step_for_server((SELECT id FROM replay_execution_request))$$,
  'Ordinary deletion cannot claim a restored request while recovery is blocked');
CREATE TEMP TABLE replay_normal_step ON COMMIT DROP AS
SELECT step.* FROM replay_execution_claim replay
CROSS JOIN LATERAL public.claim_restore_deletion_workflow_step_for_server(
  replay.event_id, 2, replay.request_kind, replay.request_id, replay.claim_token
) step;
SELECT results_eq(
  $$ SELECT step_name, attempt_count FROM replay_normal_step $$,
  $$ VALUES ('database_content'::TEXT, 1) $$,
  'only the normal next unclaimed database step is handed to the worker'
);
SELECT lives_ok(
  $$ SELECT public.assert_restore_deletion_workflow_lease_for_server(
       replay.event_id, 2, replay.request_kind, replay.request_id, replay.claim_token,
       step.step_name, step.claim_token
     ) FROM replay_execution_claim replay JOIN replay_normal_step step USING (request_id) $$,
  'both bound leases are current before mutation'
);
SELECT throws_ok(
  $$ SELECT public.assert_restore_deletion_workflow_lease_for_server(
       replay.event_id, 2, replay.request_kind, replay.request_id, replay.claim_token,
       step.step_name, gen_random_uuid()
     ) FROM replay_execution_claim replay JOIN replay_normal_step step USING (request_id) $$,
  'P0001', 'deletion_step_claim_stale', 'a replay lease cannot replace the ordinary worker lease'
);
RESET ROLE;
UPDATE public.system_settings SET value = 'false'::JSONB WHERE key = 'conversation_deletion_irreversible_enabled';
SET LOCAL ROLE service_role;
SELECT throws_ok(
  $$ SELECT public.assert_restore_deletion_workflow_lease_for_server(
       replay.event_id, 2, replay.request_kind, replay.request_id, replay.claim_token,
       step.step_name, step.claim_token
     ) FROM replay_execution_claim replay JOIN replay_normal_step step USING (request_id) $$,
  'P0001', 'recovery_deletion_workflow_disabled', 'disabling irreversible work vetoes an already-issued lease'
);
RESET ROLE;
UPDATE public.system_settings SET value = 'true'::JSONB WHERE key = 'conversation_deletion_irreversible_enabled';
SET LOCAL ROLE service_role;
SELECT lives_ok(
  $$ SELECT public.begin_restore_deletion_mutation_for_server(
       replay.event_id, 2, replay.request_kind, replay.request_id, replay.claim_token,
       step.step_name, step.claim_token
     ) FROM replay_execution_claim replay JOIN replay_normal_step step USING (request_id) $$,
  'both leases persist an in-flight mutation before work'
);
SELECT throws_ok(
  $$ SELECT public.fail_restore_deletion_replay_for_server(event_id, request_kind, request_id, claim_token, 'timeout')
     FROM replay_execution_claim $$,
  'P0001', 'recovery_deletion_mutation_unconfirmed', 'a timeout cannot release an unconfirmed replay claim'
);
SELECT throws_ok(
  $$ SELECT * FROM public.claim_current_restore_deletion_replay_for_server('00000000-0000-4000-8000-0000000d0640', 2) $$,
  'P0001', 'recovery_deletion_mutation_unconfirmed', 'new replay work cannot supersede an unconfirmed mutation'
);
RESET ROLE;
SELECT throws_ok(
  $$ UPDATE private.conversation_deletion_steps SET attempt_count = attempt_count + 1
     WHERE request_id = (SELECT id FROM replay_execution_request) AND step_name = 'database_content' $$,
  'P0001', 'recovery_deletion_mutation_unconfirmed', 'ordinary work cannot reclaim an unconfirmed replay mutation'
);
CREATE TEMP VIEW replay_handling_state AS
SELECT jsonb_build_object(
  'message', (SELECT to_jsonb(message) - ARRAY['content', 'sender_id']
    FROM public.messages message WHERE message.id = '00000000-0000-4000-8000-0000000d0637'),
  'conversation', to_jsonb(conversation) - ARRAY['last_message_preview', 'updated_at'],
  'cycles', (SELECT jsonb_agg(to_jsonb(cycle) ORDER BY cycle.id)
    FROM public.conversation_handling_cycles cycle WHERE cycle.conversation_id = conversation.id),
  'work_items', (SELECT jsonb_agg(to_jsonb(item) ORDER BY item.id)
    FROM public.conversation_work_items item WHERE item.conversation_id = conversation.id)
) AS snapshot
FROM public.conversations conversation
WHERE conversation.id = '00000000-0000-4000-8000-0000000d0635';
CREATE TEMP TABLE replay_handling_before ON COMMIT DROP AS
SELECT snapshot FROM replay_handling_state;
SET LOCAL ROLE service_role;
CREATE TEMP TABLE replay_db_evidence ON COMMIT DROP AS
SELECT step.request_id, step.step_name, step.claim_token,
  public.execute_restore_deletion_workflow_db_step_for_server(
    replay.event_id, 2, replay.request_kind, replay.request_id, replay.claim_token,
    step.step_name, step.claim_token
  ) AS evidence
FROM replay_execution_claim replay JOIN replay_normal_step step USING (request_id);
SELECT results_eq(
  $$ SELECT (evidence->>'messages_redacted')::INTEGER FROM replay_db_evidence $$,
  ARRAY[1], 'the ordinary database stage executes in the same transaction as both lease checks'
);
SELECT lives_ok(
  $$ SELECT public.confirm_restore_deletion_mutation_for_server(event_id, 2, request_kind, request_id, claim_token)
     FROM replay_execution_claim $$,
  'the matching replay holder can confirm an observed result'
);
SELECT public.complete_conversation_deletion_step_for_server(request_id, step_name, claim_token, evidence)
FROM replay_db_evidence;
SELECT ok(
  NOT has_function_privilege('service_role', 'public.complete_restore_deletion_replay_for_server(uuid,text,uuid,uuid)', 'EXECUTE'),
  'the old bare-receipt completion path is internal only'
);
SELECT throws_ok(
  $$ SELECT public.complete_restore_deletion_workflow_replay_for_server(event_id, 2, request_kind, request_id, claim_token)
     FROM replay_execution_claim $$,
  'P0001', 'recovery_deletion_workflow_incomplete', 'the Edge completion boundary also requires finalized ordinary work'
);
RESET ROLE;
SELECT results_eq(
  $$ SELECT content, sender_id FROM public.messages WHERE id = '00000000-0000-4000-8000-0000000d0637' $$,
  $$ VALUES ('[deleted]'::TEXT, NULL::UUID) $$,
  'only the intended restored message is minimized'
);
SELECT results_eq(
  $$ SELECT snapshot FROM replay_handling_state $$,
  $$ SELECT snapshot FROM replay_handling_before $$,
  'database replay preserves message classification and conversation handling state'
);
SELECT is((SELECT last_message_preview FROM public.conversations WHERE id = '00000000-0000-4000-8000-0000000d0635'),
  NULL::TEXT, 'Signed replay removes the restored conversation preview');
SELECT is((SELECT body FROM public.notifications WHERE title = 'Replay excerpt'
  AND conversation_id = '00000000-0000-4000-8000-0000000d0635'), NULL::TEXT,
  'Signed replay redacts the restored notification excerpt');
SELECT is((SELECT body FROM public.notifications WHERE title = 'Replay excerpt'
  AND conversation_id = '00000000-0000-4000-8000-0000000d0636'), 'Synthetic unrelated content',
  'Signed replay preserves the unrelated notification excerpt');
SELECT is(
  (SELECT content FROM public.messages WHERE id = '00000000-0000-4000-8000-0000000d0638'),
  'Synthetic unrelated content', 'the unrelated message remains intact'
);
SELECT is((SELECT access_state FROM private.restore_recovery_control WHERE singleton), 'blocked',
  'business access remains blocked while replay is incomplete');
SELECT is((SELECT count(*) FROM private.restore_recovery_authority_manifests
  WHERE event_id = '00000000-0000-4000-8000-0000000d0640'), 1::BIGINT,
  'the successor blocked during the lease did not persist');

-- Model a synthetic completed workflow only to verify the receipt contract.
UPDATE private.conversation_deletion_steps
SET status = 'completed', completed_at = now()
WHERE request_id = (SELECT id FROM replay_execution_request) AND step_name <> 'database_content';
UPDATE public.conversation_deletion_requests
SET status = 'active_system_completed', active_system_completed_at = now()
WHERE id = (SELECT id FROM replay_execution_request);
INSERT INTO private.deletion_completion_ledger
  (request_kind, request_id, policy_version, active_system_completed_at, evidence_hash)
SELECT 'conversation', id, 'p04-2026-11-11', now() - interval '1 day', repeat('c', 64)
FROM replay_execution_request;
SET LOCAL ROLE service_role;
SELECT throws_ok(
  $$ SELECT public.complete_restore_deletion_workflow_replay_for_server(event_id, 2, request_kind, request_id, claim_token)
     FROM replay_execution_claim $$,
  'P0001', 'recovery_deletion_completion_unverified', 'an older receipt does not certify a current replay'
);
RESET ROLE;
UPDATE private.deletion_completion_ledger SET active_system_completed_at = now()
WHERE request_kind = 'conversation' AND request_id = (SELECT id FROM replay_execution_request);
UPDATE public.notifications SET body = 'Historic replay fixture' WHERE title = 'Replay excerpt'
  AND conversation_id = '00000000-0000-4000-8000-0000000d0635';
SET LOCAL ROLE service_role;
SELECT is_empty($$ SELECT s.* FROM replay_execution_claim r
  CROSS JOIN LATERAL public.claim_restore_deletion_workflow_step_for_server(
    r.event_id, 2, r.request_kind, r.request_id, r.claim_token) s $$,
  'Signed replay can repair recorded historical completion without reclaiming an already completed step');
RESET ROLE;
SELECT is((SELECT body FROM public.notifications WHERE title = 'Replay excerpt'
  AND conversation_id = '00000000-0000-4000-8000-0000000d0635'), NULL::TEXT,
  'The bound replay removed the restored historical excerpt before accepting completion');
SET LOCAL ROLE service_role;
SELECT lives_ok(
  $$ SELECT public.complete_restore_deletion_workflow_replay_for_server(event_id, 2, request_kind, request_id, claim_token)
     FROM replay_execution_claim $$,
  'the finalized workflow and matching authoritative receipt can certify the replay'
);
RESET ROLE;
SELECT results_eq(
  $$ SELECT access_state, recovery_deletion_replay_enabled FROM private.restore_recovery_control WHERE singleton $$,
  $$ VALUES ('blocked'::TEXT, FALSE) $$,
  'verified replay never releases the recovery lock'
);

SELECT * FROM finish();
ROLLBACK;
