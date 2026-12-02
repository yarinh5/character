BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

CREATE FUNCTION pg_temp.fixture_id(n INTEGER) RETURNS UUID LANGUAGE sql IMMUTABLE AS $$
  SELECT ('82080000-0000-4000-8000-' || lpad(n::TEXT, 12, '0'))::UUID;
$$;
INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
SELECT pg_temp.fixture_id(n), 'authenticated', 'authenticated', 'm208-retention-' || n || '@example.invalid', now(), '{}', '{}'
FROM generate_series(1, 4) AS n;
INSERT INTO public.user_roles (user_id, role) VALUES (pg_temp.fixture_id(3), 'admin');
INSERT INTO public.operators (id, user_id, full_name) VALUES (pg_temp.fixture_id(5), pg_temp.fixture_id(4), 'Fixture operator');
INSERT INTO public.characters (id, name) VALUES (pg_temp.fixture_id(6), 'Fixture character');
INSERT INTO public.conversations (id, client_id, character_id)
VALUES (pg_temp.fixture_id(7), pg_temp.fixture_id(1), pg_temp.fixture_id(6)),
  (pg_temp.fixture_id(8), pg_temp.fixture_id(2), pg_temp.fixture_id(6));
INSERT INTO public.messages (conversation_id, sender_type, sender_id, content)
VALUES (pg_temp.fixture_id(7), 'client', pg_temp.fixture_id(1), 'Target synthetic excerpt'),
  (pg_temp.fixture_id(8), 'client', pg_temp.fixture_id(2), 'Unrelated synthetic excerpt');
INSERT INTO public.notifications (user_id, type, title, body, conversation_id, link) VALUES
  (pg_temp.fixture_id(4), 'new_message', 'Staff copy', 'Target synthetic excerpt', pg_temp.fixture_id(7), NULL),
  (pg_temp.fixture_id(3), 'new_message', 'Old staff copy', 'Target synthetic excerpt', NULL, '/operator/chat/' || pg_temp.fixture_id(7)::TEXT),
  (pg_temp.fixture_id(4), 'new_message', 'Control copy', 'Unrelated synthetic excerpt', pg_temp.fixture_id(8), NULL);
INSERT INTO public.reports (id, reporter_id, reason, details, status)
VALUES (pg_temp.fixture_id(11), pg_temp.fixture_id(1), 'Synthetic safety record', 'Synthetic details', 'resolved');
CREATE TEMP TABLE original_client_closure AS
SELECT resolved_at FROM public.reports WHERE id = pg_temp.fixture_id(11);
INSERT INTO public.operator_client_reports (id, operator_id, client_id, conversation_id, reason)
VALUES (pg_temp.fixture_id(12), pg_temp.fixture_id(5), pg_temp.fixture_id(1), pg_temp.fixture_id(7), 'Synthetic open report');

INSERT INTO private.deletion_retention_policy (
  policy_version, subject_kind, record_type, anchor_kind, retention_interval,
  decision_status, blocks_step, notes, personal_fields, business_need, minimization_action
)
SELECT 'fixture-m208-approved', subject_kind, record_type,
  CASE WHEN record_type = 'financial_records' THEN 'confirmed_at' ELSE anchor_kind END,
  CASE WHEN record_type = 'financial_records' THEN interval '90 days' ELSE retention_interval END,
  CASE WHEN record_type = 'financial_records' THEN 'approved' ELSE decision_status END,
  blocks_step, notes, personal_fields, business_need, minimization_action
FROM private.deletion_retention_policy WHERE policy_version = 'p04-2026-11-11' AND subject_kind = 'account';
INSERT INTO public.account_deletion_requests (
  id, user_id, idempotency_key, status, confirmed_at, requested_at, cancellation_deadline,
  irreversible_started_at, content_deletion_due_at, retention_policy_version
) VALUES (pg_temp.fixture_id(9), pg_temp.fixture_id(1), pg_temp.fixture_id(10), 'processing',
  now() - interval '9 days', now() - interval '9 days', now() - interval '2 days',
  now() - interval '1 day', now() + interval '21 days', 'fixture-m208-approved');
