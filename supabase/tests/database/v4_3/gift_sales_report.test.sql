BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SET LOCAL TIME ZONE 'UTC';
SELECT no_plan();

CREATE FUNCTION pg_temp.fixture(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT ('a7060000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid
$$;

-- 1..5 clients, 6 and 7 workers, 8 admin. Only synthetic users in this transaction.
INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_user_meta_data)
SELECT pg_temp.fixture(n), 'authenticated', 'authenticated', 'gift-sale-' || n || '@example.invalid',
       now(), jsonb_build_object('display_name', 'Customer ' || n)
FROM generate_series(1,8) n;
INSERT INTO public.user_roles (user_id, role) VALUES
  (pg_temp.fixture(6), 'operator'), (pg_temp.fixture(7), 'operator'), (pg_temp.fixture(8), 'admin');
UPDATE public.operators SET presence_status = 'offline' WHERE presence_status = 'online';
INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at)
SELECT pg_temp.fixture(10+n), pg_temp.fixture(n), 'Worker ' || n, true, 'available', 'online', clock_timestamp()
FROM generate_series(6,7) n;
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES (pg_temp.fixture(20), 'Sales fixture', true, true, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES (pg_temp.fixture(20), pg_temp.fixture(16)), (pg_temp.fixture(20), pg_temp.fixture(17));
INSERT INTO public.conversations (id, character_id, client_id, status)
SELECT pg_temp.fixture(30+n), pg_temp.fixture(20), pg_temp.fixture(n), 'open'
FROM generate_series(1,5) n;
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned)
SELECT pg_temp.fixture(n), 100, 100 FROM generate_series(1,5) n
ON CONFLICT (user_id) DO UPDATE SET balance = 100, lifetime_earned = 100;
INSERT INTO public.messages (conversation_id, sender_type, sender_id, content, created_at)
SELECT pg_temp.fixture(30+n), 'client', pg_temp.fixture(n), 'Waiting', clock_timestamp()
FROM generate_series(1,5) n;

INSERT INTO public.system_settings (key, value) VALUES ('stickers_enabled', 'true')
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
-- Even older Gifts originally grouped under another character are universal.
INSERT INTO public.characters(id,name,is_active,is_visible,availability_status)
VALUES (pg_temp.fixture(21), 'Other character', true, true, 'available');
INSERT INTO public.sticker_collections (id, slug, name, is_active, character_id)
VALUES (pg_temp.fixture(40), 'sales-test', 'Gifts', true, pg_temp.fixture(21));
INSERT INTO public.stickers (id, collection_id, slug, name, object_path, width, height, byte_size,
  ingest_status, price_credits, is_active, is_gift, processed_at)
SELECT pg_temp.fixture(n), pg_temp.fixture(40), lower(label), label,
       'collections/' || pg_temp.fixture(40) || '/stickers/' || pg_temp.fixture(n) || '/render.webp',
       64, 64, 1024, 'ready', price, true, true, clock_timestamp()
FROM (VALUES (41, 'Rose', 20), (42, 'Heart', 40)) gift(n,label,price);

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.role = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(8)::text, true);
SELECT public.admin_reassign_conversation(pg_temp.fixture(30+n), pg_temp.fixture(16), 'Initial worker')
FROM generate_series(1,3) n;
SELECT public.admin_take_conversation(pg_temp.fixture(35));
RESET ROLE;

-- A paid offer by A; B takes responsibility before the customer pays.
INSERT INTO public.media_tags (id, character_id, name, is_default)
VALUES (pg_temp.fixture(51), pg_temp.fixture(20), 'Sales images', true);
INSERT INTO public.character_media_assets (id, character_id, media_tag_id, source_path, preview_path,
  content_type, status, ingest_status, display_name, preview_generated_at)
VALUES (pg_temp.fixture(52), pg_temp.fixture(20), pg_temp.fixture(51), 'assets/sales/source.webp',
        'assets/sales/preview.webp', 'image/webp', 'available', 'ready', 'Offer', clock_timestamp());
