BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(19);

INSERT INTO auth.users (
  id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) VALUES
  ('00000000-0000-4000-8000-000000078001', 'authenticated', 'authenticated', 'wp07-client@example.invalid', 'x', now(), '{}', '{}', now(), now()),
  ('00000000-0000-4000-8000-000000078002', 'authenticated', 'authenticated', 'wp08-operator-a@example.invalid', 'x', now(), '{}', '{}', now(), now()),
  ('00000000-0000-4000-8000-000000078005', 'authenticated', 'authenticated', 't04-admin@example.invalid', 'x', now(), '{}', '{}', now(), now());
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-4000-8000-000000078002', 'operator'),
  ('00000000-0000-4000-8000-000000078005', 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active, presence_status, last_seen_at) VALUES
  ('00000000-0000-4000-8000-000000078102', '00000000-0000-4000-8000-000000078002', 'WP08 operator A', true, 'online', clock_timestamp());
INSERT INTO public.characters (id, name) VALUES
  ('00000000-0000-4000-8000-000000078201', 'WP07 character');
INSERT INTO public.media_tags (id, character_id, name, is_default) VALUES
  ('00000000-0000-4000-8000-000000078301', '00000000-0000-4000-8000-000000078201', 'WP07 media', true);
INSERT INTO public.character_media_assets (
  id, character_id, media_tag_id, source_path, preview_path, content_type,
  status, ingest_status, display_name, preview_generated_at
) VALUES (
  '00000000-0000-4000-8000-000000078401', '00000000-0000-4000-8000-000000078201',
  '00000000-0000-4000-8000-000000078301', 'assets/wp07/source.webp',
  'assets/wp07/preview.webp', 'image/webp', 'sent', 'ready', 'WP07 locked image', clock_timestamp()
);
INSERT INTO public.conversations (id, client_id, character_id, assigned_operator_id) VALUES (
  '00000000-0000-4000-8000-000000078501', '00000000-0000-4000-8000-000000078001',
  '00000000-0000-4000-8000-000000078201', '00000000-0000-4000-8000-000000078102'
);
INSERT INTO public.character_media_reservations (
  id, media_asset_id, conversation_id, client_id, operator_id, reserved_by_user_id,
  previous_asset_status, state, expires_at, ended_at
) VALUES (
  '00000000-0000-4000-8000-000000078601', '00000000-0000-4000-8000-000000078401',
  '00000000-0000-4000-8000-000000078501', '00000000-0000-4000-8000-000000078001',
  '00000000-0000-4000-8000-000000078102', '00000000-0000-4000-8000-000000078002',
  'available', 'consumed', clock_timestamp() + interval '5 minutes', clock_timestamp()
);
INSERT INTO public.sticker_collections (id, slug, name, is_active) VALUES
  ('00000000-0000-4000-8000-000000078701', 'wp07-gifts', 'WP07 Gifts', true);
INSERT INTO public.stickers (
  id, collection_id, slug, name, object_path, width, height, byte_size,
  ingest_status, price_credits, is_active, is_gift, processed_at
) VALUES
  ('00000000-0000-4000-8000-000000078801', '00000000-0000-4000-8000-000000078701',
   'exact-gift', 'Exact Gift', 'collections/00000000-0000-4000-8000-000000078701/stickers/00000000-0000-4000-8000-000000078801/render.webp',
   64, 64, 1024, 'ready', 100, true, true, clock_timestamp());
INSERT INTO public.messages (id, conversation_id, sender_type, sender_id, operator_id, content) VALUES (
  '00000000-0000-4000-8000-000000078901', '00000000-0000-4000-8000-000000078501',
  'operator', '00000000-0000-4000-8000-000000078002', '00000000-0000-4000-8000-000000078102', '[image]'
);
INSERT INTO public.message_attachments (
  id, message_id, media_asset_id, reservation_id, kind, access_mode, view_mode,
  price_credits_snapshot, required_gift_id, required_gift_name_snapshot,
  required_gift_price_credits_snapshot
) VALUES (
  '00000000-0000-4000-8000-000000078911', '00000000-0000-4000-8000-000000078901',
  '00000000-0000-4000-8000-000000078401', '00000000-0000-4000-8000-000000078601',
  'image', 'standard', 'paid_open', 100, '00000000-0000-4000-8000-000000078801', 'Exact Gift', 100
);
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned)
VALUES ('00000000-0000-4000-8000-000000078001', 300, 300);

