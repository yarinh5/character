BEGIN;

CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;

CREATE OR REPLACE FUNCTION pg_temp.v4_3_e1_create_user(_id uuid, _email text)
RETURNS void LANGUAGE sql AS $$
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at
  ) VALUES (
    _id, 'authenticated', 'authenticated', _email, 'not-used-by-local-tests', clock_timestamp(),
    '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, clock_timestamp(), clock_timestamp()
  );
$$;

CREATE OR REPLACE FUNCTION pg_temp.v4_3_e1_counts()
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'messages', (SELECT count(*) FROM public.messages),
    'attachments', (SELECT count(*) FROM public.message_attachments),
    'sticker_attempts', (SELECT count(*) FROM private.sticker_send_attempts),
    'scores', (SELECT count(*) FROM public.operator_score_events),
    'ledger', (SELECT count(*) FROM public.credit_transactions),
    'notifications', (SELECT count(*) FROM public.notifications),
    'analytics', (SELECT count(*) FROM public.analytics_events)
  );
$$;

SELECT pg_temp.v4_3_e1_create_user('00000000-0000-4000-8000-000000090101', 'v4-3-e1-client@example.invalid');
SELECT pg_temp.v4_3_e1_create_user('00000000-0000-4000-8000-000000090102', 'v4-3-e1-owner@example.invalid');
SELECT pg_temp.v4_3_e1_create_user('00000000-0000-4000-8000-000000090103', 'v4-3-e1-other@example.invalid');
SELECT pg_temp.v4_3_e1_create_user('00000000-0000-4000-8000-000000090104', 'v4-3-e1-admin-worker@example.invalid');

INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-4000-8000-000000090102', 'operator'),
  ('00000000-0000-4000-8000-000000090103', 'operator'),
  ('00000000-0000-4000-8000-000000090104', 'operator'),
  ('00000000-0000-4000-8000-000000090104', 'admin');

INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at) VALUES
  ('00000000-0000-4000-8000-000000091102', '00000000-0000-4000-8000-000000090102', 'V4-3-E1 owner', true, 'available', 'online', clock_timestamp()),
  ('00000000-0000-4000-8000-000000091103', '00000000-0000-4000-8000-000000090103', 'V4-3-E1 other', true, 'available', 'online', clock_timestamp()),
  ('00000000-0000-4000-8000-000000091104', '00000000-0000-4000-8000-000000090104', 'V4-3-E1 admin worker', true, 'available', 'online', clock_timestamp());

INSERT INTO public.characters (id, name, is_active, is_visible, availability_status) VALUES
  ('00000000-0000-4000-8000-000000092101', 'V4-3-E1 blocked character', true, true, 'available'),
  ('00000000-0000-4000-8000-000000092102', 'V4-3-E1 owner character', true, true, 'available'),
  ('00000000-0000-4000-8000-000000092103', 'V4-3-E1 admin character', true, true, 'available'),
  ('00000000-0000-4000-8000-000000092104', 'V4-3-E1 non-pending release character', true, true, 'available');

INSERT INTO public.character_operator_assignments (character_id, operator_id)
SELECT character_id, operator_id
FROM (VALUES
  ('00000000-0000-4000-8000-000000092101'::uuid),
  ('00000000-0000-4000-8000-000000092102'::uuid),
  ('00000000-0000-4000-8000-000000092103'::uuid),
  ('00000000-0000-4000-8000-000000092104'::uuid)
) AS characters(character_id)
CROSS JOIN (VALUES
  ('00000000-0000-4000-8000-000000091102'::uuid),
  ('00000000-0000-4000-8000-000000091103'::uuid),
  ('00000000-0000-4000-8000-000000091104'::uuid)
) AS operators(operator_id);

