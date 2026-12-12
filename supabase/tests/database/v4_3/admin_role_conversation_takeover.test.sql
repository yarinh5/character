BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(21);

INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT id, 'authenticated', 'authenticated', email, 'x', now(), '{}', '{}', now(), now()
FROM (VALUES
  ('00000000-0000-4000-8000-0000000d7301'::uuid, 'takeover-role-client@example.invalid'),
  ('00000000-0000-4000-8000-0000000d7302'::uuid, 'takeover-role-worker@example.invalid'),
  ('00000000-0000-4000-8000-0000000d7303'::uuid, 'takeover-role-admin@example.invalid'),
  ('00000000-0000-4000-8000-0000000d7304'::uuid, 'takeover-role-closed@example.invalid'),
  ('00000000-0000-4000-8000-0000000d7305'::uuid, 'takeover-role-no-message@example.invalid')
) AS fixture(id, email);

INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-4000-8000-0000000d7302', 'operator'),
  ('00000000-0000-4000-8000-0000000d7303', 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active, presence_status, last_seen_at)
VALUES ('00000000-0000-4000-8000-0000000d7312', '00000000-0000-4000-8000-0000000d7302',
  'Takeover fixture worker', true, 'online', clock_timestamp());
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES ('00000000-0000-4000-8000-0000000d7321', 'Takeover fixture character', true, true, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES ('00000000-0000-4000-8000-0000000d7321', '00000000-0000-4000-8000-0000000d7312');
INSERT INTO public.conversations (id, client_id, character_id, status, inactivity_expires_at)
VALUES
  ('00000000-0000-4000-8000-0000000d7331', '00000000-0000-4000-8000-0000000d7301', '00000000-0000-4000-8000-0000000d7321', 'open', clock_timestamp() + interval '3 minutes'),
  ('00000000-0000-4000-8000-0000000d7332', '00000000-0000-4000-8000-0000000d7304', '00000000-0000-4000-8000-0000000d7321', 'closed', NULL),
  ('00000000-0000-4000-8000-0000000d7333', '00000000-0000-4000-8000-0000000d7305', '00000000-0000-4000-8000-0000000d7321', 'open', NULL);

SELECT ok(NOT has_function_privilege('anon', 'public.admin_take_conversation(uuid)', 'execute'),
  'Anonymous sessions cannot execute the takeover RPC');
SELECT is((SELECT count(*) FROM public.operators WHERE user_id = '00000000-0000-4000-8000-0000000d7303'), 0::bigint,
  'Admin starts without an Operator record');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d7302"}';
SELECT throws_like(
  $$ SELECT public.admin_take_conversation('00000000-0000-4000-8000-0000000d7331') $$,
  'admin_required', 'An ordinary worker cannot invoke Admin takeover');

SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d7303"}';
SELECT throws_like(
  $$ SELECT public.admin_take_conversation('00000000-0000-4000-8000-0000000d7332') $$,
  'conversation_closed', 'A closed conversation cannot be silently reopened by takeover');
SELECT throws_like(
  $$ SELECT public.admin_reassign_conversation('00000000-0000-4000-8000-0000000d7331',
    '00000000-0000-4000-8000-0000000d7312', '') $$,
  'admin_transfer_reason_required', 'Transfer to someone else still needs a reason');
SELECT lives_ok(
  $$ SELECT set_config('admintake.previous', public.admin_reassign_conversation(
    '00000000-0000-4000-8000-0000000d7331', '00000000-0000-4000-8000-0000000d7312',
    'Initial fixture assignment')->>'cycle_id', true) $$,
  'The real transfer RPC establishes the previous worker as the owner');
RESET ROLE;

UPDATE public.conversations SET inactivity_expires_at = clock_timestamp() - interval '1 second'
WHERE id = '00000000-0000-4000-8000-0000000d7331';

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d7303"}';
SELECT lives_ok(
  $$ SELECT set_config('admintake.result',
    public.admin_take_conversation('00000000-0000-4000-8000-0000000d7331')::text, true) $$,
  'Admin alone can take over an open conversation with an expired previous cycle');
SELECT is(
  (SELECT cycle_id::text FROM public.get_operator_conversation_responsibility('00000000-0000-4000-8000-0000000d7331')
   WHERE state = 'mine'),
  current_setting('admintake.result')::jsonb->>'cycle_id',
  'Refreshing ownership issues the same token without a character assignment');
SELECT is(
  public.admin_take_conversation('00000000-0000-4000-8000-0000000d7331')->>'cycle_id',
  current_setting('admintake.result')::jsonb->>'cycle_id', 'Repeating the action preserves the live cycle');
SELECT lives_ok(
  $$ SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d7331',
    'Admin owns this fixture reply', (current_setting('admintake.result')::jsonb->>'cycle_id')::uuid,
    '00000000-0000-4000-8000-0000000d7341') $$,
  'The ordinary cycle-bound text endpoint accepts the new Admin owner');

SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d7302"}';
SELECT throws_like(
  $$ SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d7331',
    'Former worker must not send', current_setting('admintake.previous')::uuid,
    '00000000-0000-4000-8000-0000000d7342') $$,
  'handling_cycle_token_invalid', 'The previous worker loses sending authority');
RESET ROLE;

SELECT ok(EXISTS (
  SELECT 1 FROM public.conversation_handling_cycles
  WHERE id = current_setting('admintake.previous')::uuid AND ended_at IS NOT NULL
), 'Exactly the previous cycle was ended');
SELECT is((SELECT count(*) FROM public.conversation_handling_cycles
  WHERE conversation_id = '00000000-0000-4000-8000-0000000d7331' AND ended_at IS NULL), 1::bigint,
  'One active cycle remains after the takeover');
SELECT ok(NOT EXISTS (
  SELECT 1 FROM public.user_roles
  WHERE user_id = '00000000-0000-4000-8000-0000000d7303' AND role = 'operator'
) AND NOT EXISTS (
  SELECT 1 FROM public.character_operator_assignments
  WHERE operator_id = (current_setting('admintake.result')::jsonb->>'operator_id')::uuid
), 'Taking over neither grants the Operator role nor adds a character assignment');
SELECT is((SELECT count(*) FROM public.audit_logs
  WHERE actor_user_id = '00000000-0000-4000-8000-0000000d7303'
    AND action = 'conversation.reassigned'
    AND entity_id = '00000000-0000-4000-8000-0000000d7331'
    AND metadata->>'reason' = 'Admin self-takeover'
    AND metadata->>'cycle_id' = current_setting('admintake.result')::jsonb->>'cycle_id'
    AND metadata->>'previous_operator_id' = '00000000-0000-4000-8000-0000000d7312'),
  1::bigint, 'The server records a single audit entry for the same administrator, old owner and cycle');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d7303"}';
SELECT lives_ok($$
  SELECT set_config('admintake.empty', public.admin_take_conversation('00000000-0000-4000-8000-0000000d7333')::text, true)
$$, 'An open conversation without prior business messages can be taken');
RESET ROLE;
SELECT ok(
  (SELECT last_business_message_at IS NULL AND inactivity_expires_at IS NULL AND late_claim_expires_at > clock_timestamp()
   FROM public.conversations WHERE id = '00000000-0000-4000-8000-0000000d7333'),
  'Takeover adds only a handling window, not a synthetic business event');
SELECT is(
  private.finish_handling_cycle('00000000-0000-4000-8000-0000000d7333',
    (current_setting('admintake.empty')::jsonb->>'operator_id')::uuid, 'timeout', clock_timestamp(),
    (current_setting('admintake.empty')::jsonb->>'cycle_id')::uuid)->>'released',
  'false', 'The live takeover is not timed out because the admin lacks a worker heartbeat');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$
  SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d7333', 'First Admin message',
    (current_setting('admintake.empty')::jsonb->>'cycle_id')::uuid, '00000000-0000-4000-8000-0000000d7343')
$$, 'Admin can send the first business message using the takeover deadline');
RESET ROLE;

CREATE TEMP TABLE admin_takeover_extra_cases ON COMMIT DROP AS
SELECT gen_random_uuid() AS conversation_id, gen_random_uuid() AS client_id
FROM generate_series(1, 4);
GRANT SELECT ON admin_takeover_extra_cases TO authenticated;
INSERT INTO auth.users (
  id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at
)
SELECT client_id, 'authenticated', 'authenticated', client_id || '@example.invalid', 'x', now(),
  '{}', '{}', now(), now()
FROM admin_takeover_extra_cases;
INSERT INTO public.conversations (id, client_id, character_id, status)
SELECT conversation_id, client_id, '00000000-0000-4000-8000-0000000d7321', 'open'
FROM admin_takeover_extra_cases;

SET LOCAL ROLE authenticated;
SELECT lives_ok($$
  SELECT public.admin_take_conversation(conversation_id)
  FROM pg_temp.admin_takeover_extra_cases
$$, 'Admin can take a sixth active conversation with no Worker assignment');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.conversation_handling_cycles
  WHERE operator_id = (current_setting('admintake.result')::jsonb->>'operator_id')::uuid
    AND ended_at IS NULL), 6::bigint, 'All six original and additional Admin cycles remain active');

SELECT * FROM finish();
ROLLBACK;
