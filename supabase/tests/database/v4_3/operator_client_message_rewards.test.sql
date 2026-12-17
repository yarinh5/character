BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(34);

INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT id, 'authenticated', 'authenticated', email, 'x', now(), '{}', '{}', now(), now()
FROM (VALUES
  ('00000000-0000-4000-8000-0000000c2101'::uuid, 'client-point-customer@example.invalid'),
  ('00000000-0000-4000-8000-0000000c2102'::uuid, 'client-point-first@example.invalid'),
  ('00000000-0000-4000-8000-0000000c2103'::uuid, 'client-point-second@example.invalid'),
  ('00000000-0000-4000-8000-0000000c2104'::uuid, 'client-point-admin@example.invalid'),
  ('00000000-0000-4000-8000-0000000c2105'::uuid, 'client-point-second-giver@example.invalid'),
  ('00000000-0000-4000-8000-0000000c2106'::uuid, 'client-point-zero-giver@example.invalid')
) fixture(id, email);

INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-4000-8000-0000000c2102', 'operator'),
  ('00000000-0000-4000-8000-0000000c2103', 'operator'),
  ('00000000-0000-4000-8000-0000000c2104', 'admin');

INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at) VALUES
  ('00000000-0000-4000-8000-0000000c2112', '00000000-0000-4000-8000-0000000c2102', 'Point fixture A', true, 'available', 'online', now()),
  ('00000000-0000-4000-8000-0000000c2113', '00000000-0000-4000-8000-0000000c2103', 'Point fixture B', true, 'available', 'online', now());

INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES ('00000000-0000-4000-8000-0000000c2120', 'Point fixture Character', true, true, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id) VALUES
  ('00000000-0000-4000-8000-0000000c2120', '00000000-0000-4000-8000-0000000c2112'),
  ('00000000-0000-4000-8000-0000000c2120', '00000000-0000-4000-8000-0000000c2113');
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES ('00000000-0000-4000-8000-0000000c2130', '00000000-0000-4000-8000-0000000c2101', '00000000-0000-4000-8000-0000000c2120', 'open');
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
VALUES ('00000000-0000-4000-8000-0000000c2101', 40, 41, 1),
       ('00000000-0000-4000-8000-0000000c2105', 10, 10, 0),
       ('00000000-0000-4000-8000-0000000c2106', 20, 20, 0)
ON CONFLICT (user_id) DO UPDATE SET balance = EXCLUDED.balance, lifetime_earned = EXCLUDED.lifetime_earned,
  lifetime_spent = EXCLUDED.lifetime_spent;

CREATE FUNCTION pg_temp.earned(_operator_id uuid, _type text)
RETURNS numeric LANGUAGE sql AS $$
  SELECT coalesce(sum(amount), 0) FROM public.operator_point_transactions
  WHERE operator_id = _operator_id AND event_type = _type
$$;

INSERT INTO public.messages (id, conversation_id, sender_type, sender_id, content, created_at) VALUES
  ('00000000-0000-4000-8000-0000000c2141', '00000000-0000-4000-8000-0000000c2130', 'client', '00000000-0000-4000-8000-0000000c2101', 'Waiting message one', clock_timestamp()),
  ('00000000-0000-4000-8000-0000000c2142', '00000000-0000-4000-8000-0000000c2130', 'client', '00000000-0000-4000-8000-0000000c2101', 'Waiting message two', clock_timestamp()),
  ('00000000-0000-4000-8000-0000000c2143', '00000000-0000-4000-8000-0000000c2130', 'client', '00000000-0000-4000-8000-0000000c2101', 'Waiting message three', clock_timestamp());

-- Model pre-cutover receipts and one older, already settled inbound award.
INSERT INTO private.client_text_send_receipts (request_id, message_id, credits_enabled, price_credits) VALUES
  ('00000000-0000-4000-8000-0000000c2145', '00000000-0000-4000-8000-0000000c2141', true, 1),
  ('00000000-0000-4000-8000-0000000c2146', '00000000-0000-4000-8000-0000000c2142', true, 0);
INSERT INTO public.credit_transactions (user_id, amount, balance_after, type, reason, message_id, metadata)
VALUES ('00000000-0000-4000-8000-0000000c2101', -1, 40, 'message_spend', 'Client text message',
        '00000000-0000-4000-8000-0000000c2141', '{"price_version":"wp07-v2"}');