INSERT INTO private.account_deletion_steps (request_id, step_name, status)
SELECT pg_temp.fixture_id(9), step, CASE WHEN step = 'session_revocation' THEN 'completed' ELSE 'pending' END
FROM unnest(ARRAY['session_revocation','database_content','storage','retention_minimization','auth_delete','finalize']) AS step;
UPDATE public.system_settings SET value = 'true'::JSONB WHERE key = 'account_deletion_irreversible_enabled';

SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT claim_token AS db_token FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9)) WHERE step_name = 'database_content' \gset
RESET ROLE;
INSERT INTO private.deletion_holds (subject_kind, subject_id, record_type, reason, review_at)
VALUES ('conversation', pg_temp.fixture_id(7), 'personal_content', 'Cross-scope fixture', now() + interval '1 day');
SET LOCAL ROLE service_role;
SELECT throws_like(
  format('SELECT public.execute_account_deletion_database_step_for_server(%L::uuid, %L::uuid)', pg_temp.fixture_id(9), :'db_token'),
  'deletion_subject_held', 'A conversation hold stops account content deletion');
SELECT is((SELECT content FROM public.messages WHERE conversation_id = pg_temp.fixture_id(7) LIMIT 1),
  'Target synthetic excerpt', 'Cross-scope hold preserves account message text');
RESET ROLE;
UPDATE private.deletion_holds SET released_at = clock_timestamp()
WHERE subject_kind = 'conversation' AND subject_id = pg_temp.fixture_id(7) AND reason = 'Cross-scope fixture';
SET LOCAL ROLE service_role;
SELECT public.execute_account_deletion_database_step_for_server(pg_temp.fixture_id(9), :'db_token') AS db_evidence \gset
SELECT public.complete_account_deletion_step_for_server(pg_temp.fixture_id(9), 'database_content', :'db_token', :'db_evidence');
RESET ROLE;
SELECT is((SELECT last_message_preview FROM public.conversations WHERE id = pg_temp.fixture_id(7)), NULL::TEXT,
  'Account deletion removes the conversation preview');
SELECT results_eq($$SELECT title, body FROM public.notifications WHERE title IN ('Staff copy','Old staff copy','Control copy') ORDER BY title$$,
  $$VALUES ('Control copy'::TEXT,'Unrelated synthetic excerpt'::TEXT), ('Old staff copy',NULL), ('Staff copy',NULL)$$,
  'Account deletion clears other recipients and old route-only copies and preserves an unrelated excerpt');
SELECT is((SELECT last_message_preview FROM public.conversations WHERE id = pg_temp.fixture_id(8)), 'Unrelated synthetic excerpt',
  'Another account keeps its conversation preview');

SET LOCAL ROLE service_role;
SELECT claim_token AS storage_token FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9)) WHERE step_name = 'storage' \gset
SELECT public.summarize_deletion_storage_step_for_server('account', pg_temp.fixture_id(9), :'storage_token') AS storage_evidence \gset
SELECT public.complete_account_deletion_step_for_server(pg_temp.fixture_id(9), 'storage', :'storage_token', :'storage_evidence');
SELECT claim_token AS first_retention_token FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9))
WHERE step_name = 'retention_minimization' \gset
SELECT public.execute_account_retention_minimization_for_server(pg_temp.fixture_id(9), :'first_retention_token') AS first_result \gset
SELECT is(:'first_result'::JSONB #>> '{results,safety_reports,outcome}', 'pending_anchor', 'An open operator report blocks retention');
SELECT public.block_account_retention_minimization_for_server(pg_temp.fixture_id(9), :'first_retention_token', :'first_result');
SELECT is_empty($$SELECT * FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9))$$,
  'The worker waits while the incident is still open');
RESET ROLE;

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture_id(3)::TEXT, true);
SELECT public.admin_update_operator_client_report(pg_temp.fixture_id(12), 1, 'closed', 'Synthetic closure');
RESET ROLE;
SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT claim_token AS next_retention_token FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9))
WHERE step_name = 'retention_minimization' \gset
SELECT public.execute_account_retention_minimization_for_server(pg_temp.fixture_id(9), :'next_retention_token') AS closed_result \gset
SELECT is(:'closed_result'::JSONB ->> 'completion_ready', 'true', 'The last moderation closure allows the real worker to resume');
RESET ROLE;
SELECT is((SELECT resolved_at FROM public.reports WHERE id = pg_temp.fixture_id(11)),
  (SELECT resolved_at FROM original_client_closure), 'Personal-data minimization preserves the client report closure time');
