BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(14);
SELECT ok(NOT has_function_privilege('authenticated', 'private.expire_chat_lock_for_writer(uuid)', 'execute')
          AND NOT has_function_privilege('anon', 'private.expire_chat_lock_for_writer(uuid)', 'execute'),
          'the targeted lock helper is not a client RPC');

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at) VALUES
  ('00000000-0000-4000-8000-000000bf0001', 'authenticated', 'authenticated', 'owner-client@example.invalid', now()),
  ('00000000-0000-4000-8000-000000bf0002', 'authenticated', 'authenticated', 'owner-operator@example.invalid', now());
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-4000-8000-000000bf0002', 'operator');
INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at)
VALUES ('00000000-0000-4000-8000-000000bf0003', '00000000-0000-4000-8000-000000bf0002',
        'Lock fixture operator', TRUE, 'available', 'online', now());
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status) VALUES
  ('00000000-0000-4000-8000-000000bf0004', 'Closed work item', TRUE, TRUE, 'available'),
  ('00000000-0000-4000-8000-000000bf0005', 'Unrelated conversation', TRUE, TRUE, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES ('00000000-0000-4000-8000-000000bf0004', '00000000-0000-4000-8000-000000bf0003');
INSERT INTO public.conversations (id, client_id, character_id, status) VALUES
  ('00000000-0000-4000-8000-000000bf0006', '00000000-0000-4000-8000-000000bf0001',
   '00000000-0000-4000-8000-000000bf0004', 'open'),
  ('00000000-0000-4000-8000-000000bf0007', '00000000-0000-4000-8000-000000bf0001',
   '00000000-0000-4000-8000-000000bf0005', 'open');

INSERT INTO public.conversation_locks (conversation_id, locked_by_operator_id, locked_by_user_id, locked_at, expires_at)
VALUES ('00000000-0000-4000-8000-000000bf0007', '00000000-0000-4000-8000-000000bf0003',
        '00000000-0000-4000-8000-000000bf0002', now() - interval '2 hours', now() - interval '1 hour');

-- Reproduce the old answered row, not an active claim.
INSERT INTO public.conversation_work_items (id, conversation_id, client_id, character_id, status, last_activity_at)
SELECT '00000000-0000-4000-8000-000000bf0008', id, client_id, character_id, 'closed', now() - interval '1 hour'
FROM public.conversations WHERE id = '00000000-0000-4000-8000-000000bf0006';
INSERT INTO public.conversation_handling_cycles
  (conversation_id, work_item_id, operator_id, started_at, ended_at, end_reason)
VALUES ('00000000-0000-4000-8000-000000bf0006', '00000000-0000-4000-8000-000000bf0008',
        '00000000-0000-4000-8000-000000bf0003', now() - interval '2 hours', now() - interval '1 hour', 'answered');
UPDATE public.conversations SET assigned_operator_id = '00000000-0000-4000-8000-000000bf0003'
WHERE id = '00000000-0000-4000-8000-000000bf0006';
INSERT INTO public.messages (conversation_id, sender_type, sender_id, content)
VALUES ('00000000-0000-4000-8000-000000bf0006', 'client', '00000000-0000-4000-8000-000000bf0001', 'A new request');
SELECT ok((SELECT assigned_operator_id IS NULL FROM public.conversations
           WHERE id = '00000000-0000-4000-8000-000000bf0006'), 'a closed cycle is not an active owner');
SELECT is((SELECT count(*) FROM public.conversation_work_items
           WHERE conversation_id = '00000000-0000-4000-8000-000000bf0006' AND status = 'new'), 1::bigint, 'new request can be claimed');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-000000bf0002"}';
SELECT set_config('request.headers', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true) IS NOT NULL;
SELECT ok((public.acquire_conversation_lock('00000000-0000-4000-8000-000000bf0006')->>'acquired')::boolean,
          'the assigned worker can open the chat');
SELECT lives_ok($$SELECT public.send_operator_message('00000000-0000-4000-8000-000000bf0006', 'Reply', NULL::uuid)$$,
                'first reply claims the work without a manual transfer');
SELECT throws_ok($$SELECT public.acquire_conversation_lock('00000000-0000-4000-8000-000000bf0007')$$,
                 'P0001', 'operator_not_assigned_to_character', 'opening an unassigned character is still denied');
RESET ROLE;
SET LOCAL request.jwt.claims = '{}';
SET LOCAL request.headers = '{}';
SELECT ok((SELECT released_at IS NULL FROM public.conversation_locks
           WHERE conversation_id = '00000000-0000-4000-8000-000000bf0007'), 'unrelated expired lock was not touched');

INSERT INTO public.messages (conversation_id, sender_type, sender_id, content)
VALUES ('00000000-0000-4000-8000-000000bf0006', 'client', '00000000-0000-4000-8000-000000bf0001', 'Still here');
SELECT is((SELECT assigned_operator_id FROM public.conversations WHERE id = '00000000-0000-4000-8000-000000bf0006'),
          '00000000-0000-4000-8000-000000bf0003'::uuid, 'incoming messages preserve a live owner');
SELECT is((SELECT count(*) FROM public.conversation_handling_cycles
           WHERE conversation_id = '00000000-0000-4000-8000-000000bf0006' AND ended_at IS NULL),
          1::bigint, 'exactly one active cycle');
SELECT is((SELECT count(*) FROM public.conversation_handling_cycles
           WHERE work_item_id = '00000000-0000-4000-8000-000000bf0008' AND ended_at IS NOT NULL AND end_reason = 'answered'),
          1::bigint, 'the previous answered cycle remains unchanged');
SELECT is((SELECT count(*) FROM public.messages
           WHERE conversation_id = '00000000-0000-4000-8000-000000bf0006' AND sender_type = 'operator'),
          1::bigint, 'one reply only');
SELECT ok(public.cleanup_expired_conversation_locks() >= 1, 'the service sweep still expires idle locks');
SELECT is((SELECT release_reason FROM public.conversation_locks
           WHERE conversation_id = '00000000-0000-4000-8000-000000bf0007'), 'timeout', 'the unrelated expired lock is now released');
SELECT ok((SELECT released_at IS NULL FROM public.conversation_locks
           WHERE conversation_id = '00000000-0000-4000-8000-000000bf0006'), 'the service sweep preserves the live lock');
SELECT * FROM finish();
ROLLBACK;