WITH active_conversation_clock AS (
  SELECT clock_timestamp() AS activity_at
)
INSERT INTO public.conversations (
  id,
  client_id,
  character_id,
  assigned_operator_id,
  status,
  last_business_message_at,
  inactivity_expires_at
)
SELECT
  fixture.id,
  fixture.client_id,
  fixture.character_id,
  fixture.assigned_operator_id,
  fixture.status,
  activity_at,
  activity_at + interval '180 seconds'
FROM (VALUES
  ('00000000-0000-4000-8000-000000093101'::uuid, '00000000-0000-4000-8000-000000090101'::uuid, '00000000-0000-4000-8000-000000092101'::uuid, '00000000-0000-4000-8000-000000091102'::uuid, 'open'::public.conversation_status),
  ('00000000-0000-4000-8000-000000093102'::uuid, '00000000-0000-4000-8000-000000090101'::uuid, '00000000-0000-4000-8000-000000092102'::uuid, '00000000-0000-4000-8000-000000091102'::uuid, 'open'::public.conversation_status),
  ('00000000-0000-4000-8000-000000093103'::uuid, '00000000-0000-4000-8000-000000090101'::uuid, '00000000-0000-4000-8000-000000092103'::uuid, '00000000-0000-4000-8000-000000091102'::uuid, 'open'::public.conversation_status),
  ('00000000-0000-4000-8000-000000093104'::uuid, '00000000-0000-4000-8000-000000090101'::uuid, '00000000-0000-4000-8000-000000092104'::uuid, '00000000-0000-4000-8000-000000091102'::uuid, 'open'::public.conversation_status)
) AS fixture(id, client_id, character_id, assigned_operator_id, status)
CROSS JOIN active_conversation_clock;

INSERT INTO public.conversation_work_items (id, conversation_id, client_id, character_id, status, responsible_operator_id, assigned_at, last_activity_at) VALUES
  ('00000000-0000-4000-8000-000000094101', '00000000-0000-4000-8000-000000093101', '00000000-0000-4000-8000-000000090101', '00000000-0000-4000-8000-000000092101', 'assigned', '00000000-0000-4000-8000-000000091102', clock_timestamp(), clock_timestamp()),
  ('00000000-0000-4000-8000-000000094102', '00000000-0000-4000-8000-000000093102', '00000000-0000-4000-8000-000000090101', '00000000-0000-4000-8000-000000092102', 'assigned', '00000000-0000-4000-8000-000000091102', clock_timestamp(), clock_timestamp()),
  ('00000000-0000-4000-8000-000000094103', '00000000-0000-4000-8000-000000093103', '00000000-0000-4000-8000-000000090101', '00000000-0000-4000-8000-000000092103', 'assigned', '00000000-0000-4000-8000-000000091102', clock_timestamp(), clock_timestamp()),
  ('00000000-0000-4000-8000-000000094104', '00000000-0000-4000-8000-000000093104', '00000000-0000-4000-8000-000000090101', '00000000-0000-4000-8000-000000092104', 'assigned', '00000000-0000-4000-8000-000000091102', clock_timestamp(), clock_timestamp());

INSERT INTO public.conversation_handling_cycles (conversation_id, work_item_id, operator_id) VALUES
  ('00000000-0000-4000-8000-000000093101', '00000000-0000-4000-8000-000000094101', '00000000-0000-4000-8000-000000091102'),
  ('00000000-0000-4000-8000-000000093102', '00000000-0000-4000-8000-000000094102', '00000000-0000-4000-8000-000000091102'),
  ('00000000-0000-4000-8000-000000093103', '00000000-0000-4000-8000-000000094103', '00000000-0000-4000-8000-000000091102'),
  ('00000000-0000-4000-8000-000000093104', '00000000-0000-4000-8000-000000094104', '00000000-0000-4000-8000-000000091102');