SELECT results_eq($$ SELECT anchor_at, due_at FROM private.deletion_retention_results
  WHERE request_id = pg_temp.fixture_id(9) AND record_type = 'safety_reports' $$,
  $$ SELECT resolved_at, resolved_at + interval '24 months' FROM public.operator_client_reports WHERE id = pg_temp.fixture_id(12) $$,
  'The latest closure in either source anchors the 24-month window');

INSERT INTO private.deletion_holds (id, subject_kind, subject_id, record_type, reason, review_at)
VALUES (pg_temp.fixture_id(13), 'account', pg_temp.fixture_id(1), 'safety_reports', 'Synthetic safety hold', now() + interval '1 day');
SET LOCAL ROLE service_role;
SELECT public.execute_account_retention_minimization_for_server(pg_temp.fixture_id(9), :'next_retention_token') AS held_result \gset
SELECT is(:'held_result'::JSONB #>> '{results,safety_reports,outcome}', 'held', 'An explicit safety hold still takes precedence over closure');
SELECT is(:'held_result'::JSONB ->> 'completion_ready', 'false', 'Auth stays blocked by an explicit safety hold');
RESET ROLE;
UPDATE private.deletion_holds SET released_at = clock_timestamp() WHERE id = pg_temp.fixture_id(13);
SET LOCAL ROLE service_role;
SELECT public.execute_account_retention_minimization_for_server(pg_temp.fixture_id(9), :'next_retention_token') AS ready_result \gset
SELECT public.complete_account_deletion_step_for_server(pg_temp.fixture_id(9), 'retention_minimization', :'next_retention_token', :'ready_result');
SELECT is((SELECT step_name FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9))), 'auth_delete',
  'Only completed retention admits the dependent Auth claim');
RESET ROLE;

-- A completed pre-upgrade request can still have copied text. Exercise its
-- ordinary retry entry point without reopening or rewriting a prior receipt.
UPDATE public.account_deletion_requests SET status = 'active_system_completed',
  active_system_completed_at = now(), completed_at = now() WHERE id = pg_temp.fixture_id(9);
UPDATE private.account_deletion_steps SET status = 'completed', completed_at = now(), claim_token = NULL,
  lease_expires_at = NULL WHERE request_id = pg_temp.fixture_id(9) AND status <> 'completed';
UPDATE public.conversations SET last_message_preview = 'Historic fixture' WHERE id = pg_temp.fixture_id(7);
UPDATE public.notifications SET body = 'Historic fixture' WHERE title = 'Old staff copy';
INSERT INTO private.deletion_completion_ledger
  (request_kind, request_id, policy_version, active_system_completed_at, evidence_hash)
VALUES ('account', pg_temp.fixture_id(9), 'fixture-m208-approved', now(), repeat('f', 64));
SAVEPOINT historic_restore_import;
SET LOCAL ROLE service_role;
SELECT public.begin_restore_recovery_for_server(pg_temp.fixture_id(16),
  'historic-excerpt-lock', 'historic-excerpt-authority', 'historic-excerpt-snapshot',
  now(), pg_temp.fixture_id(3), repeat('a', 64));
SELECT public.import_restore_recovery_manifest_for_server(pg_temp.fixture_id(16), 1,
  'historic-excerpt-manifest', 'historic-excerpt-authority', 1, NULL, repeat('b',64), now(), now(), TRUE);
SELECT public.stage_restore_deletion_replay_for_server(pg_temp.fixture_id(16), 1,
  'historic-excerpt-manifest', 'account', pg_temp.fixture_id(9), 'fixture-m208-approved', now(), repeat('f',64), FALSE);
SELECT public.finalize_restore_recovery_import_for_server(pg_temp.fixture_id(16), 1);
RESET ROLE;
SELECT concat_ws('/', replay.status, requirement.status, (SELECT count(*) FROM private.completed_deletion_excerpt_repairs
  WHERE request_id = pg_temp.fixture_id(9))) AS historical_import_observation
