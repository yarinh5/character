BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(10);

SELECT ok(NOT has_function_privilege('anon', 'public.cleanup_expired_conversation_locks()', 'EXECUTE'),
          'anonymous clients cannot run global lock cleanup');
SELECT ok(NOT has_function_privilege('authenticated', 'public.cleanup_expired_conversation_locks()', 'EXECUTE'),
          'authenticated clients cannot run global lock cleanup');
SELECT ok(has_function_privilege('service_role', 'public.cleanup_expired_conversation_locks()', 'EXECUTE'),
          'the trusted maintenance role can clean expired locks');

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at) VALUES
  ('00000000-0000-4000-8000-000000be0001', 'authenticated', 'authenticated', 'lock-client@example.invalid', now()),
  ('00000000-0000-4000-8000-000000be0002', 'authenticated', 'authenticated', 'lock-operator@example.invalid', now());
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-4000-8000-000000be0002', 'operator');
INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at)
VALUES ('00000000-0000-4000-8000-000000be0003', '00000000-0000-4000-8000-000000be0002',
        'Lock fixture operator', TRUE, 'available', 'online', now());
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status) VALUES
  ('00000000-0000-4000-8000-000000be0004', 'Assigned lock fixture', TRUE, TRUE, 'available'),
  ('00000000-0000-4000-8000-000000be0005', 'Unassigned lock fixture', TRUE, TRUE, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES ('00000000-0000-4000-8000-000000be0004', '00000000-0000-4000-8000-000000be0003');
INSERT INTO public.conversations (id, client_id, character_id, status) VALUES
  ('00000000-0000-4000-8000-000000be0006', '00000000-0000-4000-8000-000000be0001',
   '00000000-0000-4000-8000-000000be0004', 'open'),
  ('00000000-0000-4000-8000-000000be0007', '00000000-0000-4000-8000-000000be0001',
   '00000000-0000-4000-8000-000000be0005', 'open');
INSERT INTO public.conversation_locks (conversation_id, locked_by_operator_id, locked_by_user_id, locked_at, expires_at)
VALUES
  ('00000000-0000-4000-8000-000000be0006', '00000000-0000-4000-8000-000000be0003',
   '00000000-0000-4000-8000-000000be0002', now() - interval '2 hours', now() + interval '1 hour'),
  ('00000000-0000-4000-8000-000000be0007', '00000000-0000-4000-8000-000000be0003',
   '00000000-0000-4000-8000-000000be0002', now() - interval '2 hours', now() - interval '1 hour');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-000000be0002"}';
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT is(public.expire_conversation_lock('00000000-0000-4000-8000-000000be0006'), FALSE,
          'an assigned operator preserves a current lock');
SELECT throws_ok($$ SELECT public.expire_conversation_lock('00000000-0000-4000-8000-000000be0007') $$,
                 '42501', 'conversation_access_denied', 'assignment is required to expire a lock');
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-000000be0001"}';
SET LOCAL request.headers = '{}';
SELECT throws_ok($$ SELECT public.expire_conversation_lock('00000000-0000-4000-8000-000000be0006') $$,
                 '42501', 'conversation_access_denied', 'a client cannot maintain a conversation lock');
RESET ROLE;

UPDATE public.conversation_locks SET expires_at = now() - interval '1 hour'
WHERE conversation_id = '00000000-0000-4000-8000-000000be0006';
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-000000be0002"}';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT is(public.expire_conversation_lock('00000000-0000-4000-8000-000000be0006'), TRUE,
          'an assigned operator expires the selected conversation lock');
SELECT is(public.expire_conversation_lock('00000000-0000-4000-8000-000000be0006'), FALSE,
          'repeating cleanup leaves the original release intact');
RESET ROLE;
SELECT is((SELECT release_reason FROM public.conversation_locks
           WHERE conversation_id = '00000000-0000-4000-8000-000000be0006'), 'timeout', 'the selected lock timed out');
SELECT ok((SELECT released_at IS NULL FROM public.conversation_locks
           WHERE conversation_id = '00000000-0000-4000-8000-000000be0007'), 'another expired lock is untouched');
SELECT * FROM finish();
ROLLBACK;