-- Drive the positive release scenario through the canonical message trigger.
-- This is intentionally not a direct assignment to needs_handling/pending_since.
INSERT INTO public.messages (
  id, conversation_id, sender_type, sender_id, content, created_at
)
VALUES (
  '00000000-0000-4000-8000-000000096101',
  '00000000-0000-4000-8000-000000093101',
  'client'::public.sender_type,
  '00000000-0000-4000-8000-000000090101',
  'pending client request before release',
  clock_timestamp()
);

SELECT plan(49);

SELECT is(
  to_regprocedure('private.assert_operator_can_send_conversation_message(uuid,boolean)'),
  NULL::regprocedure,
  'The obsolete opt-out overload is absent'
);
SELECT is(
  has_function_privilege(
    'authenticated',
    'private.assert_operator_can_send_for_cycle(uuid,uuid)'::regprocedure,
    'EXECUTE'
  ),
  false,
  'Authenticated callers cannot execute the strict cycle-token guard directly'
);
SELECT is(
  has_function_privilege(
    'service_role',
    'private.assert_operator_can_send_for_cycle(uuid,uuid)'::regprocedure,
    'EXECUTE'
  ),
  false,
  'service_role has no direct execute grant on the strict cycle-token guard'
);
SELECT is(
  has_function_privilege(
    'anon',
    'private.assert_operator_can_send_conversation_message(uuid)'::regprocedure,
    'EXECUTE'
  ),
  false,
  'Anonymous callers cannot execute the one-argument send guard'
);
SELECT is(
  has_function_privilege(
    'authenticated',
    'private.assert_operator_can_send_conversation_message(uuid)'::regprocedure,
    'EXECUTE'
  ),
  false,
  'Authenticated callers cannot execute the one-argument send guard'
);
SELECT is(
  has_function_privilege(
    'service_role',
    'private.assert_operator_can_send_conversation_message(uuid)'::regprocedure,
    'EXECUTE'
  ),
  false,
  'service_role has no direct execute grant on the one-argument send guard'
);
SELECT is(
  (
    SELECT role.rolname
    FROM pg_proc proc
    JOIN pg_roles role ON role.oid = proc.proowner
    WHERE proc.oid = 'private.assert_operator_can_send_for_cycle(uuid,uuid)'::regprocedure
  ),
  'postgres',
  'The strict cycle-token guard remains owned by postgres'
);

SELECT set_config('v4_3_e1.before_other', pg_temp.v4_3_e1_counts()::text, true);
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090103';
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT is(current_user::text, 'authenticated'::text, 'Other assigned operator runs as authenticated');
SELECT is(auth.uid(), '00000000-0000-4000-8000-000000090103'::uuid, 'Other assigned operator JWT resolves');
SELECT throws_like(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093101'::uuid, 'blocked other operator', NULL)$$,
  'handling_cycle_token_invalid',
  'Other assigned operator cannot send while another active cycle owns the conversation'
);
SELECT throws_like(
  $$SELECT public.send_operator_sticker_message('00000000-0000-4000-8000-000000093101'::uuid, '00000000-0000-4000-8000-000000095101'::uuid, '00000000-0000-4000-8000-000000095102'::uuid, NULL)$$,
  'handling_cycle_token_invalid',
  'Other assigned operator cannot send a Sticker while another active cycle owns the conversation'
);
RESET ROLE;
SELECT is(pg_temp.v4_3_e1_counts(), current_setting('v4_3_e1.before_other')::jsonb, 'Rejected other-operator send has no message, attachment, sticker, score, ledger, notification, or analytics side effect');

