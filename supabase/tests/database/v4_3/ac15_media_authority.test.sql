-- AC15 #7-9: exercise the public send RPCs, then re-resolve an opened gift.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(11);

INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT id, 'authenticated', 'authenticated', 'ac15-media-' || label || '@example.invalid',
  'x', now(), '{}', '{}', now(), now()
FROM (VALUES
  ('ac150000-0000-4000-8000-000000000001'::uuid, 'client'),
  ('ac150000-0000-4000-8000-000000000002'::uuid, 'worker'),
  ('ac150000-0000-4000-8000-000000000003'::uuid, 'admin')
) actors(id, label);
INSERT INTO public.user_roles (user_id, role) VALUES
  ('ac150000-0000-4000-8000-000000000002', 'operator'),
  ('ac150000-0000-4000-8000-000000000003', 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at)
VALUES ('ac150000-0000-4000-8000-000000000102', 'ac150000-0000-4000-8000-000000000002',
  'AC15 Media', true, 'available', 'online', clock_timestamp());
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status) VALUES
  ('ac150000-0000-4000-8000-000000000201', 'AC15 Media A', true, true, 'available'),
  ('ac150000-0000-4000-8000-000000000202', 'AC15 Media B', true, true, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES ('ac150000-0000-4000-8000-000000000201', 'ac150000-0000-4000-8000-000000000102')
ON CONFLICT DO NOTHING;
INSERT INTO public.media_tags (id, character_id, name, is_default) VALUES
  ('ac150000-0000-4000-8000-000000000301', 'ac150000-0000-4000-8000-000000000201', 'Media A', true),
  ('ac150000-0000-4000-8000-000000000302', 'ac150000-0000-4000-8000-000000000202', 'Media B', true);
INSERT INTO public.character_media_assets (id, character_id, media_tag_id, source_path, preview_path,
  content_type, status, ingest_status, display_name, preview_generated_at, is_global)
SELECT id, 'ac150000-0000-4000-8000-000000000201', 'ac150000-0000-4000-8000-000000000301',
  'assets/' || id || '/source.webp', 'assets/' || id || '/preview.webp',
  'image/webp', 'available', 'ready', label, clock_timestamp(), shared
FROM (VALUES
  ('ac150000-0000-4000-8000-000000000401'::uuid, 'Assigned', false),
  ('ac150000-0000-4000-8000-000000000402'::uuid, 'Shared', true),
  ('ac150000-0000-4000-8000-000000000403'::uuid, 'Control', true)
) assets(id, label, shared);
INSERT INTO public.character_media_asset_characters (media_asset_id, character_id)
VALUES ('ac150000-0000-4000-8000-000000000401', 'ac150000-0000-4000-8000-000000000201');
INSERT INTO public.sticker_collections (id, slug, name, is_active)
VALUES ('ac150000-0000-4000-8000-000000000701', 'ac15-media', 'AC15 Media', true);
INSERT INTO public.stickers (id, collection_id, slug, name, object_path, width, height, byte_size,
  ingest_status, price_credits, is_active, is_gift, processed_at)
VALUES ('ac150000-0000-4000-8000-000000000801', 'ac150000-0000-4000-8000-000000000701',
  'ac15-gift', 'AC15 Gift', 'collections/ac150000-0000-4000-8000-000000000701/stickers/ac150000-0000-4000-8000-000000000801/render.webp',
  64, 64, 1024, 'ready', 20, true, true, clock_timestamp());
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned)
VALUES ('ac150000-0000-4000-8000-000000000001', 20, 20)
ON CONFLICT (user_id) DO UPDATE SET balance = 20, lifetime_earned = 20;
INSERT INTO public.conversations (id, client_id, character_id)
VALUES ('ac150000-0000-4000-8000-000000000501', 'ac150000-0000-4000-8000-000000000001',
  'ac150000-0000-4000-8000-000000000201');
INSERT INTO public.messages (conversation_id, sender_type, sender_id, content)
VALUES ('ac150000-0000-4000-8000-000000000501', 'client', 'ac150000-0000-4000-8000-000000000001', 'AC15 Media request');
SELECT set_config('ac15.item', id::text, true) FROM public.conversation_work_items
WHERE conversation_id = 'ac150000-0000-4000-8000-000000000501' AND status = 'new';

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = 'ac150000-0000-4000-8000-000000000002';
DO $$
DECLARE
  chat uuid := 'ac150000-0000-4000-8000-000000000501';
BEGIN
  PERFORM set_config('request.headers', jsonb_build_object('x-operator-window',
    public.acquire_operator_work_window()->>'window_token')::text, true);
  PERFORM set_config('ac15.cycle', public.claim_new_conversation(current_setting('ac15.item')::uuid)->>'cycle_id', true);
  PERFORM set_config('ac15.assigned', public.reserve_character_media_for_delivery(
    chat, 'ac150000-0000-4000-8000-000000000401', 'standard')->>'reservation_id', true);
  PERFORM set_config('ac15.shared', public.reserve_character_media_for_delivery(
    chat, 'ac150000-0000-4000-8000-000000000402', 'standard')->>'reservation_id', true);
  PERFORM set_config('ac15.control', public.reserve_character_media_for_delivery(
    chat, 'ac150000-0000-4000-8000-000000000403', 'standard')->>'reservation_id', true);
