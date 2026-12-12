BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(10);

INSERT INTO auth.users (id, aud, role, email, raw_app_meta_data, raw_user_meta_data)
VALUES ('00000000-0000-4000-8000-000000100201', 'authenticated', 'authenticated',
  'wp10-financial-policy@example.invalid', '{}', '{}');

INSERT INTO public.account_deletion_requests (
  id, user_id, idempotency_key, status, requested_at, confirmed_at,
  cancellation_deadline, irreversible_started_at, content_deletion_due_at, retention_policy_version
) VALUES (
  '00000000-0000-4000-8000-000000100202', '00000000-0000-4000-8000-000000100201',
  gen_random_uuid(), 'processing', now() - interval '9 days', now() - interval '9 days',
  now() - interval '2 days', now() - interval '1 day', now() + interval '21 days',
  'p04-2026-11-11'
);

INSERT INTO private.account_deletion_steps (
  request_id, step_name, status, attempt_count, claimed_at, claim_token, lease_expires_at
) VALUES ('00000000-0000-4000-8000-000000100202', 'retention_minimization', 'processing', 1,
  now(), '00000000-0000-4000-8000-000000100203', now() + interval '5 minutes');

INSERT INTO private.deletion_retention_policy (
  policy_version, subject_kind, record_type, anchor_kind, retention_interval,
  decision_status, blocks_step, notes, personal_fields, business_need, minimization_action
)
SELECT 'synthetic-wp10-financial-v1', subject_kind, record_type, anchor_kind, retention_interval,
  decision_status, blocks_step, notes, personal_fields, business_need, minimization_action
FROM private.deletion_retention_policy WHERE policy_version = 'p04-2026-11-11';

SELECT set_config('request.jwt.claim.role', 'service_role', true);

CREATE FUNCTION pg_temp.evaluate_retention() RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.execute_account_retention_minimization_for_server(
    '00000000-0000-4000-8000-000000100202', '00000000-0000-4000-8000-000000100203'
  );
$$;

SAVEPOINT stock_policy;
SELECT is(pg_temp.evaluate_retention()->>'completion_ready', 'false',
  'The default financial decision remains fail-closed');
ROLLBACK TO SAVEPOINT stock_policy;

SAVEPOINT missing_policy;
UPDATE public.account_deletion_requests SET retention_policy_version = 'unregistered-wp10-policy'
WHERE id = '00000000-0000-4000-8000-000000100202';
SELECT is(pg_temp.evaluate_retention()->>'completion_ready', 'false',
  'An unregistered version cannot permit completion');
ROLLBACK TO SAVEPOINT missing_policy;

UPDATE public.account_deletion_requests SET retention_policy_version = 'synthetic-wp10-financial-v1'
WHERE id = '00000000-0000-4000-8000-000000100202';

SELECT is(pg_temp.evaluate_retention()->>'completion_ready', 'false',
  'A private version without an approved financial decision still blocks');

UPDATE private.deletion_retention_policy
SET decision_status = 'approved', retention_interval = interval '30 days'
WHERE policy_version = 'synthetic-wp10-financial-v1' AND subject_kind = 'account'
  AND record_type = 'financial_records';
SELECT is(pg_temp.evaluate_retention()->>'completion_ready', 'false',
  'An approved but unsupported anchor cannot permit completion');

UPDATE private.deletion_retention_policy
SET anchor_kind = 'confirmed_at'
WHERE policy_version = 'synthetic-wp10-financial-v1' AND subject_kind = 'account'
  AND record_type = 'financial_records';

SELECT is(pg_temp.evaluate_retention()->>'completion_ready', 'true',
  'A complete versioned preservation decision permits active-system completion');
SELECT is((SELECT ROW(outcome, decision_status, policy_version, (due_at - anchor_at)::text)::text
  FROM private.deletion_retention_results WHERE request_id = '00000000-0000-4000-8000-000000100202'
    AND record_type = 'financial_records'),
  '(retained_until,approved,synthetic-wp10-financial-v1,"30 days")',
  'Financial retention is based on the pinned version and confirmation anchor');
SELECT is((SELECT outcome FROM private.deletion_retention_results
  WHERE request_id = '00000000-0000-4000-8000-000000100202' AND record_type = 'backups'),
  'provider_unverified', 'Active-system readiness does not verify backup expiry');

INSERT INTO private.deletion_holds (subject_kind, subject_id, record_type, reason, review_at)
VALUES ('account', '00000000-0000-4000-8000-000000100201', 'financial_records',
  'synthetic targeted hold', now() + interval '1 day');

SELECT is(pg_temp.evaluate_retention()->>'completion_ready', 'false',
  'An active targeted hold still blocks an approved version');
SELECT is((SELECT outcome FROM private.deletion_retention_results
  WHERE request_id = '00000000-0000-4000-8000-000000100202' AND record_type = 'financial_records'),
  'held', 'The financial hold takes precedence over policy approval');

UPDATE private.deletion_holds SET released_at = clock_timestamp()
WHERE subject_id = '00000000-0000-4000-8000-000000100201' AND record_type = 'financial_records';
UPDATE private.deletion_retention_policy SET retention_interval = interval '1 day'
WHERE policy_version = 'synthetic-wp10-financial-v1' AND subject_kind = 'account'
  AND record_type = 'financial_records';

SELECT is(pg_temp.evaluate_retention()->>'completion_ready', 'false',
  'An expired preservation window is not implicit permission to dispose');

SELECT * FROM finish();
ROLLBACK;
