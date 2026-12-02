BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

INSERT INTO auth.users(id, aud, role, email, raw_app_meta_data, raw_user_meta_data) VALUES
  ('00000000-0000-4000-8000-00000000a241','authenticated','authenticated','config-admin@example.invalid','{}','{}'),
  ('00000000-0000-4000-8000-00000000a242','authenticated','authenticated','config-target@example.invalid','{}','{}');
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-4000-8000-00000000a241','admin');
INSERT INTO public.characters(id,name) VALUES
  ('00000000-0000-4000-8000-00000000a251','Existing assignment'),
  ('00000000-0000-4000-8000-00000000a252','Replacement assignment');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-00000000a242';
SELECT throws_like($$SELECT public.admin_save_operator_configuration('00000000-0000-4000-8000-00000000a242',
  'promote','Worker',true,'available',ARRAY[]::uuid[])$$, 'admin_required', 'A client cannot assign themself');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-00000000a241';
SELECT lives_ok($$SELECT public.admin_save_operator_configuration('00000000-0000-4000-8000-00000000a242',
  'promote','Worker',true,'available',ARRAY['00000000-0000-4000-8000-00000000a251']::uuid[])$$,
  'Admin commits promotion, profile, operator, assignment and audit');

SELECT throws_like($$SELECT public.admin_save_operator_configuration('00000000-0000-4000-8000-00000000a242',
  'update','Wrong name',false,'offline',ARRAY['00000000-0000-4000-8000-00000000afff']::uuid[])$$,
  '%foreign key constraint%', 'A missing replacement character rolls back the whole edit');
RESET ROLE;
SELECT is((SELECT full_name FROM public.operators WHERE user_id='00000000-0000-4000-8000-00000000a242'),
  'Worker', 'The prior profile survived the failed replacement');
SELECT ok((SELECT is_active FROM public.operators WHERE user_id='00000000-0000-4000-8000-00000000a242'),
  'The worker remained active after rollback');
SELECT is((SELECT character_id FROM public.character_operator_assignments a JOIN public.operators op ON op.id=a.operator_id
    WHERE op.user_id='00000000-0000-4000-8000-00000000a242'), '00000000-0000-4000-8000-00000000a251'::uuid,
  'Removing the old assignment was rolled back');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE actor_user_id='00000000-0000-4000-8000-00000000a241'
  AND action='operator.updated'),0::bigint,'No update audit was committed for the failed edit');

CREATE FUNCTION pg_temp.reject_operator_audit() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'synthetic_audit_unavailable'; END; $$;
CREATE TRIGGER test_operator_update_audit BEFORE INSERT ON public.audit_logs FOR EACH ROW
  WHEN (NEW.action = 'operator.updated') EXECUTE FUNCTION pg_temp.reject_operator_audit();
SET LOCAL ROLE authenticated;
SELECT throws_like($$SELECT public.admin_save_operator_configuration('00000000-0000-4000-8000-00000000a242',
  'update','Wrong name',true,'busy',ARRAY['00000000-0000-4000-8000-00000000a252']::uuid[])$$,
  'synthetic_audit_unavailable', 'Unavailable mandatory audit rejects the entire configuration');
RESET ROLE;
DROP TRIGGER test_operator_update_audit ON public.audit_logs;
SELECT is((SELECT character_id FROM public.character_operator_assignments a JOIN public.operators op ON op.id=a.operator_id
    WHERE op.user_id='00000000-0000-4000-8000-00000000a242'), '00000000-0000-4000-8000-00000000a251'::uuid,
  'Failed audit restores the original assignment');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT public.admin_save_operator_configuration('00000000-0000-4000-8000-00000000a242',
  'update','Edited',true,'busy',NULL)$$, 'An omitted assignment edit preserves membership');
SELECT lives_ok($$SELECT public.admin_save_operator_configuration('00000000-0000-4000-8000-00000000a242',
  'update','Edited',true,'available',ARRAY[]::uuid[])$$, 'An explicitly empty assignment set clears membership');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.character_operator_assignments a JOIN public.operators op ON op.id=a.operator_id
    WHERE op.user_id='00000000-0000-4000-8000-00000000a242'),0::bigint,'No assignments remain');

SELECT ok(has_function_privilege('authenticated','public.adjust_operator_credits(uuid,integer,text)','EXECUTE')
  AND NOT has_function_privilege('anon','public.adjust_operator_credits(uuid,integer,text)','EXECUTE'),
  'Legacy compatibility preserves restricted access while external consumers are inventoried');
SELECT ok(obj_description('public.adjust_operator_credits(uuid,integer,text)'::regprocedure,'pg_proc') LIKE 'Deprecated%',
  'Database metadata identifies the legacy ledger and the retirement condition');
SELECT finish();
ROLLBACK;