END $$;

-- Move the assigned and shared assets out of A's catalog while keeping both ready.
SET LOCAL "request.jwt.claim.sub" = 'ac150000-0000-4000-8000-000000000003';
SELECT public.set_admin_media_asset_assignments(asset_id,
  ARRAY['ac150000-0000-4000-8000-000000000202'::uuid], ARRAY['ac150000-0000-4000-8000-000000000302'::uuid], false)
FROM (VALUES ('ac150000-0000-4000-8000-000000000401'::uuid), ('ac150000-0000-4000-8000-000000000402'::uuid)) a(asset_id);
SET LOCAL "request.jwt.claim.sub" = 'ac150000-0000-4000-8000-000000000002';
SELECT throws_ok($$SELECT public.send_operator_media_message(current_setting('ac15.assigned')::uuid,
  NULL, 'permanent', current_setting('ac15.cycle')::uuid)$$,
  'P0001', 'media_asset_not_found', 'A removed assignment cannot authorize a new open send');
SELECT throws_ok($$SELECT public.send_operator_gift_media_message(current_setting('ac15.shared')::uuid,
  'ac150000-0000-4000-8000-000000000801', NULL, current_setting('ac15.cycle')::uuid)$$,
  'P0001', 'media_asset_not_found', 'A removed global grant cannot authorize a new gift send');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.character_media_deliveries
  WHERE conversation_id = 'ac150000-0000-4000-8000-000000000501'), 0::bigint, 'No stale delivery recorded');
SELECT is((SELECT count(*) FROM public.messages WHERE conversation_id = 'ac150000-0000-4000-8000-000000000501'
  AND sender_type = 'operator'), 0::bigint, 'No stale message persisted');

SET LOCAL ROLE authenticated;
SELECT set_config('ac15.photo', public.send_operator_gift_media_message(current_setting('ac15.control')::uuid,
  'ac150000-0000-4000-8000-000000000801', NULL, current_setting('ac15.cycle')::uuid)#>>'{attachment,id}', true);
SELECT ok(current_setting('ac15.photo')::uuid IS NOT NULL, 'Global-only asset can still be delivered');
SET LOCAL "request.jwt.claim.sub" = 'ac150000-0000-4000-8000-000000000003';
SELECT public.set_admin_media_asset_assignments('ac150000-0000-4000-8000-000000000403',
  ARRAY['ac150000-0000-4000-8000-000000000202'::uuid], ARRAY['ac150000-0000-4000-8000-000000000302'::uuid], false);
SET LOCAL "request.jwt.claim.sub" = 'ac150000-0000-4000-8000-000000000002';
SELECT is(public.send_operator_gift_media_message(current_setting('ac15.control')::uuid,
  'ac150000-0000-4000-8000-000000000801', NULL, current_setting('ac15.cycle')::uuid)->>'already_sent',
  'true', 'A completed send still replays after catalog removal');

SET LOCAL "request.jwt.claim.sub" = 'ac150000-0000-4000-8000-000000000001';
SET LOCAL request.headers = '{}';
SELECT set_config('ac15.purchase', public.purchase_attachment_gift(current_setting('ac15.photo')::uuid,
  'ac150000-0000-4000-8000-000000000801', gen_random_uuid())->>'purchase_id', true);
SELECT set_config('ac15.deadline', public.open_attachment_gift_purchase(current_setting('ac15.photo')::uuid,
  current_setting('ac15.purchase')::uuid, current_setting('ac15.purchase')::uuid)->>'expires_at', true);
RESET ROLE;

CREATE FUNCTION pg_temp.ac15_resolve() RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.resolve_message_attachment_media_for_server(
    'ac150000-0000-4000-8000-000000000001', current_setting('ac15.photo')::uuid)
$$;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.ac15_resolve()->>'access_expires_at', current_setting('ac15.deadline'), 'Original open deadline is signed');
RESET ROLE;
UPDATE public.profiles SET status = 'blocked' WHERE user_id = 'ac150000-0000-4000-8000-000000000001';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.ac15_resolve(), NULL::jsonb, 'Blocked client cannot re-sign an active gift');
RESET ROLE;
UPDATE public.profiles SET status = 'active' WHERE user_id = 'ac150000-0000-4000-8000-000000000001';
UPDATE public.conversations SET client_hidden_at = clock_timestamp() WHERE id = 'ac150000-0000-4000-8000-000000000501';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.ac15_resolve(), NULL::jsonb, 'Hidden chat cannot re-sign an active gift');
RESET ROLE;
UPDATE public.conversations SET client_hidden_at = NULL WHERE id = 'ac150000-0000-4000-8000-000000000501';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.ac15_resolve()->>'access_expires_at', current_setting('ac15.deadline'), 'Restoration does not renew expiry');
SELECT ok(public.resolve_message_attachment_media_for_server('ac150000-0000-4000-8000-000000000003',
  current_setting('ac15.photo')::uuid)->>'path' IS NOT NULL, 'Authorized staff preview remains available');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