SELECT set_config('v4_3_e1.owner_cycle', (SELECT id::text FROM public.conversation_handling_cycles WHERE conversation_id = '00000000-0000-4000-8000-000000093102'::uuid AND ended_at IS NULL), true);
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090102';
SELECT set_config('request.headers', set_config('fixture.worker_2', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT lives_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093102'::uuid, 'owner response', current_setting('v4_3_e1.owner_cycle')::uuid)$$,
  'Cycle owner can send an operator message'
);
RESET ROLE;
SELECT is(
  (SELECT count(*) FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-000000093102'::uuid AND sender_id = '00000000-0000-4000-8000-000000090102'::uuid),
  1::bigint,
  'Owner response persists exactly once'
);

SELECT set_config('v4_3_e1.before_admin', pg_temp.v4_3_e1_counts()::text, true);
SELECT set_config('v4_3_e1.admin_cycle', (SELECT id::text FROM public.conversation_handling_cycles WHERE conversation_id = '00000000-0000-4000-8000-000000093103'::uuid AND ended_at IS NULL), true);
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090104';
SET LOCAL request.headers = '{}';
SELECT is(auth.uid(), '00000000-0000-4000-8000-000000090104'::uuid, 'Admin worker JWT resolves');
SELECT throws_like(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093103'::uuid, 'blocked admin worker', current_setting('v4_3_e1.admin_cycle')::uuid)$$,
  'admin_takeover_required',
  'Admin worker must use an explicit takeover path before sending'
);
RESET ROLE;
SELECT is(pg_temp.v4_3_e1_counts(), current_setting('v4_3_e1.before_admin')::jsonb, 'Rejected Admin worker send has no side effect');

SELECT is(
  (
    SELECT jsonb_build_object(
      'needs_handling', needs_handling,
      'pending_since_present', pending_since IS NOT NULL,
      'expiry_seconds', extract(epoch FROM (inactivity_expires_at - last_business_message_at))::integer,
      'not_expired', inactivity_expires_at > clock_timestamp()
    )
    FROM public.conversations
    WHERE id = '00000000-0000-4000-8000-000000093101'::uuid
  ),
  '{"needs_handling":true,"pending_since_present":true,"expiry_seconds":180,"not_expired":true}'::jsonb,
  'Canonical Client event creates valid pending work before release'
);

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090102';
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT lives_ok(
  $$SELECT public.release_operator_conversation('00000000-0000-4000-8000-000000093101'::uuid, 'released')$$,
  'Cycle owner can explicitly release pending responsibility'
);
RESET ROLE;
SELECT is(
  (SELECT count(*) FROM public.conversation_handling_cycles WHERE conversation_id = '00000000-0000-4000-8000-000000093101'::uuid AND ended_at IS NULL),
  0::bigint,
  'Pending release ends the active cycle'
);
SELECT is(
  (
    SELECT jsonb_build_object(
      'assigned_operator_id', conversation.assigned_operator_id,
      'work_status', work_item.status,
      'responsible_operator_id', work_item.responsible_operator_id,
      'needs_handling', conversation.needs_handling,
      'pending_since_present', conversation.pending_since IS NOT NULL
    )
    FROM public.conversations conversation
    JOIN public.conversation_work_items work_item
      ON work_item.id = '00000000-0000-4000-8000-000000094101'::uuid
    WHERE conversation.id = '00000000-0000-4000-8000-000000093101'::uuid
  ),
  '{"assigned_operator_id":null,"work_status":"new","responsible_operator_id":null,"needs_handling":true,"pending_since_present":true}'::jsonb,
  'Pending release removes ownership and returns one work item to NEW'
);

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090103';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT lives_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093101'::uuid, 'post release response', NULL)$$,
  'Assigned Operator can claim and send after pending work is released'
);
RESET ROLE;
SELECT is(
  (
    SELECT jsonb_build_object(
      'assigned_operator_id', conversation.assigned_operator_id,
      'work_status', work_item.status,
      'responsible_operator_id', work_item.responsible_operator_id,
      'active_cycle_operator_id', cycle.operator_id
    )
    FROM public.conversations conversation
    JOIN public.conversation_work_items work_item
      ON work_item.id = '00000000-0000-4000-8000-000000094101'::uuid
    LEFT JOIN public.conversation_handling_cycles cycle
      ON cycle.conversation_id = conversation.id
     AND cycle.ended_at IS NULL
    WHERE conversation.id = '00000000-0000-4000-8000-000000093101'::uuid
  ),
  '{"assigned_operator_id":"00000000-0000-4000-8000-000000091103","work_status":"assigned","responsible_operator_id":"00000000-0000-4000-8000-000000091103","active_cycle_operator_id":"00000000-0000-4000-8000-000000091103"}'::jsonb,
  'Claim-on-send gives authority to the assigned Operator'
);
SELECT is(
  (SELECT count(*) FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-000000093101'::uuid AND sender_id = '00000000-0000-4000-8000-000000090103'::uuid AND content = 'post release response'),
  1::bigint,
  'Post-release claim response persists exactly once'
);

SELECT is(
  (
    SELECT jsonb_build_object(
      'needs_handling', needs_handling,
      'pending_since', pending_since,
      'active_cycle_count', (
        SELECT count(*)
        FROM public.conversation_handling_cycles cycle
        WHERE cycle.conversation_id = conversation.id
          AND cycle.ended_at IS NULL
      )
    )
    FROM public.conversations conversation
    WHERE id = '00000000-0000-4000-8000-000000093104'::uuid
  ),
  '{"needs_handling":null,"pending_since":null,"active_cycle_count":1}'::jsonb,
  'Non-pending release fixture has no work waiting'
);

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090102';
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT lives_ok(
  $$SELECT public.release_operator_conversation('00000000-0000-4000-8000-000000093104'::uuid, 'released')$$,
  'Cycle owner can release a conversation with no pending work'
);
RESET ROLE;
SELECT is(
  (
    SELECT jsonb_build_object(
      'assigned_operator_id', conversation.assigned_operator_id,
      'work_status', work_item.status,
      'responsible_operator_id', work_item.responsible_operator_id,
      'active_cycle_count', (
        SELECT count(*)
        FROM public.conversation_handling_cycles cycle
        WHERE cycle.conversation_id = conversation.id
          AND cycle.ended_at IS NULL
      )
    )
    FROM public.conversations conversation
    JOIN public.conversation_work_items work_item
      ON work_item.id = '00000000-0000-4000-8000-000000094104'::uuid
    WHERE conversation.id = '00000000-0000-4000-8000-000000093104'::uuid
  ),
  '{"assigned_operator_id":null,"work_status":"closed","responsible_operator_id":null,"active_cycle_count":0}'::jsonb,
  'Non-pending release leaves the conversation unowned and out of NEW'
);

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090103';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT throws_like(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093104'::uuid, 'rejected non-pending response', NULL)$$,
  'conversation_not_available_for_claim',
  'Send after non-pending release is not available for claim'
);
RESET ROLE;
SELECT is(
  (SELECT count(*) FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-000000093104'::uuid AND content = 'rejected non-pending response'),
  0::bigint,
  'Rejected non-pending release send writes no message'
);
SELECT is(
  (
    SELECT jsonb_build_object(
      'assigned_operator_id', conversation.assigned_operator_id,
      'active_cycle_count', (
        SELECT count(*)
        FROM public.conversation_handling_cycles cycle
        WHERE cycle.conversation_id = conversation.id
          AND cycle.ended_at IS NULL
      )
    )
    FROM public.conversations conversation
    WHERE conversation.id = '00000000-0000-4000-8000-000000093104'::uuid
  ),
  '{"assigned_operator_id":null,"active_cycle_count":0}'::jsonb,
  'Rejected non-pending release send creates no cycle or ownership'
);

-- The actual Admin workspace uses an assigned active worker identity even if its
-- sole current role is Admin. The transfer receipt is the authority for every send.
DELETE FROM public.user_roles WHERE user_id = '00000000-0000-4000-8000-000000090104' AND role = 'operator';
UPDATE public.system_settings SET value = 'true'::jsonb WHERE key IN ('stickers_enabled', 'scoring_enabled');
INSERT INTO public.sticker_collections (id, slug, name, character_id, is_active)
VALUES ('00000000-0000-4000-8000-000000097201','m208-admin','Admin sticker catalog','00000000-0000-4000-8000-000000092103',true);
INSERT INTO public.stickers (id, collection_id, slug, name, object_path, width, height, byte_size, is_active, ingest_status, processed_at, price_credits)
VALUES ('00000000-0000-4000-8000-000000097202','00000000-0000-4000-8000-000000097201','m208-sticker','Admin sticker',
  'collections/00000000-0000-4000-8000-000000097201/stickers/00000000-0000-4000-8000-000000097202/render.webp',1,1,1,true,'ready',clock_timestamp(),0);
INSERT INTO public.media_tags (id, character_id, name, is_default)
VALUES ('00000000-0000-4000-8000-000000097203','00000000-0000-4000-8000-000000092103','M208 media',false);
INSERT INTO public.character_media_assets
  (id, character_id, media_tag_id, source_path, preview_path, content_type, status, ingest_status, display_name, preview_generated_at)
VALUES ('00000000-0000-4000-8000-000000097204','00000000-0000-4000-8000-000000092103','00000000-0000-4000-8000-000000097203',
  'assets/m208-admin/source.webp','assets/m208-admin/preview.webp','image/webp','available','ready','M208 media',clock_timestamp());
INSERT INTO public.character_media_asset_characters (media_asset_id, character_id)
VALUES ('00000000-0000-4000-8000-000000097204','00000000-0000-4000-8000-000000092103');
INSERT INTO public.character_media_asset_tags (media_asset_id, media_tag_id)
VALUES ('00000000-0000-4000-8000-000000097204','00000000-0000-4000-8000-000000097203');
INSERT INTO public.messages (conversation_id,sender_type,sender_id,content)
VALUES ('00000000-0000-4000-8000-000000093103','client','00000000-0000-4000-8000-000000090101','Admin handling request');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090103';
SELECT lives_ok($$SELECT public.block_client_for_operator('00000000-0000-4000-8000-000000090101',
  'operator local block',NULL,'00000000-0000-4000-8000-000000093103','chat')$$,'New target records a local block');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090104';
SET LOCAL request.headers = '{}';
SELECT throws_like($$SELECT public.admin_reassign_conversation('00000000-0000-4000-8000-000000093103',
  '00000000-0000-4000-8000-000000091103','reviewed transfer to blocked worker')$$,'client_blocked_by_operator',
  'Admin cannot transfer the conversation to a worker who has blocked its client');
RESET ROLE;
SELECT ok(EXISTS (SELECT 1 FROM public.conversation_handling_cycles
  WHERE id = current_setting('v4_3_e1.admin_cycle')::uuid AND ended_at IS NULL)
  AND NOT EXISTS (SELECT 1 FROM public.audit_logs WHERE metadata->>'reason' = 'reviewed transfer to blocked worker'),
  'A refused transfer preserves the current authority and its audit');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('m208.admin_cycle', public.admin_reassign_conversation('00000000-0000-4000-8000-000000093103',
  '00000000-0000-4000-8000-000000091104','reviewed Admin takeover')->>'cycle_id',true)$$,
  'Taking responsibility with a reason returns the new Admin cycle');
