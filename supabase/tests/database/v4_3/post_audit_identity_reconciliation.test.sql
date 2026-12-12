BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(8);

INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT id, 'authenticated', 'authenticated', email, 'offline-test', clock_timestamp(),
  '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb,
  clock_timestamp(), clock_timestamp()
FROM (VALUES
  ('00000000-0000-4000-8000-000000098001'::uuid, 'identity-admin@example.invalid'),
  ('00000000-0000-4000-8000-000000098002'::uuid, 'identity-client@example.invalid')
) AS fixture(id,email);
INSERT INTO public.user_roles (user_id,role)
VALUES ('00000000-0000-4000-8000-000000098001','admin');
CREATE TEMP TABLE identity_operation (id uuid);
SELECT set_config('request.jwt.claim.role', 'service_role', true);
INSERT INTO identity_operation SELECT public.begin_admin_identity_change_for_server(
  '00000000-0000-4000-8000-000000098001',
  '00000000-0000-4000-8000-000000098002', 'new-identity@example.invalid');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE action='user.email_changed.requested'
  AND entity_id='00000000-0000-4000-8000-000000098002'), 1::bigint,
  'Intent and operation were committed together');
SELECT is(public.begin_admin_identity_change_for_server(
  '00000000-0000-4000-8000-000000098001',
  '00000000-0000-4000-8000-000000098002', 'new-identity@example.invalid'),
  (SELECT id FROM identity_operation), 'Retry resumes the same pending operation');
SELECT throws_like($$SELECT public.begin_admin_identity_change_for_server(
  '00000000-0000-4000-8000-000000098001',
  '00000000-0000-4000-8000-000000098002', 'different@example.invalid')$$,
  'identity_change_reconciliation_required', 'Conflicting change waits for reconciliation');
SELECT throws_like(format('SELECT public.complete_admin_identity_change_for_server(
  %L,%L)', '00000000-0000-4000-8000-000000098001',
  (SELECT id FROM identity_operation)), 'identity_change_not_reconciled',
  'Completion refuses a missing provider or profile change');
UPDATE auth.users SET email='new-identity@example.invalid'
WHERE id='00000000-0000-4000-8000-000000098002';
UPDATE public.profiles SET email='new-identity@example.invalid'
WHERE user_id='00000000-0000-4000-8000-000000098002';
SELECT is(public.complete_admin_identity_change_for_server(
  '00000000-0000-4000-8000-000000098001', (SELECT id FROM identity_operation)),
  true, 'Reconciled provider and profile may complete');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE action='user.email_changed'
  AND entity_id='00000000-0000-4000-8000-000000098002'), 1::bigint,
  'Completion writes exactly one correlated audit record');
SELECT is(public.complete_admin_identity_change_for_server(
  '00000000-0000-4000-8000-000000098001', (SELECT id FROM identity_operation)),
  true, 'Duplicate completion is idempotent');
SELECT isnt(public.begin_admin_identity_change_for_server(
  '00000000-0000-4000-8000-000000098001',
  '00000000-0000-4000-8000-000000098002', 'new-identity@example.invalid'),
  (SELECT id FROM identity_operation), 'A later deliberate change gets a new operation');
ROLLBACK;
