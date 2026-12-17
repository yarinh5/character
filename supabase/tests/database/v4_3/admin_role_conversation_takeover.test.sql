BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(34);

SELECT ok(NOT has_function_privilege('authenticated', 'private.assert_admin_media_owner(uuid)', 'execute')
  AND NOT has_function_privilege('authenticated', 'private.conversation_media_catalog(uuid,boolean)', 'execute')
  AND NOT has_function_privilege('authenticated', 'private.reserve_character_media_for_delivery(uuid,uuid,text,boolean)', 'execute'),
  'Authenticated callers cannot select an internal media guard directly');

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

INSERT INTO public.media_tags (id, character_id, name, is_default)
VALUES ('00000000-0000-4000-8000-0000000d7353','00000000-0000-4000-8000-0000000d7321','Takeover media',false);
INSERT INTO public.character_media_assets
  (id, character_id, media_tag_id, source_path, preview_path, content_type, status, ingest_status, display_name, preview_generated_at)
VALUES ('00000000-0000-4000-8000-0000000d7354','00000000-0000-4000-8000-0000000d7321','00000000-0000-4000-8000-0000000d7353',
  'assets/takeover/source.webp','assets/takeover/preview.webp','image/webp','available','ready','Takeover media',clock_timestamp());
INSERT INTO public.character_media_asset_characters (media_asset_id, character_id)
VALUES ('00000000-0000-4000-8000-0000000d7354','00000000-0000-4000-8000-0000000d7321');
INSERT INTO public.character_media_asset_tags (media_asset_id, media_tag_id)
VALUES ('00000000-0000-4000-8000-0000000d7354','00000000-0000-4000-8000-0000000d7353');

SELECT ok(NOT has_function_privilege('anon', 'public.admin_take_conversation(uuid)', 'execute'),
  'Anonymous sessions cannot execute the takeover RPC');
SELECT is((SELECT count(*) FROM public.operators WHERE user_id = '00000000-0000-4000-8000-0000000d7303'), 0::bigint,
  'Admin starts without an Operator record');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d7302"}';
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT throws_like($$ SELECT * FROM public.get_admin_media_catalog('00000000-0000-4000-8000-0000000d7333') $$,
  'admin_required', 'A worker cannot select the admin media route');
SELECT throws_like(
  $$ SELECT public.admin_take_conversation('00000000-0000-4000-8000-0000000d7331') $$,
  'admin_required', 'An ordinary worker cannot invoke Admin takeover');

SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d7303"}';
SET LOCAL request.headers = '{}';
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
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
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
SET LOCAL request.headers = '{}';
SELECT throws_like($$ SELECT public.reserve_admin_character_media_asset(
    '00000000-0000-4000-8000-0000000d7333', '00000000-0000-4000-8000-0000000d7354') $$,
  'admin_takeover_required', 'Owning another conversation does not authorize this reservation');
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
SELECT ok(EXISTS (SELECT 1 FROM public.get_admin_media_catalog('00000000-0000-4000-8000-0000000d7333')
  WHERE id = '00000000-0000-4000-8000-0000000d7354' AND is_reservable),
  'A role-only owner can select media even before the first business message');
SELECT lives_ok($$
  SELECT set_config('admintake.photo', public.reserve_admin_character_media_asset(
    '00000000-0000-4000-8000-0000000d7333', '00000000-0000-4000-8000-0000000d7354')->>'reservation_id', true)
$$, 'Admin can reserve a photo during the initial takeover window');
SELECT is(public.release_admin_character_media_reservation(current_setting('admintake.photo')::uuid)->>'state',
  'released', 'Admin can cancel their own reservation');
SELECT lives_ok($$
  SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d7333', 'First Admin message',
    (current_setting('admintake.empty')::jsonb->>'cycle_id')::uuid, '00000000-0000-4000-8000-0000000d7343')
$$, 'Admin can send the first business message using the takeover deadline');
SELECT lives_ok($$
  SELECT set_config('admintake.photo', public.reserve_admin_character_media_asset(
    '00000000-0000-4000-8000-0000000d7333', '00000000-0000-4000-8000-0000000d7354')->>'reservation_id', true)
$$, 'Admin can reserve again after the first message');
RESET ROLE;
SELECT is(public.resolve_character_media_preview_path_for_server(
  '00000000-0000-4000-8000-0000000d7303', 'reserved_preview', current_setting('admintake.photo')::uuid),
  'assets/takeover/preview.webp', 'The server resolves the owner preview without a worker profile');
SELECT is(public.resolve_character_media_preview_path_for_server(
  '00000000-0000-4000-8000-0000000d7302', 'reserved_preview', current_setting('admintake.photo')::uuid),
  NULL::text, 'An assigned worker cannot preview the admin reservation');
SET LOCAL ROLE authenticated;
SELECT throws_like($$
  SELECT public.send_operator_media_message(current_setting('admintake.photo')::uuid, NULL, 'permanent',
    (current_setting('admintake.result')::jsonb->>'cycle_id')::uuid)
$$, 'handling_cycle_token_invalid', 'A different takeover receipt cannot authorize this send');
SELECT lives_ok($$
  SELECT public.send_operator_media_message(current_setting('admintake.photo')::uuid, NULL, 'permanent',
    (current_setting('admintake.empty')::jsonb->>'cycle_id')::uuid)
$$, 'Admin sends media using the owned cycle');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.message_attachments att
  JOIN public.messages m ON m.id = att.message_id
  WHERE m.conversation_id = '00000000-0000-4000-8000-0000000d7333'
    AND m.sender_id = '00000000-0000-4000-8000-0000000d7303'
    AND m.handling_cycle_id = (current_setting('admintake.empty')::jsonb->>'cycle_id')::uuid),
  1::bigint, 'Only one photo is recorded on the correct admin cycle');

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

UPDATE public.conversations SET inactivity_expires_at = last_business_message_at,
  late_claim_expires_at = NULL WHERE id = '00000000-0000-4000-8000-0000000d7333';
SET LOCAL ROLE authenticated;
SELECT throws_like($$ SELECT * FROM public.get_admin_media_catalog('00000000-0000-4000-8000-0000000d7333') $$,
  'handling_cycle_expired', 'An expired admin cycle cannot open the catalog');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
