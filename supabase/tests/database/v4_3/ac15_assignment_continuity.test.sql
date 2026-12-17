BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

INSERT INTO auth.users(id,aud,role,email,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
SELECT ('14150000-0000-4000-8000-00000000000'||n)::uuid,
  'authenticated','authenticated','ac15-assign-'||n||'@example.invalid',now(),'{}','{}'
FROM generate_series(1,7) n;
INSERT INTO public.user_roles(user_id,role) VALUES
  ('14150000-0000-4000-8000-000000000001','admin');
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14150000-0000-4000-8000-000000000001"}';
SELECT set_config('ac15.enabled',public.admin_save_operator_configuration(
  '14150000-0000-4000-8000-000000000002','promote','Enabled',true,'available',NULL)::text,true);
SELECT set_config('ac15.disabled',public.admin_save_operator_configuration(
  '14150000-0000-4000-8000-000000000003','promote','Disabled',false,'offline',NULL)::text,true);
SELECT set_config('ac15.optout',id::text,true) FROM public.admin_create_character('{"name":"Active workers opted out"}',false);
SELECT set_config('ac15.a',id::text,true) FROM public.admin_create_character('{"name":"A"}',true);
SELECT set_config('ac15.b',id::text,true) FROM public.admin_create_character('{"name":"B"}',true);
SELECT public.admin_change_operator_character_assignments(current_setting('ac15.enabled')::uuid,
  '{}',ARRAY[current_setting('ac15.a')::uuid]);
RESET ROLE;

SELECT private.apply_character_assignment_defaults(NULL,NULL);
SELECT is(private.apply_character_assignment_defaults(NULL,NULL),0,'Second full rerun creates no grants');
SELECT ok(NOT EXISTS (SELECT FROM private.character_assignment_exclusions
  WHERE operator_id=current_setting('ac15.disabled')::uuid AND character_id=current_setting('ac15.optout')::uuid),
  'Rerun cannot turn a decision about active workers into an exclusion for an inactive one');
SET LOCAL ROLE authenticated;
SELECT public.admin_save_operator_configuration(
  '14150000-0000-4000-8000-000000000003','update','Enabled later',true,'offline',NULL);
SELECT public.admin_save_operator_configuration(
  '14150000-0000-4000-8000-000000000002','update','Paused',false,'offline',NULL);
SELECT public.admin_save_operator_configuration(
  '14150000-0000-4000-8000-000000000002','update','Enabled',true,'offline',NULL);
UPDATE public.characters SET is_active=false WHERE id=current_setting('ac15.a')::uuid;
UPDATE public.characters SET is_active=true WHERE id=current_setting('ac15.a')::uuid;
RESET ROLE;
SELECT private.apply_character_assignment_defaults(NULL,NULL);
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.disabled')::uuid AND character_id IN
    (current_setting('ac15.a')::uuid,current_setting('ac15.b')::uuid,current_setting('ac15.optout')::uuid)),
  3::bigint,'First activation actually fills every eligible pair after a rerun');
SELECT ok(NOT EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.enabled')::uuid AND character_id IN
    (current_setting('ac15.a')::uuid,current_setting('ac15.optout')::uuid)),
  'Manual removal and creation opt-out survive full reruns and both reactivations');

-- Existing worker has B but had explicitly lost A. Another invite uses the old positive-list contract.
INSERT INTO public.invites(email,full_name,token_hash,invited_by,character_ids)
VALUES ('ac15-assign-4@example.invalid','Delayed','ac15-delayed',auth.uid(),ARRAY[current_setting('ac15.a')::uuid]);
SET LOCAL ROLE authenticated;
UPDATE public.characters SET is_active=false WHERE id=current_setting('ac15.b')::uuid;
SELECT set_config('ac15.c',id::text,true) FROM public.admin_create_character('{"name":"C"}',true);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14150000-0000-4000-8000-000000000004"}';
SELECT public.accept_operator_invite('ac15-delayed');
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14150000-0000-4000-8000-000000000001"}';
UPDATE public.characters SET is_active=true WHERE id=current_setting('ac15.b')::uuid;
RESET ROLE;
SELECT private.apply_character_assignment_defaults(NULL,NULL);
SELECT set_config('ac15.delayed',id::text,true) FROM public.operators
  WHERE user_id='14150000-0000-4000-8000-000000000004';
SELECT ok(NOT EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.delayed')::uuid AND character_id=current_setting('ac15.b')::uuid),
  'An invite exclusion cannot disappear when B is inactive at acceptance and reactivated later');
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.delayed')::uuid AND character_id IN
    (current_setting('ac15.a')::uuid,current_setting('ac15.c')::uuid)),2::bigint,
  'Selected A and C created after the invitation are assigned');