INSERT INTO public.operator_point_wallets (operator_id, balance, lifetime_earned)
VALUES ('00000000-0000-4000-8000-0000000c2112', 1, 1);
INSERT INTO public.operator_point_transactions
  (operator_id, amount, balance_after, event_type, source_client_message_id, reason, created_at)
VALUES ('00000000-0000-4000-8000-0000000c2112', 1, 1, 'client_message_reward',
        '00000000-0000-4000-8000-0000000c2140', 'Historical inbound', now() - interval '1 month');

SELECT results_eq(
  $$ SELECT c.needs_handling, c.pending_since = first_request.created_at, item.status::text,
            item.last_client_message_id, progress.eligible_message_count
     FROM public.conversations c
     JOIN public.messages first_request ON first_request.conversation_id = c.id
     JOIN public.conversation_work_items item ON item.conversation_id = c.id
     JOIN public.client_level_progress progress ON progress.client_id = c.client_id
     WHERE first_request.id = '00000000-0000-4000-8000-0000000c2141' $$,
  $$ VALUES (true, true, 'new'::text, '00000000-0000-4000-8000-0000000c2143'::uuid, 3) $$,
  'Three waiting requests retain NEW, the first wait time, latest message and level progress');
SELECT is(pg_temp.earned('00000000-0000-4000-8000-0000000c2112', 'client_message_reward'), 1::numeric,
  'An unclaimed conversation leaves the one historical inbound point unchanged');

SELECT set_config('clientpoints.work_item', id::text, true) FROM public.conversation_work_items
WHERE conversation_id = '00000000-0000-4000-8000-0000000c2130' AND status = 'new';
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2102"}';
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT lives_ok($$ SELECT set_config('clientpoints.first_claim', public.claim_new_conversation(
  current_setting('clientpoints.work_item')::uuid)::text, true) $$, 'First operator claims through the real RPC');
RESET ROLE;
SET CONSTRAINTS ALL IMMEDIATE;
SELECT is(pg_temp.earned('00000000-0000-4000-8000-0000000c2112', 'client_message_reward'), 1::numeric,
  'Claiming previously waiting messages awards nothing new');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2101"}';
SET LOCAL request.headers = '{}';
SELECT results_eq(
  $$ SELECT (receipt#>>'{message,id}')::uuid, receipt->'credits_enabled', receipt->'price_credits', receipt->'balance'
     FROM public.send_client_message('00000000-0000-4000-8000-0000000c2130', 'Waiting message one',
       '00000000-0000-4000-8000-0000000c2145') AS replay(receipt) $$,
  $$ VALUES ('00000000-0000-4000-8000-0000000c2141'::uuid, 'true'::jsonb, '1'::jsonb, '40'::jsonb) $$,
  'A legacy one-credit key replays its original message and terms without a new charge');
SELECT results_eq(
  $$ SELECT (receipt#>>'{message,id}')::uuid, receipt->'credits_enabled', receipt->'price_credits', receipt->'balance'
     FROM public.send_client_message('00000000-0000-4000-8000-0000000c2130', 'Waiting message two',
       '00000000-0000-4000-8000-0000000c2146') AS replay(receipt) $$,
  $$ VALUES ('00000000-0000-4000-8000-0000000c2142'::uuid, 'true'::jsonb, '0'::jsonb, '40'::jsonb) $$,
  'A legacy zero-price receipt remains free on replay');
SELECT is((public.send_client_message('00000000-0000-4000-8000-0000000c2130', 'New client text',
  '00000000-0000-4000-8000-0000000c2151')->>'price_credits')::integer, 10, 'Real client text is charged ten credits');
SELECT lives_ok($$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000c2130', 'New client text',
  '00000000-0000-4000-8000-0000000c2151') $$, 'The same message receipt can be replayed');
SELECT is((public.send_client_message('00000000-0000-4000-8000-0000000c2130', 'Second held text',
  '00000000-0000-4000-8000-0000000c2154')->>'balance')::integer, 20, 'Two new sends and one retry cost twenty total');
RESET ROLE;
SELECT is(pg_temp.earned('00000000-0000-4000-8000-0000000c2112', 'client_message_reward'), 1::numeric,
  'New messages and replays during handling do not change historical points');
SELECT results_eq(
  $$ SELECT c.needs_handling, c.pending_since = m.created_at, progress.eligible_message_count
     FROM public.conversations c JOIN public.messages m ON m.conversation_id = c.id
     JOIN public.client_level_progress progress ON progress.client_id = c.client_id
     WHERE m.id = '00000000-0000-4000-8000-0000000c2141' $$,
  $$ VALUES (true, true, 5) $$, 'Held sends preserve the first pending time and count only new level activity');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2102"}';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT lives_ok($$ SELECT public.send_operator_message('00000000-0000-4000-8000-0000000c2130', 'Staff response',
  (current_setting('clientpoints.first_claim')::jsonb->>'cycle_id')::uuid,
  '00000000-0000-4000-8000-0000000c2152') $$, 'The first operator can send the existing qualifying reply');