-- Keep the same keys across failures and recovery. Even a broken writer can
-- finish this test by replaying its receipt instead of attempting a second open.
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078005';
SELECT public.disable_character_media_asset('00000000-0000-4000-8000-000000078401');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078001';
SELECT throws_ok($$SELECT public.purchase_attachment_gift(
  '00000000-0000-4000-8000-000000078911', '00000000-0000-4000-8000-000000078801',
  '00000000-0000-4000-8000-000000078921')$$,
  'P0001', 'gift_attachment_not_available', 'Disabled before purchase: no new charge is allowed');
RESET ROLE;
SELECT ok((SELECT balance = 300 AND lifetime_spent = 0 FROM public.credit_wallets
  WHERE user_id = '00000000-0000-4000-8000-000000078001'), 'The wallet is unchanged');
SELECT is((SELECT count(*) FROM public.gift_attachment_purchases
  WHERE attachment_id = '00000000-0000-4000-8000-000000078911'), 0::bigint, 'No purchase receipt');
SELECT is((SELECT count(*) FROM public.credit_transactions
  WHERE message_attachment_id = '00000000-0000-4000-8000-000000078911'), 0::bigint, 'No spend');
SELECT is((SELECT count(*) FROM public.messages
  WHERE conversation_id = '00000000-0000-4000-8000-000000078501' AND sender_type = 'client'),
  0::bigint, 'No gift message');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078005';
SELECT public.restore_character_media_asset('00000000-0000-4000-8000-000000078401');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078001';
SELECT set_config('t04.paid', public.purchase_attachment_gift(
  '00000000-0000-4000-8000-000000078911', '00000000-0000-4000-8000-000000078801',
  '00000000-0000-4000-8000-000000078921')::text, true);
SELECT is(current_setting('t04.paid')::jsonb->>'already_purchased', 'false',
  'Restoring media permits the first charge with the same key');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078005';
SELECT public.disable_character_media_asset('00000000-0000-4000-8000-000000078401');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078001';
SELECT is(public.purchase_attachment_gift(
  '00000000-0000-4000-8000-000000078911', '00000000-0000-4000-8000-000000078801',
  '00000000-0000-4000-8000-000000078921')->>'purchase_id',
  current_setting('t04.paid')::jsonb->>'purchase_id', 'Disable does not erase the charge receipt');