INSERT INTO public.character_media_asset_characters (media_asset_id, character_id)
VALUES (pg_temp.fixture(52), pg_temp.fixture(20));
INSERT INTO public.character_media_asset_tags (media_asset_id, media_tag_id)
VALUES (pg_temp.fixture(52), pg_temp.fixture(51));
SELECT set_config('sales.cycle', id::text, true) FROM public.conversation_handling_cycles
WHERE conversation_id = pg_temp.fixture(31) AND operator_id = pg_temp.fixture(16) AND ended_at IS NULL;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(6)::text, true);
DO $$
DECLARE
  lease jsonb := public.acquire_operator_work_window();
  reservation jsonb;
  offer jsonb;
BEGIN
  IF (lease->>'acquired')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'fixture_window_required'; END IF;
  PERFORM set_config('request.headers',
    jsonb_build_object('x-operator-window', lease->>'window_token')::text, true);
  IF (SELECT count(*) FROM public.get_conversation_gifts(pg_temp.fixture(31))) <> 2
    THEN RAISE EXCEPTION 'missing_global_unlock_gifts'; END IF;
  reservation := public.reserve_character_media_for_delivery(pg_temp.fixture(31), pg_temp.fixture(52), 'standard');
  offer := public.send_operator_gift_media_message((reservation->>'reservation_id')::uuid,
    pg_temp.fixture(41), NULL, current_setting('sales.cycle')::uuid);
  PERFORM set_config('sales.attachment', offer#>>'{attachment,id}', true);
END;
$$;
SELECT is(public.release_operator_work_window(), true, 'The worker sent the offer in the acquired window');
SELECT is((SELECT presence_status FROM public.operators WHERE id = pg_temp.fixture(16)), 'offline',
  'Window release stops participation; a new login is needed before payment');
SELECT set_config('request.headers', jsonb_build_object('x-operator-window',
  public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT is(public.operator_heartbeat()->>'presence_status', 'online', 'A rejoins before the pool snapshot');
SET LOCAL request.headers = '{}';
RESET ROLE;

CREATE FUNCTION pg_temp.sales(worker integer)
RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.get_operator_gift_sales(pg_temp.fixture(worker))
$$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(8)::text, true);
SELECT public.admin_reassign_conversation(pg_temp.fixture(31), pg_temp.fixture(17), 'Before payment');
SELECT is(pg_temp.sales(16), '[]'::jsonb, 'An offer alone is not a sale');
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(1)::text, true);
SELECT throws_ok($$ SELECT pg_temp.sales(16) $$, '42501', 'gift_sales_access_denied', 'No client reads');
SELECT throws_ok($$ SELECT public.get_my_gift_alerts(now()) $$, '42501', 'gift_sales_access_denied', 'No client alerts');
SELECT is((SELECT count(*) FROM public.get_conversation_stickers(pg_temp.fixture(31)) WHERE scope='global'), 2::bigint,
  'Only paid Gifts in this catalog, both global');
SELECT throws_ok($$ SELECT public.purchase_attachment_gift(current_setting('sales.attachment')::uuid, pg_temp.fixture(42), pg_temp.fixture(61)) $$,
  'P0001', 'gift_does_not_unlock_attachment', 'No sale for a rejected purchase');
SELECT throws_ok($$ SELECT public.purchase_attachment_gift(current_setting('sales.attachment')::uuid, pg_temp.fixture(41), pg_temp.fixture(61), 19) $$,
  'PT409', 'price_changed', 'A different gift price cannot create a sale');
RESET ROLE;
SELECT is((SELECT balance FROM public.credit_wallets WHERE user_id=pg_temp.fixture(1)),100,'Rejected gift does not debit');
SELECT is((SELECT count(*) FROM public.credit_transactions WHERE message_attachment_id=current_setting('sales.attachment')::uuid),0::bigint,'No partial gift transaction');
SET LOCAL ROLE authenticated;
SELECT is((public.purchase_attachment_gift(current_setting('sales.attachment')::uuid, pg_temp.fixture(41), pg_temp.fixture(61), 20)->>'balance')::int,
  80, 'The original 20-credit offer is paid once');
SELECT is((public.purchase_attachment_gift(current_setting('sales.attachment')::uuid, pg_temp.fixture(41), pg_temp.fixture(61), 19)->>'already_purchased')::boolean,
  true, 'Replaying the receipt does not create another sale');
SELECT is((public.send_client_sticker_message(pg_temp.fixture(31), pg_temp.fixture(42), pg_temp.fixture(62), 40)->>'balance')::int,
  40, 'The same customer buys an ordinary Gift while B is responsible');
RESET ROLE;
UPDATE public.stickers SET price_credits = 30 WHERE id = pg_temp.fixture(41);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(2)::text, true);
SELECT is((public.send_client_sticker_message(pg_temp.fixture(32), pg_temp.fixture(41), pg_temp.fixture(63), 30)->>'balance')::int,
  70, 'A second Rose costs 30');