FROM private.restore_recovery_deletion_replay replay JOIN private.restore_recovery_requirements requirement USING(event_id)
WHERE replay.event_id = pg_temp.fixture_id(16) AND requirement.requirement_name = 'deletion_replay' \gset
SET LOCAL ROLE service_role;
SELECT public.authorize_restore_deletion_replay_for_server(pg_temp.fixture_id(16), 2, repeat('d',64));
SELECT claim_token AS historical_replay_token FROM public.claim_current_restore_deletion_replay_for_server(pg_temp.fixture_id(16), 2) \gset
SELECT * FROM public.claim_restore_deletion_workflow_step_for_server(pg_temp.fixture_id(16), 2, 'account',
  pg_temp.fixture_id(9), :'historical_replay_token');
SELECT public.complete_restore_deletion_workflow_replay_for_server(pg_temp.fixture_id(16), 2, 'account',
  pg_temp.fixture_id(9), :'historical_replay_token');
RESET ROLE;
SELECT concat_ws('/', replay.status, requirement.status, (SELECT count(*) FROM private.completed_deletion_excerpt_repairs
  WHERE request_id = pg_temp.fixture_id(9))) AS historical_replay_result
FROM private.restore_recovery_deletion_replay replay JOIN private.restore_recovery_requirements requirement USING(event_id)
WHERE replay.event_id = pg_temp.fixture_id(16) AND requirement.requirement_name = 'deletion_replay' \gset
ROLLBACK TO SAVEPOINT historic_restore_import;
SELECT is(:'historical_import_observation'::TEXT, 'pending/pending/1',
  'A signed manifest with a matching old receipt queues actual residual excerpts for replay');
SELECT is(:'historical_replay_result'::TEXT, 'replayed/verified/0',
  'The normal authorized replay repairs the old receipt scope before verifying deletion coverage');
INSERT INTO private.deletion_holds (id, subject_kind, subject_id, record_type, reason, review_at)
VALUES (pg_temp.fixture_id(14), 'conversation', pg_temp.fixture_id(7), 'personal_content', 'Historic media hold', now()+interval '1 day');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture_id(3)::TEXT, true);
SELECT is_empty($$ SELECT body FROM public.notifications WHERE title = 'Old staff copy' $$,
  'The recipient cannot read a historical linked excerpt pending a permitted repair');
RESET ROLE;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT is_empty($$ SELECT * FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9)) $$,
  'A retry respects a held conversation within an already completed account request');
SELECT is((SELECT last_message_preview FROM public.conversations WHERE id = pg_temp.fixture_id(7)), 'Historic fixture',
  'The hold preserves its underlying copy');
UPDATE private.deletion_holds SET released_at = clock_timestamp() WHERE id = pg_temp.fixture_id(14);
UPDATE public.system_settings SET value = 'false'::JSONB WHERE key = 'account_deletion_irreversible_enabled';
SELECT is_empty($$ SELECT * FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9)) $$,
  'Disabling irreversible work also disables historical correction');
SELECT is((SELECT count(*) FROM private.completed_deletion_excerpt_repairs WHERE request_id = pg_temp.fixture_id(9)), 1::BIGINT,
  'The scoped inventory keeps the pending conversation visible to operations');
UPDATE public.system_settings SET value = 'true'::JSONB WHERE key = 'account_deletion_irreversible_enabled';
SET LOCAL ROLE service_role;
SELECT is_empty($$ SELECT * FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9)) $$,
  'An authorized retry repairs the verified completed scope without granting a new destructive step');
SELECT is_empty($$ SELECT * FROM public.claim_account_deletion_step_for_server(pg_temp.fixture_id(9)) $$,
  'Repeating that historical retry is inert');
RESET ROLE;
SELECT is((SELECT count(*) FROM private.completed_deletion_excerpt_repairs WHERE request_id = pg_temp.fixture_id(9)), 0::BIGINT,
  'The old conversation preview and notification copy are physically redacted');
SELECT is((SELECT evidence_hash FROM private.deletion_completion_ledger WHERE request_id = pg_temp.fixture_id(9)),
  repeat('f', 64), 'The historical signed receipt keeps its digest');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE action = 'deletion.excerpts_repaired' AND entity_id = pg_temp.fixture_id(9)::TEXT),
  1::BIGINT, 'One audit records the correction across repeated worker invocations');
SELECT * FROM finish();
ROLLBACK;
