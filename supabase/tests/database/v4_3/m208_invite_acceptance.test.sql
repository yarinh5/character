BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(10);

INSERT INTO auth.users(id, aud, role, email, email_confirmed_at, raw_user_meta_data, raw_app_meta_data, created_at, updated_at)
VALUES
  ('32080000-0000-4000-8000-000000000001','authenticated','authenticated','m208-owner@example.invalid',now(),'{}','{}',now(),now()),
  ('32080000-0000-4000-8000-000000000002','authenticated','authenticated','m208-admin@example.invalid',now(),'{}','{}',now(),now());
INSERT INTO public.user_roles(user_id, role) VALUES ('32080000-0000-4000-8000-000000000002','admin');
INSERT INTO public.characters(id,name) VALUES ('32080000-0000-4000-8000-000000000003','Invite character');
INSERT INTO public.invites(email,full_name,token_hash,invited_by,character_ids) VALUES
  ('m208-owner@example.invalid','Invited Owner','fixture-owner','32080000-0000-4000-8000-000000000002',ARRAY['32080000-0000-4000-8000-000000000003'::uuid]),
  ('m208-admin@example.invalid','Admin','fixture-admin','32080000-0000-4000-8000-000000000002','{}'),
  ('m208-owner@example.invalid','Owner','fixture-invalid-assignment','32080000-0000-4000-8000-000000000002',ARRAY['32080000-0000-4000-8000-000000000004'::uuid]);
SELECT is((SELECT is_admin FROM public.lookup_operator_invite_account_for_server('M208-ADMIN@example.invalid')),true,'Lookup recognizes protected accounts case-insensitively');
SELECT ok(NOT has_function_privilege('authenticated','public.lookup_operator_invite_account_for_server(text)','EXECUTE'),'Account lookup is server-only');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '32080000-0000-4000-8000-000000000002';
SELECT throws_like($$SELECT public.accept_operator_invite('fixture-admin')$$,'invite_account_ineligible','Protected accounts cannot enroll');
SET LOCAL "request.jwt.claim.sub" = '32080000-0000-4000-8000-000000000001';
SELECT throws_like($$SELECT public.accept_operator_invite('fixture-invalid-assignment')$$,'%foreign key%','Invalid assignment aborts enrollment');
RESET ROLE;
SELECT results_eq($$SELECT status FROM public.invites WHERE token_hash='fixture-invalid-assignment'$$,$$VALUES ('pending'::text)$$,'The pending invite survives an assignment failure');
SELECT is((SELECT count(*) FROM public.operators WHERE user_id='32080000-0000-4000-8000-000000000001'),0::bigint,'Partial provisioning rolled back');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT public.accept_operator_invite('fixture-owner')$$,'The signed-in owner completes the invite');
SELECT lives_ok($$SELECT public.accept_operator_invite('fixture-owner')$$,'Owner retry returns the receipt');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.character_operator_assignments WHERE character_id='32080000-0000-4000-8000-000000000003'),1::bigint,'One assignment was committed');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE action='invite.accepted' AND actor_user_id='32080000-0000-4000-8000-000000000001'),1::bigint,'One acceptance audit was committed');
SELECT * FROM finish();
ROLLBACK;