SELECT is((SELECT cycle_id FROM public.get_operator_conversation_responsibility('00000000-0000-4000-8000-000000093103')
  WHERE state = 'mine'), current_setting('m208.admin_cycle')::uuid,'Reload recovers the owned documented cycle');
SELECT lives_ok($$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093103','Admin text',current_setting('m208.admin_cycle')::uuid,
  '00000000-0000-4000-8000-000000097211')$$,'Admin sends text on the documented cycle');
SELECT lives_ok($$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093103','Admin text',current_setting('m208.admin_cycle')::uuid,
  '00000000-0000-4000-8000-000000097211')$$,'Retry uses the same Admin text receipt');
SELECT lives_ok($$SELECT set_config('m208.reservation',public.reserve_admin_character_media_asset('00000000-0000-4000-8000-000000093103',
  '00000000-0000-4000-8000-000000097204')->>'reservation_id',true)$$,'Admin reserves media for the owned cycle');
SELECT lives_ok($$SELECT public.send_operator_media_message(current_setting('m208.reservation')::uuid,'Admin photo','permanent',
  current_setting('m208.admin_cycle')::uuid)$$,'Admin sends the reserved media on the documented cycle');
SELECT lives_ok($$SELECT public.send_operator_sticker_message('00000000-0000-4000-8000-000000093103','00000000-0000-4000-8000-000000097202',
  '00000000-0000-4000-8000-000000097212',current_setting('m208.admin_cycle')::uuid)$$,'Admin sends a sticker on the documented cycle');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.messages m JOIN private.handling_send_authority_evidence e ON e.message_id = m.id
  WHERE m.conversation_id = '00000000-0000-4000-8000-000000093103' AND m.sender_type = 'operator'
    AND m.sender_id = '00000000-0000-4000-8000-000000090104' AND e.actor_user_id = m.sender_id
    AND m.handling_cycle_id = current_setting('m208.admin_cycle')::uuid AND e.handling_cycle_id = m.handling_cycle_id
    AND m.handling_effect = 'staff_response'),3::bigint,'All three Admin sends keep the actor, character-side message and exact cycle; retry has one outcome');