INSERT INTO public.invites(email,full_name,token_hash,invited_by,character_ids,excluded_character_ids)
VALUES ('ac15-assign-2@example.invalid','Existing','ac15-existing',auth.uid(),
  ARRAY[current_setting('ac15.a')::uuid],ARRAY[current_setting('ac15.b')::uuid]);
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14150000-0000-4000-8000-000000000002"}';
SELECT public.accept_operator_invite('ac15-existing');
SELECT public.accept_operator_invite('ac15-existing');
RESET ROLE;
SELECT private.apply_character_assignment_defaults(NULL,NULL);
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.enabled')::uuid AND character_id IN
    (current_setting('ac15.a')::uuid,current_setting('ac15.b')::uuid)),0::bigint,
  'An existing worker retains a prior removal; the explicit invite exclusion removes an existing grant');
SELECT ok(EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.enabled')::uuid AND character_id=current_setting('ac15.c')::uuid),
  'Unrelated existing assignments are untouched');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE action='invite.accepted'
  AND actor_user_id='14150000-0000-4000-8000-000000000002'),1::bigint,'Retry is a receipt');
SELECT ok(NOT has_function_privilege('anon','public.admin_complete_operator_activation(uuid)','EXECUTE'),
  'Anonymous callers cannot finish an activation');
SET LOCAL ROLE authenticated;
SELECT throws_like($$SELECT public.admin_complete_operator_activation('14150000-0000-4000-8000-000000000002')$$,
  'admin_required','An operator cannot fill their own roster');
RESET ROLE;

UPDATE auth.users SET banned_until=now()+interval '1 day' WHERE id='14150000-0000-4000-8000-000000000005';
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"14150000-0000-4000-8000-000000000001"}';
SELECT public.admin_set_user_status('14150000-0000-4000-8000-000000000005','blocked');
SELECT public.admin_update_user_db('14150000-0000-4000-8000-000000000005',NULL,NULL,'active','operator');
SELECT throws_like($$SELECT public.admin_complete_operator_activation('14150000-0000-4000-8000-000000000005')$$,
  'active_operator_required','Auth ban still excludes the newly promoted worker');
SELECT throws_like($$SELECT public.admin_complete_operator_activation(NULL)$$,
  'active_operator_required','A missing target is never a full backfill');
RESET ROLE;
SELECT set_config('ac15.promoted',id::text,true) FROM public.operators
  WHERE user_id='14150000-0000-4000-8000-000000000005';
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.promoted')::uuid),0::bigint,'No premature grants');
UPDATE auth.users SET banned_until=NULL WHERE id='14150000-0000-4000-8000-000000000005';
SET LOCAL ROLE authenticated;
SELECT public.admin_change_operator_character_assignments(current_setting('ac15.promoted')::uuid,
  '{}',ARRAY[current_setting('ac15.b')::uuid]);
RESET ROLE;
CREATE FUNCTION pg_temp.reject_ac15_grant() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'synthetic_assignment_failure'; END;
$$;
CREATE TRIGGER reject_ac15_grant BEFORE INSERT ON public.character_operator_assignments
FOR EACH ROW EXECUTE FUNCTION pg_temp.reject_ac15_grant();
SET LOCAL ROLE authenticated;
SELECT throws_like($$SELECT public.admin_complete_operator_activation('14150000-0000-4000-8000-000000000005')$$,
  'synthetic_assignment_failure','Completion propagates assignment failure');
RESET ROLE;
DROP TRIGGER reject_ac15_grant ON public.character_operator_assignments;
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.promoted')::uuid),0::bigint,'The failed write left no partial grants');
SET LOCAL ROLE authenticated;
SELECT is(public.admin_complete_operator_activation('14150000-0000-4000-8000-000000000005'),true,
  'Retry after unban completes this worker');
SELECT is(public.admin_complete_operator_activation('14150000-0000-4000-8000-000000000005'),true,
  'Completion is idempotent');
RESET ROLE;
SELECT ok(EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.promoted')::uuid AND character_id=current_setting('ac15.a')::uuid)
  AND NOT EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.promoted')::uuid AND character_id=current_setting('ac15.b')::uuid),
  'Completion fills missing defaults but respects the intervening administrator exclusion');

INSERT INTO public.characters(id,name)
SELECT ('14150000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,'Roster '||n FROM generate_series(101,152) n;
SELECT set_config('ac15.large',array_agg(id ORDER BY id)::text,true)
FROM public.characters WHERE name LIKE 'Roster %' AND id::text LIKE '14150000-%' AND name<>'Roster 152';
SET LOCAL ROLE authenticated;
SELECT set_config('ac15.large_worker',public.admin_save_operator_configuration(
  '14150000-0000-4000-8000-000000000006','promote','Large',true,'available',
  current_setting('ac15.large')::uuid[])::text,true);
RESET ROLE;
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.large_worker')::uuid),51::bigint,
  '51 selected characters with one omitted do not become 0 or all');
SELECT ok(NOT EXISTS (SELECT FROM public.character_operator_assignments
  WHERE operator_id=current_setting('ac15.large_worker')::uuid AND character_id='14150000-0000-4000-8000-000000000152'),
  'The omitted character stays excluded');
SELECT * FROM finish();
ROLLBACK;
