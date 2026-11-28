BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(26);

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at) VALUES
  ('00000000-0000-4000-8000-0000000d0650', 'authenticated', 'authenticated', 'p06-retention-admin@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000d0651', 'authenticated', 'authenticated', 'p06-retention-subject@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000d0652', 'authenticated', 'authenticated', 'p06-retention-control@example.invalid', now());
INSERT INTO public.user_roles (user_id, role)
VALUES ('00000000-0000-4000-8000-0000000d0650', 'admin');
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
VALUES ('00000000-0000-4000-8000-0000000d0651', 77, 100, 23)
ON CONFLICT (user_id) DO UPDATE SET balance = 77, lifetime_earned = 100, lifetime_spent = 23;
INSERT INTO public.credit_transactions (id, user_id, amount, balance_after, type, reason, metadata) VALUES
  ('00000000-0000-4000-8000-0000000d0653', '00000000-0000-4000-8000-0000000d0651', 10, 77,
    'admin_adjustment', 'synthetic contact', '{"email":"subject@example.invalid","reference":"target"}'),
  ('00000000-0000-4000-8000-0000000d0654', '00000000-0000-4000-8000-0000000d0651', 50, 77,
    'package_purchase', 'protected record', '{"email":"subject@example.invalid","reference":"financial"}'),
  ('00000000-0000-4000-8000-0000000d0655', '00000000-0000-4000-8000-0000000d0652', 10, 10,
    'admin_adjustment', 'synthetic control', '{"email":"control@example.invalid","reference":"control"}');
INSERT INTO public.account_deletion_requests (
  id, user_id, idempotency_key, status, requested_at, confirmed_at, cancellation_deadline,
  irreversible_started_at, content_deletion_due_at, retention_policy_version
) VALUES (
  '00000000-0000-4000-8000-0000000d0656', '00000000-0000-4000-8000-0000000d0651',
  '00000000-0000-4000-8000-0000000d0657', 'processing', now() - interval '9 days',
  now() - interval '9 days', now() - interval '2 days', now() - interval '1 day',
  now() + interval '21 days', 'p04-2026-11-11'
);
INSERT INTO private.account_deletion_steps (request_id, step_name, status, completed_at)
SELECT '00000000-0000-4000-8000-0000000d0656', step_name,
  CASE WHEN step_name = 'retention_minimization' THEN 'pending' ELSE 'completed' END,
  CASE WHEN step_name <> 'retention_minimization' THEN now() END
FROM unnest(ARRAY['session_revocation', 'database_content', 'storage', 'retention_minimization']) step_name;
UPDATE public.system_settings SET value = 'true'::JSONB WHERE key = 'account_deletion_irreversible_enabled';

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
DO $fixture$
DECLARE event_id CONSTANT UUID := '00000000-0000-4000-8000-0000000d0658';
BEGIN
  PERFORM public.begin_restore_recovery_for_server(
    event_id, 'account-retention-lock', 'account-retention-authority', 'account-retention-snapshot',
    now(), '00000000-0000-4000-8000-0000000d0650', repeat('a', 64)
  );
  PERFORM public.import_restore_recovery_manifest_for_server(
    event_id, 1, 'account-retention-manifest', 'account-retention-authority',
    1, NULL, repeat('b', 64), now(), now(), TRUE
  );
  PERFORM public.stage_restore_deletion_replay_for_server(
    event_id, 1, 'account-retention-manifest', 'account', '00000000-0000-4000-8000-0000000d0656',
    'p04-2026-11-11', now(), repeat('c', 64), FALSE
  );
  PERFORM public.finalize_restore_recovery_import_for_server(event_id, 1);
  PERFORM public.authorize_restore_deletion_replay_for_server(event_id, 2, repeat('d', 64));