SELECT is((public.send_client_sticker_message(pg_temp.fixture(32), pg_temp.fixture(41), pg_temp.fixture(63), 30)->>'already_sent')::boolean,
  true, 'Ordinary Gift replay is idempotent');
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(3)::text, true);
SELECT public.send_client_sticker_message(pg_temp.fixture(33), pg_temp.fixture(42), pg_temp.fixture(64), 40);
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(4)::text, true);
SELECT public.send_client_sticker_message(pg_temp.fixture(34), pg_temp.fixture(42), pg_temp.fixture(65), 40);
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(5)::text, true);
SELECT public.send_client_sticker_message(pg_temp.fixture(35), pg_temp.fixture(42), pg_temp.fixture(66), 40);
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(8)::text, true);
SELECT public.admin_reassign_conversation(pg_temp.fixture(31), pg_temp.fixture(16), 'After payment');
SELECT public.admin_reassign_conversation(pg_temp.fixture(34), pg_temp.fixture(17), 'No retroactive sale');
RESET ROLE;

SELECT results_eq(
  $$ SELECT count(*), count(sale_operator_id), sum(reward_pool_points), sum(distributed_points)
     FROM private.gift_reward_events e
     LEFT JOIN private.sticker_send_attempts s ON s.id = e.sticker_send_attempt_id
     LEFT JOIN public.gift_attachment_purchases p ON p.id = e.purchase_id
     WHERE coalesce(s.conversation_id, p.conversation_id) BETWEEN pg_temp.fixture(31) AND pg_temp.fixture(35) $$,
  $$ VALUES (6::bigint, 0::bigint, 21::numeric, 21::numeric) $$,
  'Six real purchases share 10%; new purchases have no exclusive attribution');
SELECT results_eq(
  $$ SELECT operator_id, sum(amount) FROM public.operator_point_transactions
     WHERE operator_id IN (pg_temp.fixture(16), pg_temp.fixture(17)) AND event_type = 'gift_pool'
     GROUP BY operator_id ORDER BY operator_id $$,
  $$ VALUES (pg_temp.fixture(16), 10.5::numeric), (pg_temp.fixture(17), 10.5::numeric) $$,
  'A and B share the pool equally regardless of seller');
SELECT throws_ok($$ UPDATE private.gift_reward_events SET sale_operator_id = pg_temp.fixture(17)
                     WHERE sale_operator_id IS NULL $$,
  'P0001', 'gift_sale_attribution_immutable', 'Later edits cannot reassign a sale');
SELECT function_privs_are('public', 'get_operator_gift_sales', ARRAY['uuid'], 'anon',
  ARRAY[]::text[], 'Anonymous users cannot run the report');

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(6)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT throws_ok($$ SELECT pg_temp.sales(17) $$, '42501', 'gift_sales_access_denied', 'A cannot read B');
SELECT throws_ok($$ SELECT * FROM private.gift_reward_events $$, '42501', NULL, 'No direct worker access to attribution');
SELECT throws_ok($$ SELECT * FROM private.operator_gift_receipts $$, '42501', NULL, 'Cannot bypass receipt projection');
SELECT results_eq(
  $$ SELECT g->>'gift_name', (g->>'quantity')::int, (g->>'value_credits')::int,
            g->'customer_names', g - ARRAY['gift_id','gift_name','quantity','value_credits','customer_names']
     FROM jsonb_array_elements(pg_temp.sales(16)) g ORDER BY 1 $$,
  $$ VALUES ('Heart'::text, 4, 160, '["Customer 1","Customer 3","Customer 4","Customer 5"]'::jsonb, '{}'::jsonb),
            ('Rose', 2, 50, '["Customer 1","Customer 2"]'::jsonb, '{}'::jsonb) $$,
  'A sees the buyers and every participating purchase exactly once');