SELECT lives_ok($$ SELECT public.send_operator_message('00000000-0000-4000-8000-0000000c2130', 'Staff response',
  (current_setting('clientpoints.first_claim')::jsonb->>'cycle_id')::uuid,
  '00000000-0000-4000-8000-0000000c2152') $$, 'The same reply can be retried');
SELECT throws_ok($$ SELECT public.send_operator_message('00000000-0000-4000-8000-0000000c2130', 'Changed response',
  (current_setting('clientpoints.first_claim')::jsonb->>'cycle_id')::uuid,
  '00000000-0000-4000-8000-0000000c2152') $$,
  'P0001', 'operator_text_send_idempotency_conflict', 'Conflicting replay cannot score another reply');
RESET ROLE;
SELECT is(pg_temp.earned('00000000-0000-4000-8000-0000000c2112', 'response_reward'), 1::numeric,
  'The separate reply point remains in force');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2104"}';
SET LOCAL request.headers = '{}';
SELECT lives_ok($$ SELECT public.admin_reassign_conversation('00000000-0000-4000-8000-0000000c2130',
  '00000000-0000-4000-8000-0000000c2113', 'Synthetic operator transfer') $$, 'Admin transfers through the real RPC');
RESET ROLE;
SELECT is(pg_temp.earned('00000000-0000-4000-8000-0000000c2113', 'client_message_reward'), 0::numeric,
  'Transfer does not award the same or already answered messages again');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2101"}';
SELECT lives_ok($$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000c2130', 'After transfer',
  '00000000-0000-4000-8000-0000000c2153') $$, 'The client can send after transfer');
RESET ROLE;
SELECT results_eq(
  $$ SELECT operator_id, balance FROM public.operator_point_wallets
     WHERE operator_id IN ('00000000-0000-4000-8000-0000000c2112', '00000000-0000-4000-8000-0000000c2113')
     ORDER BY operator_id $$,
  $$ VALUES ('00000000-0000-4000-8000-0000000c2112'::uuid, 2::numeric) $$,
  'After transfer only the historical point and one reply remain; no new owner wallet is funded');

-- Gift eligibility is global, not limited to this character's assignments.
UPDATE public.operators SET presence_status = 'offline'
WHERE presence_status = 'online' AND id <> '00000000-0000-4000-8000-0000000c2112';
INSERT INTO public.system_settings (key, value) VALUES ('stickers_enabled', 'true')
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
INSERT INTO public.sticker_collections (id, slug, name, is_active)
VALUES ('00000000-0000-4000-8000-0000000c2161', 'client-point-gifts', 'Point fixture Gift', true);
INSERT INTO public.stickers (id, collection_id, slug, name, object_path, width, height, byte_size,
  ingest_status, price_credits, is_active, is_gift, processed_at)
VALUES ('00000000-0000-4000-8000-0000000c2162', '00000000-0000-4000-8000-0000000c2161', 'client-point-gift',
  'Point fixture Gift', 'collections/00000000-0000-4000-8000-0000000c2161/stickers/00000000-0000-4000-8000-0000000c2162/render.webp',
  64, 64, 1024, 'ready', 10, true, true, clock_timestamp());