SELECT throws_ok($$SELECT public.open_attachment_gift_purchase(
  '00000000-0000-4000-8000-000000078911', (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid,
  '00000000-0000-4000-8000-000000078922')$$,
  'P0001', 'gift_attachment_not_available', 'Disabled between purchase and open: refuse consumption');
RESET ROLE;
SELECT ok((SELECT status = 'purchased' AND opened_at IS NULL FROM public.gift_attachment_purchases
  WHERE id = (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid), 'Paid gift remains unused');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078005';
SELECT public.restore_character_media_asset('00000000-0000-4000-8000-000000078401');
RESET ROLE;
UPDATE public.character_media_assets SET ingest_status = 'failed'
WHERE id = '00000000-0000-4000-8000-000000078401';
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078001';
SELECT throws_ok($$SELECT public.open_attachment_gift_purchase(
  '00000000-0000-4000-8000-000000078911', (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid,
  '00000000-0000-4000-8000-000000078922')$$,
  'P0001', 'gift_attachment_not_available', 'A failed preview cannot consume the purchase');
RESET ROLE;
UPDATE public.character_media_assets SET ingest_status = 'ready'
WHERE id = '00000000-0000-4000-8000-000000078401';
INSERT INTO public.conversation_deletion_requests
  (conversation_id, requested_by, idempotency_key, reason, status, access_blocked_at)
VALUES ('00000000-0000-4000-8000-000000078501', '00000000-0000-4000-8000-000000078005',
  '00000000-0000-4000-8000-000000078923', 'Synthetic revocation', 'access_blocked', now());
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.open_attachment_gift_purchase(
  '00000000-0000-4000-8000-000000078911', (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid,
  '00000000-0000-4000-8000-000000078922')$$,
  '42501', 'conversation_access_denied', 'Deletion blocks first open even if the conversation still looks open');
RESET ROLE;
UPDATE public.conversation_deletion_requests SET status = 'cancelled', updated_at = clock_timestamp()
WHERE requested_by = '00000000-0000-4000-8000-000000078005'
  AND idempotency_key = '00000000-0000-4000-8000-000000078923';
UPDATE public.conversations SET client_hidden_at = clock_timestamp()
WHERE id = '00000000-0000-4000-8000-000000078501';
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.open_attachment_gift_purchase(
  '00000000-0000-4000-8000-000000078911', (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid,
  '00000000-0000-4000-8000-000000078922')$$,
  'P0001', 'conversation_access_denied', 'Hiding the conversation prevents first open');
RESET ROLE;
UPDATE public.conversations SET client_hidden_at = NULL WHERE id = '00000000-0000-4000-8000-000000078501';
UPDATE public.profiles SET status = 'blocked' WHERE user_id = '00000000-0000-4000-8000-000000078001';
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.open_attachment_gift_purchase(
  '00000000-0000-4000-8000-000000078911', (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid,
  '00000000-0000-4000-8000-000000078922')$$,
  'P0001', 'client_account_inactive', 'Blocking the client prevents first open');
RESET ROLE;
SELECT is((SELECT count(*) FROM private.gift_attachment_open_sessions
  WHERE attachment_id = '00000000-0000-4000-8000-000000078911'), 0::bigint,
  'Denied attempts start no timed session');
UPDATE public.profiles SET status = 'active' WHERE user_id = '00000000-0000-4000-8000-000000078001';

SET LOCAL ROLE authenticated;
SELECT set_config('t04.opened', public.open_attachment_gift_purchase(
  '00000000-0000-4000-8000-000000078911', (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid,
  '00000000-0000-4000-8000-000000078922')::text, true);
SELECT is(current_setting('t04.opened')::jsonb->>'already_opened', 'false',
  'Restored access allows first open with the same key');
SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT is(public.resolve_message_attachment_media_for_server(
  '00000000-0000-4000-8000-000000078001', '00000000-0000-4000-8000-000000078911')->>'path',
  'assets/wp07/preview.webp', 'The signer resolves the opened asset');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078005';
SELECT public.disable_character_media_asset('00000000-0000-4000-8000-000000078401');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000078001';
SELECT is(public.open_attachment_gift_purchase(
  '00000000-0000-4000-8000-000000078911', (current_setting('t04.paid')::jsonb->>'purchase_id')::uuid,
  '00000000-0000-4000-8000-000000078922'),
  current_setting('t04.opened')::jsonb || '{"already_opened":true}'::jsonb,
  'Open replay returns the original session and deadline, not an extension');
SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT is(public.resolve_message_attachment_media_for_server(
  '00000000-0000-4000-8000-000000078001', '00000000-0000-4000-8000-000000078911'),
  NULL::jsonb, 'Replaying a receipt does not bypass signer revocation');
RESET ROLE;
SELECT ok((SELECT balance = 200 AND lifetime_spent = 100 FROM public.credit_wallets
  WHERE user_id = '00000000-0000-4000-8000-000000078001'), 'Exactly one charge across all retries');

SELECT * FROM finish();
ROLLBACK;
