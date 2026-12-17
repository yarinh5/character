BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

INSERT INTO auth.users(id,aud,role,email,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
SELECT ('14140000-0000-4000-8000-00000000000'||n)::uuid,
  'authenticated','authenticated','defaults-'||n||'@example.invalid',now(),'{}','{}'
FROM generate_series(1,9) n;
INSERT INTO public.user_roles(user_id,role)
SELECT ('14140000-0000-4000-8000-00000000000'||n)::uuid,
  CASE WHEN n=1 THEN 'admin' ELSE 'operator' END::public.app_role
FROM generate_series(1,4) n;
INSERT INTO public.operators(id,user_id,full_name,is_active,deleted_at)
SELECT ('14140000-0000-4000-8000-00000000010'||n)::uuid,
  ('14140000-0000-4000-8000-00000000000'||n)::uuid, 'Actor '||n, n<>3,
  CASE WHEN n=4 THEN now() END FROM generate_series(1,4) n;
INSERT INTO public.characters(id,name,is_active) VALUES
  ('14140000-0000-4000-8000-000000000201','First active',true),
  ('14140000-0000-4000-8000-000000000202','Second active',true),
  ('14140000-0000-4000-8000-000000000203','Not active',false);

SELECT ok(NOT has_function_privilege('authenticated',
  'private.apply_character_assignment_defaults(uuid,uuid)','EXECUTE')
  AND NOT has_function_privilege('anon',
  'public.admin_change_operator_character_assignments(uuid,uuid[],uuid[])','EXECUTE'),
  'Backfill is private and anonymous callers cannot edit assignments');
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id::text LIKE '14140000-%'),0::bigint,'Raw setup does not enroll anyone');
UPDATE public.characters SET created_at=now()-interval '2 days'
  WHERE id='14140000-0000-4000-8000-000000000202';
INSERT INTO public.audit_logs(actor_user_id,action,entity_type,entity_id,metadata,created_at)
VALUES ('14140000-0000-4000-8000-000000000001','operator.updated','operator',
  '14140000-0000-4000-8000-000000000102','{"assignments_replaced":true}',now()-interval '1 day');
SELECT private.apply_character_assignment_defaults(NULL,NULL);
SELECT ok(NOT EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id='14140000-0000-4000-8000-000000000102'
    AND character_id='14140000-0000-4000-8000-000000000202'),
  'A prior manual replacement excludes the missing character that already existed');
SELECT is(private.apply_character_assignment_defaults('14140000-0000-4000-8000-000000000102',NULL),
  0,'The historical exclusion survives a worker refresh');
SELECT is(private.apply_character_assignment_defaults(NULL,'14140000-0000-4000-8000-000000000201'),
  0,'Repeated defaults do not duplicate grants');
SELECT is((SELECT array_agg(operator_id) FROM public.character_operator_assignments
  WHERE character_id='14140000-0000-4000-8000-000000000201' AND operator_id::text LIKE '14140000-%'),
  ARRAY['14140000-0000-4000-8000-000000000102']::uuid[],
  'No admin-only, disabled or deleted actor gets the existing character');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14140000-0000-4000-8000-000000000002"}';
SELECT throws_like($$SELECT public.admin_change_operator_character_assignments(
  '14140000-0000-4000-8000-000000000102','{14140000-0000-4000-8000-000000000202}','{}')$$,
  'admin_required','A worker cannot self-assign');
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14140000-0000-4000-8000-000000000001"}';
SELECT throws_like($$SELECT public.admin_change_operator_character_assignments(
  '14140000-0000-4000-8000-000000000101','{14140000-0000-4000-8000-000000000202}','{}')$$,
  'operator_role_required','A takeover actor is not a worker');
SELECT throws_like($$SELECT public.admin_change_operator_character_assignments(
  '14140000-0000-4000-8000-000000000103','{14140000-0000-4000-8000-000000000202}','{}')$$,
  'active_operator_required','Manual additions cannot bypass worker eligibility');
SELECT set_config('r14.worker',public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000005','create','New worker',true,'offline','{}')::text,true);
SELECT set_config('r14.subset',public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000006','promote','Selected worker',true,'available',
  '{14140000-0000-4000-8000-000000000201}')::text,true);