SET CONSTRAINTS ALL DEFERRED;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2101"}';
SELECT is((public.send_client_sticker_message('00000000-0000-4000-8000-0000000c2130',
  '00000000-0000-4000-8000-0000000c2162', '00000000-0000-4000-8000-0000000c2163', 10)->>'balance')::integer,
  0, 'After three ten-credit texts a Gift still charges only its catalog price');
SELECT lives_ok($$ SELECT public.send_client_sticker_message('00000000-0000-4000-8000-0000000c2130',
  '00000000-0000-4000-8000-0000000c2162', '00000000-0000-4000-8000-0000000c2163', 10) $$,
  'A Gift receipt can still be replayed');
RESET ROLE;
SELECT is_empty(
  $$ SELECT message_id FROM private.pending_client_message_points WHERE writer_xid = pg_current_xact_id() $$,
  'No pending inbound recipient is queued alongside the Gift pool');
SET CONSTRAINTS ALL IMMEDIATE;
SELECT is(pg_temp.earned('00000000-0000-4000-8000-0000000c2113', 'client_message_reward'), 0::numeric,
  'The cycle owner earns no incoming point from the Gift or replay');
CREATE TEMP VIEW gift_credits AS
SELECT attempt.idempotency_key, tx.operator_id, tx.amount,
  sum(tx.amount) OVER (PARTITION BY attempt.idempotency_key) AS total
FROM private.sticker_send_attempts attempt
JOIN private.gift_reward_events event ON event.sticker_send_attempt_id = attempt.id
JOIN public.operator_point_transactions tx ON tx.gift_reward_event_id = event.id
WHERE attempt.sticker_id = '00000000-0000-4000-8000-0000000c2162'
  AND tx.event_type = 'gift_pool';
SELECT results_eq(
  $$ SELECT operator_id, amount, total FROM pg_temp.gift_credits
     WHERE idempotency_key = '00000000-0000-4000-8000-0000000c2163' ORDER BY operator_id $$,
  $$ VALUES ('00000000-0000-4000-8000-0000000c2112'::uuid, 1::numeric, 1::numeric) $$,
  'After replay the sole eligible operator has exactly one Gift credit for the full one-point pool');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2104"}';
SELECT lives_ok($$ SELECT public.admin_reassign_conversation('00000000-0000-4000-8000-0000000c2130',
  '00000000-0000-4000-8000-0000000c2112', 'Transfer before reply') $$,
  'The pending messages can be transferred before a reply');
RESET ROLE;
SELECT is(pg_temp.earned('00000000-0000-4000-8000-0000000c2112', 'client_message_reward'), 1::numeric,
  'Taking the unanswered messages back leaves only the historical point');

-- A separate sender and conversation keep this Gift outside the first sender's cooldown.
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES ('00000000-0000-4000-8000-0000000c2131', '00000000-0000-4000-8000-0000000c2105', '00000000-0000-4000-8000-0000000c2120', 'open');
UPDATE public.operators SET presence_status = 'online', last_seen_at = clock_timestamp()
WHERE id IN ('00000000-0000-4000-8000-0000000c2112', '00000000-0000-4000-8000-0000000c2113');

SET CONSTRAINTS ALL DEFERRED;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2105"}';
SELECT is((public.send_client_sticker_message('00000000-0000-4000-8000-0000000c2131',
  '00000000-0000-4000-8000-0000000c2162', '00000000-0000-4000-8000-0000000c2164', 10)->>'balance')::integer,
  0, 'The second Gift charges its catalog price once');
SELECT is((public.send_client_sticker_message('00000000-0000-4000-8000-0000000c2131',
  '00000000-0000-4000-8000-0000000c2162', '00000000-0000-4000-8000-0000000c2164', 10)->>'balance')::integer,
  0, 'Replaying the second Gift returns the same balance');
RESET ROLE;
SET CONSTRAINTS ALL IMMEDIATE;
SELECT results_eq(
  $$ SELECT operator_id, amount, total FROM pg_temp.gift_credits
     WHERE idempotency_key = '00000000-0000-4000-8000-0000000c2164' ORDER BY operator_id $$,
  $$ VALUES ('00000000-0000-4000-8000-0000000c2112'::uuid, 0.5::numeric, 1::numeric),
            ('00000000-0000-4000-8000-0000000c2113'::uuid, 0.5::numeric, 1::numeric) $$,
  'After replay both eligible operators have exactly one half-point Gift credit each, totaling one point');

