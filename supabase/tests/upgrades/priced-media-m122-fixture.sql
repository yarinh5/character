-- Disposable local upgrade test only. Same database connection through M252.
-- Apply immediately before M123: new paid opens require Gifts from M123 on.
BEGIN;
CREATE FUNCTION pg_temp.cid(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT ('fa252120-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid
$$;
INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
                        raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT pg_temp.cid(n), 'authenticated', 'authenticated', 'legacy-pricing-' || n || '@example.invalid',
       'x', now(), '{}', '{}', now(), now() FROM generate_series(1,4) n;
INSERT INTO public.user_roles (user_id, role) VALUES
  (pg_temp.cid(2), 'operator'), (pg_temp.cid(3), 'operator'), (pg_temp.cid(4), 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at)
SELECT pg_temp.cid(n+10), pg_temp.cid(n), 'Worker ' || n, true, 'available', 'online', now()
FROM generate_series(2,3) n;
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
SELECT pg_temp.cid(n+20), 'Charge fixture ' || n, true, true, 'available' FROM generate_series(1,2) n;
INSERT INTO public.character_operator_assignments (character_id, operator_id)
SELECT pg_temp.cid(c), pg_temp.cid(o) FROM generate_series(21,22) c CROSS JOIN generate_series(12,13) o
ON CONFLICT DO NOTHING;
INSERT INTO public.conversations (id, client_id, character_id, status)
SELECT pg_temp.cid(n+30), pg_temp.cid(1), pg_temp.cid(n+20), 'open' FROM generate_series(1,2) n;
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned)
VALUES (pg_temp.cid(1), 40, 40)
ON CONFLICT (user_id) DO UPDATE SET balance = 40, lifetime_earned = 40, lifetime_spent = 0;
-- Pre-Gift paid opens and permanent unlocks use their attachment snapshots.
INSERT INTO public.system_settings(key,value) VALUES ('locked_images_enabled','true')
ON CONFLICT (key) DO UPDATE SET value=excluded.value;
INSERT INTO public.media_tags(id,character_id,name,is_default)
VALUES(pg_temp.cid(80),pg_temp.cid(21),'Legacy prices',true);
INSERT INTO public.character_media_assets(
  id,character_id,media_tag_id,source_path,preview_path,content_type,status,ingest_status,
  display_name,preview_generated_at,locked_price_credits,locked_teaser_path,locked_delivery_path,
  locked_derivatives_generated_at,locked_derivative_status)
VALUES (pg_temp.cid(81),pg_temp.cid(21),pg_temp.cid(80),'fixture/source1.webp',
  'fixture/preview1.webp','image/webp','sent','ready','Legacy locked',now(),10,
  'fixture/teaser.webp','fixture/delivery.webp',now(),'ready');
INSERT INTO public.character_media_assets(
  id,character_id,media_tag_id,source_path,preview_path,content_type,status,ingest_status,
  display_name,preview_generated_at,paid_open_price_credits)
VALUES (pg_temp.cid(82),pg_temp.cid(21),pg_temp.cid(80),'fixture/source2.webp',
  'fixture/preview2.webp','image/webp','sent','ready','Legacy paid',now(),10);
INSERT INTO public.character_media_reservations(
  id,media_asset_id,conversation_id,client_id,operator_id,reserved_by_user_id,
  previous_asset_status,state,expires_at,ended_at,intended_access_mode)
SELECT pg_temp.cid(82+n),pg_temp.cid(80+n),pg_temp.cid(31),pg_temp.cid(1),pg_temp.cid(13),
  pg_temp.cid(3),'available','consumed',now()+interval '5 minutes',now(),
  CASE WHEN n=1 THEN 'locked' ELSE 'standard' END
FROM generate_series(1,2) n;
INSERT INTO public.messages(id,conversation_id,sender_type,sender_id,operator_id,content)
SELECT pg_temp.cid(84+n),pg_temp.cid(31),'operator',pg_temp.cid(3),pg_temp.cid(13),'[image]'
FROM generate_series(1,2) n;
INSERT INTO public.message_attachments(id,message_id,media_asset_id,reservation_id,kind,access_mode,view_mode,price_credits_snapshot)
VALUES (pg_temp.cid(87),pg_temp.cid(85),pg_temp.cid(81),pg_temp.cid(83),'image','locked','permanent',10),
       (pg_temp.cid(88),pg_temp.cid(86),pg_temp.cid(82),pg_temp.cid(84),'image','standard','paid_open',10);
COMMIT;
