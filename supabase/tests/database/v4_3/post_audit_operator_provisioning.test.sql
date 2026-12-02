BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path=extensions,public,pg_catalog;
SELECT plan(10);
INSERT INTO auth.users(id,aud,role,email,raw_app_meta_data,raw_user_meta_data) VALUES
  ('00000000-0000-4000-8000-000000096001','authenticated','authenticated','provision-admin@example.invalid','{}','{}');
INSERT INTO public.user_roles(user_id,role)
VALUES ('00000000-0000-4000-8000-000000096001','admin');
INSERT INTO public.characters(id,name)
VALUES ('00000000-0000-4000-8000-000000096010','Provision character');
SELECT set_config('request.jwt.claim.role','service_role',true);
SELECT is(public.begin_operator_provisioning_for_server(
  '00000000-0000-4000-8000-000000096020','00000000-0000-4000-8000-000000096001',
  'provision-worker@example.invalid','Provisioned',true,
  ARRAY['00000000-0000-4000-8000-000000096010']::uuid[]),true,
  'Intent is written before Auth provisioning');
SELECT is(public.find_operator_provisioned_auth_for_server(
  '00000000-0000-4000-8000-000000096020'),NULL::uuid,
  'No preexisting account is adopted');
INSERT INTO auth.users(id,aud,role,email,raw_app_meta_data,raw_user_meta_data) VALUES
  ('00000000-0000-4000-8000-000000096002','authenticated','authenticated',
  'provision-worker@example.invalid',
  '{"registration_origin":"admin_provisioned","provisioning_operation_id":"00000000-0000-4000-8000-000000096020"}','{}');
SELECT is(public.find_operator_provisioned_auth_for_server(
  '00000000-0000-4000-8000-000000096020'),
  '00000000-0000-4000-8000-000000096002'::uuid,
  'A retry finds only the account marked with its operation');
SELECT throws_like($$SELECT public.begin_operator_provisioning_for_server(
  '00000000-0000-4000-8000-000000096020','00000000-0000-4000-8000-000000096001',
  'provision-worker@example.invalid','Different name',true,
  ARRAY['00000000-0000-4000-8000-000000096010']::uuid[])$$,
  'operator_provisioning_payload_conflict','Changed payload cannot hijack the pending action');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role"='authenticated';
SET LOCAL "request.jwt.claim.sub"='00000000-0000-4000-8000-000000096001';
SELECT lives_ok($$SELECT public.finish_operator_provisioning(
  '00000000-0000-4000-8000-000000096020')$$,
  'Operator role, configuration and completion commit together');
SELECT is(public.finish_operator_provisioning(
  '00000000-0000-4000-8000-000000096020'),
  (SELECT id FROM public.operators WHERE user_id='00000000-0000-4000-8000-000000096002'),
  'Lost completion reply replays without another role change');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.audit_logs
  WHERE action='operator.auth_provisioned' AND entity_id='00000000-0000-4000-8000-000000096002'),
  1::bigint,'One completion audit is linked to the Auth user');
SELECT is((SELECT count(*) FROM public.character_operator_assignments a
  JOIN public.operators op ON op.id=a.operator_id
  WHERE op.user_id='00000000-0000-4000-8000-000000096002'),1::bigint,
  'The expected character assignment is present exactly once');
INSERT INTO auth.users(id,aud,role,email,raw_app_meta_data,raw_user_meta_data) VALUES
  ('00000000-0000-4000-8000-000000096003','authenticated','authenticated',
  'preexisting@example.invalid','{}','{}');
SELECT set_config('request.jwt.claim.role','service_role',true);
SELECT public.begin_operator_provisioning_for_server(
  '00000000-0000-4000-8000-000000096021','00000000-0000-4000-8000-000000096001',
  'preexisting@example.invalid','Unsafe adoption',true,ARRAY[]::uuid[]);
SELECT is(public.find_operator_provisioned_auth_for_server(
  '00000000-0000-4000-8000-000000096021'),NULL::uuid,
  'An existing account without the operation marker is not adopted');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role"='authenticated';
SELECT throws_like($$SELECT public.finish_operator_provisioning(
  '00000000-0000-4000-8000-000000096021')$$,
  'provisioned_auth_user_not_found','Unmarked account cannot be promoted');
ROLLBACK;