END;
$fixture$;
CREATE TEMP TABLE replay_account_claim ON COMMIT DROP AS
SELECT * FROM public.claim_current_restore_deletion_replay_for_server('00000000-0000-4000-8000-0000000d0658', 2);
CREATE TEMP TABLE retention_claim ON COMMIT DROP AS
SELECT step.* FROM replay_account_claim claim
CROSS JOIN LATERAL public.claim_restore_deletion_workflow_step_for_server(
  claim.event_id, 2, claim.request_kind, claim.request_id, claim.claim_token
) step;
SELECT is((SELECT step_name FROM retention_claim), 'retention_minimization', 'The fenced worker claims the real retention step');
SELECT lives_ok(
  $$ SELECT public.begin_restore_deletion_mutation_for_server(
       claim.event_id, 2, claim.request_kind, claim.request_id, claim.claim_token,
       step.step_name, step.claim_token
     ) FROM replay_account_claim claim JOIN retention_claim step USING (request_id) $$,
  'The current replay and deletion leases authorize starting the retention operation'
);
SELECT throws_ok(
  $$ UPDATE public.credit_transactions SET amount = amount + 1
     WHERE id = '00000000-0000-4000-8000-0000000d0653' $$,
  '42501', 'system_recovery_blocked', 'Ordinary ledger mutation is blocked even with live replay work'
);
SELECT throws_ok(
  $$ UPDATE public.credit_wallets SET balance = balance + 1
     WHERE user_id = '00000000-0000-4000-8000-0000000d0651' $$,
  '42501', 'system_recovery_blocked', 'Wallet mutations remain blocked'
);
SELECT throws_ok(
  $$ SELECT public.execute_restore_deletion_workflow_db_step_for_server(
       claim.event_id, 1, claim.request_kind, claim.request_id, claim.claim_token,
       step.step_name, step.claim_token
     ) FROM replay_account_claim claim JOIN retention_claim step USING (request_id) $$,
  'P0001', 'restore_recovery_event_stale', 'A stale event cannot enter retention execution'
);
SELECT throws_ok(
  $$ SELECT public.execute_account_retention_minimization_for_server(request_id, claim_token) FROM retention_claim $$,
  '42501', 'system_recovery_blocked', 'The ordinary worker alone cannot minimize ledger metadata under the freeze'
);

SAVEPOINT forced_credit_write_failure;
RESET ROLE;
ALTER TABLE public.credit_transactions ADD CONSTRAINT p06_test_reject_minimized_reason
  CHECK (id <> '00000000-0000-4000-8000-0000000d0653' OR reason <> '[minimized]') NOT VALID;
SET LOCAL ROLE service_role;
SELECT throws_ok(
  $$ SELECT public.execute_restore_deletion_workflow_db_step_for_server(
       claim.event_id, 2, claim.request_kind, claim.request_id, claim.claim_token,
       step.step_name, step.claim_token
     ) FROM replay_account_claim claim JOIN retention_claim step USING (request_id) $$,
  '23514', NULL, 'A ledger error after scope creation propagates'
);
RESET ROLE;
SELECT is_empty(
  $$ SELECT * FROM private.restore_credit_minimization_scope $$,
  'A caught error rolls back the scoped permission'
);
SELECT ok((SELECT mutation_pending FROM private.restore_recovery_deletion_replay
  WHERE request_id = '00000000-0000-4000-8000-0000000d0656'),
  'An unconfirmed mutation remains fenced when the operation fails');
ROLLBACK TO SAVEPOINT forced_credit_write_failure;

SELECT lives_ok(
  $$ CREATE TEMP TABLE replay_retention_result ON COMMIT DROP AS
     SELECT public.execute_restore_deletion_workflow_db_step_for_server(
       claim.event_id, 2, claim.request_kind, claim.request_id, claim.claim_token,
       step.step_name, step.claim_token
     ) AS result FROM replay_account_claim claim JOIN retention_claim step USING (request_id) $$,
  'The authorized retention step can minimize approved non-financial metadata during recovery'
);
SELECT results_eq(
  $$ SELECT result->>'completion_ready', result->'results'->'financial_records'->>'outcome'
     FROM pg_temp.replay_retention_result $$,
  $$ VALUES ('false'::TEXT, 'pending_legal'::TEXT) $$,
  'The step does not complete the account while financial classification is pending'
);
SELECT throws_ok(
  $$ UPDATE public.credit_transactions
     SET reason = '[minimized]', metadata = metadata - 'email'
     WHERE id = '00000000-0000-4000-8000-0000000d0653' $$,
  '42501', 'system_recovery_blocked', 'No scoped permission remains after the wrapper returns'
);
RESET ROLE;
SELECT is_empty(
  $$ SELECT * FROM private.restore_credit_minimization_scope $$,
  'No scoped permission survives successful execution'
);
SELECT results_eq(
  $$ SELECT amount, balance_after, reason::TEXT, metadata
     FROM public.credit_transactions WHERE id = '00000000-0000-4000-8000-0000000d0653' $$,
  $$ VALUES (10, 77, '[minimized]'::TEXT, '{"reference":"target"}'::JSONB) $$,
  'Only the ordinary credit record metadata is minimized'
);
SELECT results_eq(
  $$ SELECT reason::TEXT, metadata->>'email' FROM public.credit_transactions
     WHERE id IN ('00000000-0000-4000-8000-0000000d0654', '00000000-0000-4000-8000-0000000d0655') ORDER BY id $$,
  $$ VALUES ('protected record'::TEXT, 'subject@example.invalid'::TEXT),
            ('synthetic control'::TEXT, 'control@example.invalid'::TEXT) $$,
  'Financial classification and the unrelated account are not changed'
);
SELECT is((SELECT balance FROM public.credit_wallets WHERE user_id = '00000000-0000-4000-8000-0000000d0651'),
  77, 'Wallet balance is unchanged');