SELECT results_eq(
  $$ SELECT count(distinct g->>'id'), sum((g->>'points')::numeric), count(g->>'customer_name'),
    bool_and((g - ARRAY['id','gift_id','gift_name','customer_name','points']) = '{}'::jsonb)
    FROM jsonb_array_elements(public.get_my_gift_alerts(now())) g $$,
  $$ VALUES (6::bigint,10.5::numeric,6::bigint,true) $$,
  'Only own six allocations are returned, with exact points, buyer and sticker only');
SELECT is(public.get_my_gift_alerts(clock_timestamp()), '[]'::jsonb,'No replay after the last allocation');
SELECT is(public.release_operator_work_window(),true,'A exits');
SELECT throws_ok($$ SELECT pg_temp.sales(16) $$, '42501', 'operator_work_window_required', 'A lost work window cannot read payers');
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(7)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT is(pg_temp.sales(17)->0->>'value_credits', '160', 'B also receives all four Hearts, including without responsibility');
SELECT is(pg_temp.sales(17)->1->>'quantity','2','B also receives the unlock after transfer and both Roses');
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(8)::text, true);
SELECT is((SELECT g->'customer_names' FROM jsonb_array_elements(pg_temp.sales(16)) g WHERE g->>'gift_name' = 'Rose'),
  '["Customer 1","Customer 2"]'::jsonb, 'Admin may see paying customers by Gift');
RESET ROLE;
UPDATE public.stickers SET name = 'Renamed', price_credits = 100, is_active = false WHERE id = pg_temp.fixture(41);
DELETE FROM public.character_operator_assignments WHERE operator_id = pg_temp.fixture(16);
UPDATE public.profiles SET deleted_at = clock_timestamp() WHERE user_id = pg_temp.fixture(1);
UPDATE public.profiles SET display_name = 'hidden@example.invalid' WHERE user_id = pg_temp.fixture(3);
SET LOCAL ROLE authenticated;
SELECT results_eq(
  $$ SELECT g->>'gift_name', g->'customer_names', (g->>'value_credits')::int,
            g - ARRAY['gift_id','gift_name','quantity','value_credits','customer_names']
     FROM jsonb_array_elements(pg_temp.sales(16)) g ORDER BY 1 $$,
  $$ VALUES ('Heart'::text, '["Customer 4","Customer 5"]'::jsonb, 160, '{}'::jsonb), ('Rose', '["Customer 2"]', 50, '{}') $$,
  'No deleted names, contacts or extra admin fields; catalog edits do not change sales');
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(6)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT results_eq(
  $$ SELECT sum((g->>'quantity')::int), sum((g->>'value_credits')::int), bool_and(g->'customer_names' IS NOT NULL)
     FROM jsonb_array_elements(pg_temp.sales(16)) g $$,
  $$ VALUES (6::bigint, 210::bigint, true) $$, 'Loss of conversation assignment does not remove authorized allocation history');
RESET ROLE;
UPDATE public.operators SET is_active = false WHERE id = pg_temp.fixture(16);
SET LOCAL ROLE authenticated;
SELECT throws_ok($$ SELECT pg_temp.sales(16) $$, '42501', 'gift_sales_access_denied', 'Revoked workers lose access');
RESET ROLE;

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claim.role = 'service_role';
SELECT status FROM public.begin_restore_recovery_for_server(
  'a7060000-0000-4000-8000-000000000091', 'gift-sales-recovery', 'fixture-authority',
  'fixture-snapshot', now(), 'a7060000-0000-4000-8000-000000000008', repeat('a', 64));
RESET ROLE;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.role = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.fixture(8)::text, true);
SELECT throws_ok($$ SELECT pg_temp.sales(16) $$, '42501', 'system_recovery_blocked',
  'Even admin cannot read paying names while business access is blocked');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