-- The fresh sender can afford two sends; only the first may spend credits.
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES ('00000000-0000-4000-8000-0000000c2132', '00000000-0000-4000-8000-0000000c2106', '00000000-0000-4000-8000-0000000c2120', 'open');
UPDATE public.operators SET presence_status = 'offline' WHERE presence_status = 'online';

SET CONSTRAINTS ALL DEFERRED;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000c2106"}';
SELECT set_config('clientpoints.zero_gift', public.send_client_sticker_message('00000000-0000-4000-8000-0000000c2132',
  '00000000-0000-4000-8000-0000000c2162', '00000000-0000-4000-8000-0000000c2165', 10)::text, true);
SELECT ok(
  (first_send->>'already_sent')::boolean = false AND (retry->>'already_sent')::boolean = true
    AND first_send->'message'->>'id' = retry->'message'->>'id'
    AND (first_send->>'balance')::integer = 10 AND (retry->>'balance')::integer = 10,
  'With no eligible operators the retry returns the original Gift message and charged balance')
FROM public.send_client_sticker_message('00000000-0000-4000-8000-0000000c2132',
  '00000000-0000-4000-8000-0000000c2162', '00000000-0000-4000-8000-0000000c2165', 10) AS replay(retry)
CROSS JOIN (SELECT current_setting('clientpoints.zero_gift')::jsonb) AS original(first_send);
RESET ROLE;
SET CONSTRAINTS ALL IMMEDIATE;

SELECT results_eq(
  $$ SELECT m.id = (current_setting('clientpoints.zero_gift')::jsonb->'message'->>'id')::uuid,
            debit.user_id = m.sender_id, debit.type::text, debit.amount, wallet.balance
     FROM public.messages m
     LEFT JOIN public.credit_transactions debit ON debit.message_id = m.id
     JOIN public.credit_wallets wallet ON wallet.user_id = m.sender_id
     WHERE m.conversation_id = '00000000-0000-4000-8000-0000000c2132' AND m.sender_type = 'client' $$,
  $$ VALUES (true, true, 'sticker_spend'::text, -10, 10) $$,
  'After retry the zero-worker conversation has one client message, one exact debit and ten credits left');
SELECT results_eq(
  $$ SELECT event.eligible_operator_count, event.reward_pool_points, event.distributed_points, event.unallocated_points,
            (SELECT count(*) FROM private.gift_reward_allocations WHERE gift_reward_event_id = event.id),
            (SELECT count(*) FROM public.operator_point_transactions WHERE gift_reward_event_id = event.id)
     FROM private.sticker_send_attempts attempt
     LEFT JOIN private.gift_reward_events event ON event.sticker_send_attempt_id = attempt.id
     WHERE attempt.conversation_id = '00000000-0000-4000-8000-0000000c2132' $$,
  $$ VALUES (0, 1::numeric, 0::numeric, 1::numeric, 0::bigint, 0::bigint) $$,
  'After retry one Gift attempt and pool remain: the full point is unallocated and no Gift rewards exist');

SELECT results_eq(
  $$ SELECT operator_id, source_client_message_id, amount, balance_after, reason
     FROM public.operator_point_transactions WHERE event_type = 'client_message_reward'
       AND operator_id IN ('00000000-0000-4000-8000-0000000c2112', '00000000-0000-4000-8000-0000000c2113') $$,
  $$ VALUES ('00000000-0000-4000-8000-0000000c2112'::uuid, '00000000-0000-4000-8000-0000000c2140'::uuid,
            1::numeric, 1::numeric, 'Historical inbound'::text) $$,
  'No extra inbound transactions after settlement; the original transaction remains intact');
SELECT results_eq(
  $$ SELECT tx.amount, tx.balance_after, tx.metadata->>'price_version', w.balance, w.lifetime_spent
     FROM public.credit_transactions tx JOIN public.credit_wallets w USING (user_id)
     WHERE tx.message_id = '00000000-0000-4000-8000-0000000c2141' $$,
  $$ VALUES (-1, 40, 'wp07-v2'::text, 0, 41) $$,
  'The historical one-credit debit survives; only the three new texts and one Gift spend another forty');

SELECT * FROM finish();
ROLLBACK;