SELECT is((SELECT access_state FROM private.restore_recovery_control WHERE singleton), 'blocked',
  'Access remains frozen after the operation');
SELECT ok(
  NOT EXISTS (
    SELECT 1 FROM (VALUES ('public'), ('anon'), ('authenticated'), ('service_role')) AS role_name(name)
    WHERE has_table_privilege(role_name.name, 'private.restore_credit_minimization_scope',
      'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
  ),
  'No API role can read or establish the scoped permission directly'
);
SELECT ok(
  has_function_privilege('service_role',
    'public.execute_restore_deletion_workflow_db_step_for_server(uuid,integer,text,uuid,uuid,text,uuid)', 'EXECUTE')
  AND NOT EXISTS (
    SELECT 1 FROM (VALUES ('public'), ('anon'), ('authenticated')) AS role_name(name)
    WHERE has_function_privilege(role_name.name,
      'public.execute_restore_deletion_workflow_db_step_for_server(uuid,integer,text,uuid,uuid,text,uuid)', 'EXECUTE')
  ),
  'Replay execution remains service-only'
);

-- Test the trigger itself with a privileged fixture scope, independently of the worker filter.
INSERT INTO private.restore_credit_minimization_scope (backend_pid, transaction_id, user_id)
VALUES (pg_backend_pid(), pg_current_xact_id(), '00000000-0000-4000-8000-0000000d0651');
SET LOCAL ROLE service_role;
SELECT throws_ok(
  $$ UPDATE public.credit_transactions SET reason = '[minimized]', metadata = metadata - 'email'
     WHERE id = '00000000-0000-4000-8000-0000000d0655' $$,
  '42501', 'system_recovery_blocked', 'The trigger denies minimization for a different account'
);
SELECT throws_ok(
  $$ UPDATE public.credit_transactions SET reason = '[minimized]', metadata = metadata - 'email'
     WHERE id = '00000000-0000-4000-8000-0000000d0654' $$,
  '42501', 'system_recovery_blocked', 'The trigger denies minimization of protected package purchases'
);
SELECT throws_ok(
  $$ UPDATE public.credit_transactions SET amount = amount + 1
     WHERE id = '00000000-0000-4000-8000-0000000d0653' $$,
  '42501', 'system_recovery_blocked', 'The trigger denies changes to amounts within the scope'
);
SELECT throws_ok(
  $$ UPDATE public.credit_transactions SET metadata = metadata || '{"extra":true}'::JSONB
     WHERE id = '00000000-0000-4000-8000-0000000d0653' $$,
  '42501', 'system_recovery_blocked', 'The trigger denies arbitrary changes to metadata'
);
SELECT throws_ok(
  $$ UPDATE public.credit_transactions SET reason = 'other reason'
     WHERE id = '00000000-0000-4000-8000-0000000d0653' $$,
  '42501', 'system_recovery_blocked', 'The trigger denies arbitrary changes to the reason'
);
SELECT throws_ok(
  $$ INSERT INTO public.credit_transactions (user_id, amount, balance_after, type)
     VALUES ('00000000-0000-4000-8000-0000000d0651', 5, 82, 'admin_adjustment') $$,
  '42501', 'system_recovery_blocked', 'The trigger denies inserts within the scope'
);
SELECT throws_ok(
  $$ DELETE FROM public.credit_transactions WHERE id = '00000000-0000-4000-8000-0000000d0653' $$,
  '42501', 'system_recovery_blocked', 'The trigger denies deletes within the scope'
);
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
