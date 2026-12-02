BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(4);
INSERT INTO auth.users(id,aud,role,email,raw_app_meta_data,raw_user_meta_data) VALUES
  ('00000000-0000-4000-8000-000000097001','authenticated','authenticated','promotion-admin@example.invalid','{}','{}'),
  ('00000000-0000-4000-8000-000000097002','authenticated','authenticated','promotion-blocked@example.invalid','{}','{}'),
  ('00000000-0000-4000-8000-000000097003','authenticated','authenticated','promotion-deleting@example.invalid','{}','{}');
INSERT INTO public.user_roles(user_id,role)
VALUES ('00000000-0000-4000-8000-000000097001','admin');
UPDATE public.profiles SET status='blocked' WHERE user_id='00000000-0000-4000-8000-000000097002';
INSERT INTO public.account_deletion_requests(user_id,idempotency_key,status,confirmed_at)
VALUES ('00000000-0000-4000-8000-000000097003',
  '00000000-0000-4000-8000-000000097010','cancellation_window',clock_timestamp());
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000097001';
SELECT throws_like($$SELECT public.admin_save_operator_configuration(
  '00000000-0000-4000-8000-000000097002','promote','Blocked',true,'available',ARRAY[]::uuid[])$$,
  'active_target_profile_required','Blocked client cannot be promoted');
SELECT throws_like($$SELECT public.admin_save_operator_configuration(
  '00000000-0000-4000-8000-000000097003','promote','Deleting',true,'available',ARRAY[]::uuid[])$$,
  'confirmed_deletion_cannot_be_promoted','Confirmed deletion cannot be promoted');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.user_roles WHERE user_id IN
  ('00000000-0000-4000-8000-000000097002','00000000-0000-4000-8000-000000097003')
  AND role='client'),2::bigint,'Rejected promotions preserve both client roles');
SELECT is((SELECT count(*) FROM public.operators WHERE user_id IN
  ('00000000-0000-4000-8000-000000097002','00000000-0000-4000-8000-000000097003')),
  0::bigint,'Rejected promotions create no worker records');
ROLLBACK;