SELECT set_config('r14.disabled',public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000007','promote','Disabled worker',false,'offline','{}')::text,true);
SELECT set_config('r14.inactive_char',id::text,true) FROM public.admin_create_character(
  '{"name":"Inactive until enabled","is_active":false}',true);
SELECT set_config('r14.optout',id::text,true) FROM public.admin_create_character(
  '{"name":"Opted out"}',false);
RESET ROLE;
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('r14.worker')::uuid AND character_id::text LIKE '14140000-%'),
  2::bigint,'A new offline but active worker receives both active characters');
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('r14.disabled')::uuid
     OR character_id=current_setting('r14.inactive_char')::uuid),0::bigint,
  'Inactive worker creation and inactive character creation grant nothing');
SELECT is(private.apply_character_assignment_defaults(current_setting('r14.subset')::uuid,NULL),
  0,'A manual subset survives another default pass');
SELECT ok(NOT EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('r14.subset')::uuid AND character_id='14140000-0000-4000-8000-000000000202'),
  'An omitted active character stays excluded');

SET LOCAL ROLE authenticated;
SELECT throws_like($$SELECT public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000007','update','Disabled worker',false,'offline',
  '{14140000-0000-4000-8000-000000000201}')$$,
  'active_operator_required','A legacy replacement cannot grant access to an inactive worker');
SELECT public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000007','update','Disabled worker',false,'offline','{}');
SELECT public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000007','update','Enabled worker',true,'offline',NULL);
RESET ROLE;
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('r14.disabled')::uuid),0::bigint,
  'Explicitly clearing an empty inactive roster survives activation');
SET LOCAL ROLE authenticated;
SELECT is(public.admin_change_operator_character_assignments(current_setting('r14.worker')::uuid,
  '{}','{14140000-0000-4000-8000-000000000201}'),1,'The admin removes only one character');
SELECT public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000005','update','New worker',false,'offline',NULL);
SELECT public.admin_save_operator_configuration(
  '14140000-0000-4000-8000-000000000005','update','New worker',true,'available',NULL);
UPDATE public.characters SET is_active=false WHERE id='14140000-0000-4000-8000-000000000201';
UPDATE public.characters SET is_active=true WHERE id IN (
  '14140000-0000-4000-8000-000000000201',current_setting('r14.inactive_char')::uuid);
RESET ROLE;
SELECT is((SELECT array_agg(character_id) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('r14.worker')::uuid AND character_id::text LIKE '14140000-%'),
  ARRAY['14140000-0000-4000-8000-000000000202']::uuid[],
  'Reactivating either side retains removal and unrelated membership');
SELECT ok(EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('r14.worker')::uuid AND character_id=current_setting('r14.inactive_char')::uuid)
  AND NOT EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('r14.worker')::uuid AND character_id=current_setting('r14.optout')::uuid),
  'Activation fills a new default but respects an earlier character opt-out');
SET LOCAL ROLE authenticated;
SELECT is(public.admin_change_operator_character_assignments(current_setting('r14.worker')::uuid,
  '{14140000-0000-4000-8000-000000000201}','{}'),1,'The admin can deliberately restore a pair');
SELECT public.admin_set_user_role('14140000-0000-4000-8000-000000000008','operator');
RESET ROLE;
SELECT ok(NOT EXISTS (SELECT FROM private.character_assignment_exclusions
  WHERE operator_id=current_setting('r14.worker')::uuid AND character_id='14140000-0000-4000-8000-000000000201'),
  'An explicit re-add clears the exclusion');
INSERT INTO public.invites(email,full_name,token_hash,invited_by,character_ids)
VALUES ('defaults-9@example.invalid','Invited worker','r14-accept','14140000-0000-4000-8000-000000000001','{}');
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14140000-0000-4000-8000-000000000009"}';
SELECT public.accept_operator_invite('r14-accept');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.character_operator_assignments a
  JOIN public.operators op ON op.id=a.operator_id
  WHERE op.user_id IN ('14140000-0000-4000-8000-000000000008','14140000-0000-4000-8000-000000000009')
    AND a.character_id::text LIKE '14140000-%'),4::bigint,
  'Direct role promotion and invite acceptance each default to both active characters');
SELECT finish();
ROLLBACK;
