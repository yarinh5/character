BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(10);

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
VALUES ('00000000-0000-4000-8000-000000100801', 'authenticated', 'authenticated',
  'wp10-step-order@example.invalid', now(), '{}', '{}');
INSERT INTO public.account_deletion_requests (
  id, user_id, idempotency_key, status, requested_at, confirmed_at,
  cancellation_deadline, irreversible_started_at, content_deletion_due_at, retention_policy_version
) VALUES (
  '00000000-0000-4000-8000-000000100802', '00000000-0000-4000-8000-000000100801',
  '00000000-0000-4000-8000-000000100803', 'ready_for_deletion', now() - interval '8 days',
  now() - interval '8 days', now() - interval '1 day', now(), now() + interval '21 days', 'p04-2026-11-11'
);
INSERT INTO private.account_deletion_steps (request_id, step_name)
SELECT '00000000-0000-4000-8000-000000100802'::uuid, step_name
FROM unnest(ARRAY['session_revocation', 'database_content', 'storage',
  'retention_minimization', 'auth_delete', 'finalize']) AS steps(step_name);

UPDATE public.system_settings SET value = 'true'::jsonb WHERE key = 'account_deletion_irreversible_enabled';
SET LOCAL "request.jwt.claim.role" = 'service_role';

CREATE FUNCTION pg_temp.claim_step() RETURNS text LANGUAGE sql AS $$
  SELECT step_name FROM public.claim_account_deletion_step_for_server('00000000-0000-4000-8000-000000100802');
$$;

SET LOCAL ROLE service_role;
SELECT is(pg_temp.claim_step(), NULL::text, 'Background work cannot claim or pass pending revocation');
RESET ROLE;

UPDATE private.account_deletion_steps SET status = 'processing', claim_token = gen_random_uuid(),
  lease_expires_at = clock_timestamp() - interval '1 second'
WHERE request_id = '00000000-0000-4000-8000-000000100802' AND step_name = 'session_revocation';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.claim_step(), NULL::text, 'An expired revocation lease is not a background retry');
RESET ROLE;

UPDATE private.account_deletion_steps SET status = 'completed', completed_at = now(),
  claim_token = NULL, lease_expires_at = NULL
WHERE request_id = '00000000-0000-4000-8000-000000100802' AND step_name = 'session_revocation';

SET LOCAL ROLE service_role;
SELECT is(pg_temp.claim_step(), 'database_content', 'Completed revocation admits database content');
SAVEPOINT during_database;
SELECT COALESCE(pg_temp.claim_step(), '') AS during_database \gset
ROLLBACK TO SAVEPOINT during_database;
SELECT is(:'during_database'::text, '', 'An active DB lease does not admit Storage');
RESET ROLE;

UPDATE private.account_deletion_steps SET status = 'failed', failure_code = 'database_deletion_failed',
  claim_token = NULL, lease_expires_at = NULL
WHERE request_id = '00000000-0000-4000-8000-000000100802' AND step_name = 'database_content';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.claim_step(), 'database_content', 'A failed database step remains retryable');
RESET ROLE;
UPDATE private.account_deletion_steps SET status = 'failed', attempt_count = 5,
  failure_code = 'database_deletion_failed', claim_token = NULL, lease_expires_at = NULL
WHERE request_id = '00000000-0000-4000-8000-000000100802' AND step_name = 'database_content';

SET LOCAL ROLE service_role;
SAVEPOINT after_exhaustion;
SELECT COALESCE(pg_temp.claim_step(), '') AS after_exhaustion \gset
ROLLBACK TO SAVEPOINT after_exhaustion;
SELECT is(:'after_exhaustion'::text, '', 'Five failed DB attempts do not fall through to Storage');
RESET ROLE;
SELECT is(
  (SELECT attempt_count FROM private.account_deletion_steps
   WHERE request_id = '00000000-0000-4000-8000-000000100802' AND step_name = 'storage'),
  0, 'A blocked Storage step has not been attempted'
);

SAVEPOINT missing_database;
DELETE FROM private.account_deletion_steps
WHERE request_id = '00000000-0000-4000-8000-000000100802' AND step_name = 'database_content';
SET LOCAL ROLE service_role;
SELECT COALESCE(pg_temp.claim_step(), '') AS missing_database \gset
ROLLBACK TO SAVEPOINT missing_database;
SELECT is(:'missing_database'::text, '', 'A missing DB predecessor fails closed');

UPDATE private.account_deletion_steps SET status = 'completed', completed_at = now()
WHERE request_id = '00000000-0000-4000-8000-000000100802' AND step_name = 'database_content';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.claim_step(), 'storage', 'Completed DB step admits Storage');
SELECT is(pg_temp.claim_step(), NULL::text, 'An active Storage lease cannot be claimed again');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