SELECT is((SELECT count(*) FROM public.operator_score_events WHERE operator_id = '00000000-0000-4000-8000-000000091104'),
  0::bigint,'Admin text, media and sticker create no Operator Points events');
SELECT ok(NOT EXISTS (SELECT 1 FROM public.operator_point_transactions WHERE operator_id = '00000000-0000-4000-8000-000000091104')
  AND EXISTS (SELECT 1 FROM public.message_attachments a JOIN public.messages m ON m.id = a.message_id WHERE m.content = 'Admin photo')
  AND EXISTS (SELECT 1 FROM public.message_stickers WHERE sticker_id = '00000000-0000-4000-8000-000000097202'),
  'Admin sends preserve their attachments and leave the Operator Points ledger untouched');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('m208.worker_cycle',public.admin_reassign_conversation('00000000-0000-4000-8000-000000093103',
  '00000000-0000-4000-8000-000000091102','return to worker')->>'cycle_id',true)$$,'Admin returns authority to a worker');
SELECT throws_like($$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093103','revoked',current_setting('m208.admin_cycle')::uuid)$$,
  'admin_takeover_required','Transfer immediately revokes Admin text authority');
SELECT throws_like($$SELECT public.send_operator_media_message(current_setting('m208.reservation')::uuid,'Admin photo','permanent',current_setting('m208.admin_cycle')::uuid)$$,
  'admin_takeover_required','Transfer revokes Admin media replay authority');
SELECT throws_like($$SELECT public.send_operator_sticker_message('00000000-0000-4000-8000-000000093103','00000000-0000-4000-8000-000000097202',
  '00000000-0000-4000-8000-000000097212',current_setting('m208.admin_cycle')::uuid)$$,
  'admin_takeover_required','Transfer revokes Admin sticker replay authority');
RESET ROLE;
INSERT INTO public.messages (conversation_id,sender_type,sender_id,content)
VALUES ('00000000-0000-4000-8000-000000093103','client','00000000-0000-4000-8000-000000090101','New client message for worker');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000090102';
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT lives_ok($$SELECT public.send_operator_message('00000000-0000-4000-8000-000000093103','worker reply after Admin',current_setting('m208.worker_cycle')::uuid)$$,
  'A regular worker can send after the transfer');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.operator_score_events e JOIN public.messages m ON m.id = e.message_id
  WHERE m.content = 'worker reply after Admin' AND e.points = 1),1::bigint,'The regular worker still earns the first response point');

SELECT * FROM finish();
ROLLBACK;
