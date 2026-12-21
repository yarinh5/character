BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(42);

CREATE FUNCTION pg_temp.cid(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT ('ac151220-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid
$$;
INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
                        raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT pg_temp.cid(n), 'authenticated', 'authenticated', 'ac15-charge-' || n || '@example.invalid',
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
VALUES (pg_temp.cid(1), 50, 50)
ON CONFLICT (user_id) DO UPDATE SET balance = 50, lifetime_earned = 50, lifetime_spent = 0;

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(1)::text, true);
SET LOCAL request.method = 'POST';
SET LOCAL request.headers = '{"x-client-info":"character-web/m250"}';
SELECT throws_ok($$SELECT public.send_client_message(pg_temp.cid(31),'old tab',pg_temp.cid(41),10)$$,
  'PT409','client_update_required','Stale actor cannot write through a definer even before the pre-request hook reloads');
SET LOCAL request.headers = '{"x-client-info":"character-web/m252"}';
SELECT throws_ok($$SELECT public.send_client_message(pg_temp.cid(31),'test',pg_temp.cid(41))$$,
  'PT409','price_changed','An unquoted HTTP call cannot spend');
SELECT throws_ok($$SELECT public.send_client_message(pg_temp.cid(31),repeat('x',2000),pg_temp.cid(41),1)$$,
  'PT409','price_changed','A stale price cannot purchase a text');
SELECT is(nullif(current_setting('character.accepted_price',true),''), NULL::text,
          'A rejected quote does not survive the failed statement');
SELECT throws_ok($$SELECT public.send_client_message(pg_temp.cid(32),U&'\+01F642',pg_temp.cid(42),NULL)$$,
  'PT409','price_changed','Emoji sends require a price too');
RESET ROLE;
SELECT results_eq($$
  SELECT balance, lifetime_spent, (SELECT count(*) FROM public.messages WHERE conversation_id IN (pg_temp.cid(31),pg_temp.cid(32))),
    (SELECT count(*) FROM public.credit_transactions WHERE user_id=pg_temp.cid(1) AND type='message_spend'),
    (SELECT count(*) FROM public.operator_score_events WHERE conversation_id IN (pg_temp.cid(31),pg_temp.cid(32)))
  FROM public.credit_wallets WHERE user_id=pg_temp.cid(1)
$$, $$VALUES (50,0,0::bigint,0::bigint,0::bigint)$$,'No partial message, points or money after rejection');
SELECT private.set_planned_maintenance(true);
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.send_client_message(pg_temp.cid(31),'held',pg_temp.cid(41),10)$$,
  'PT503','planned_maintenance','Already connected actor is blocked in the writer without the HTTP hook');
RESET ROLE;
SELECT private.set_planned_maintenance(false);
SET LOCAL ROLE authenticated;
SELECT is(public.send_client_message(pg_temp.cid(31), repeat('x', 2000), pg_temp.cid(41),10)->>'balance',
          '40', 'A full-length text costs ten');
SELECT is(nullif(current_setting('character.accepted_price',true),''), NULL::text,
          'A successful quote is not left on the connection');
SELECT throws_ok($$SELECT public.send_client_message(pg_temp.cid(32),'not quoted',pg_temp.cid(49))$$,
  'PT409','price_changed','A second send cannot borrow a prior price in the same transaction');
SELECT set_config('character.accepted_price','11',true);
SELECT is(public.send_client_message(pg_temp.cid(31), repeat('x', 2000), pg_temp.cid(41),1)->>'balance',
          '40', 'A committed text receipt is not repriced');
SELECT is(current_setting('character.accepted_price',true),'11',
          'A receipt replay restores the enclosing call context');
SELECT set_config('character.accepted_price','',true);
SELECT is(public.send_client_message(pg_temp.cid(32), U&'\+01F642\+01F642', pg_temp.cid(42),10)->>'balance',
          '30', 'Multiple emoji in a separate conversation cost ten total');
SELECT throws_ok($$SELECT public.create_client_media_upload_intent(pg_temp.cid(31),'image/webp')$$,
  'PT409','price_changed','An intent without a price is blocked');
SET LOCAL request.headers = '{"x-client-info":"character-web/m252","x-character-price":"10"}';
SELECT set_config('ac15.upload', upload_id::text, true)
FROM public.create_client_media_upload_intent(pg_temp.cid(31), 'image/webp');
SET LOCAL request.method = '';
SET LOCAL request.headers = '{}';

SELECT throws_ok($$SELECT public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(13),
  'Move to B', pg_temp.cid(52))$$, 'P0001', 'admin_required', 'A client cannot initiate a transfer');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(4)::text, true);
SELECT ok(NOT has_table_privilege('authenticated','public.operator_score_events','INSERT'),
          'No authenticated role has raw score INSERT');
SELECT throws_ok($$INSERT INTO public.operator_score_events
  (operator_id, user_id, conversation_id, points, period_month)
  VALUES (pg_temp.cid(12), pg_temp.cid(2), pg_temp.cid(31), 50, current_date)$$,
  '42501', NULL, 'Even an admin cannot manufacture a response award for a worker');
SELECT is((public.admin_adjust_operator_points(pg_temp.cid(12), 2, 'Separate adjustment', pg_temp.cid(43))->>'amount')::numeric,
          2::numeric, 'The explicit admin adjustment still works');
SELECT set_config('ac15.a', public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(12),
  'Assign first', pg_temp.cid(50))->>'cycle_id', true);
SELECT set_config('ac15.other', public.admin_reassign_conversation_once(pg_temp.cid(32), pg_temp.cid(12),
  'Assign second', pg_temp.cid(51))->>'cycle_id', true);

SELECT set_config('request.jwt.claim.sub', pg_temp.cid(2)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window',
  public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT is(public.send_operator_message(pg_temp.cid(31), 'First', current_setting('ac15.a')::uuid,
  pg_temp.cid(61))->>'score_awarded', '1', 'A starts with one point');
SELECT is(public.send_operator_message(pg_temp.cid(32), 'Other', current_setting('ac15.other')::uuid,
  pg_temp.cid(62))->>'streak_position', '1', 'The other conversation has an independent quota');
SELECT is(public.send_operator_message(pg_temp.cid(31), 'Second', current_setting('ac15.a')::uuid,
  pg_temp.cid(63))->>'streak_position', '2', 'Returning to the same handling cycle continues at two');

SET LOCAL request.headers = '{}';
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(4)::text, true);
SELECT set_config('ac15.b', public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(13),
  'Move to B', pg_temp.cid(52))->>'cycle_id', true);
SELECT throws_ok($$SELECT public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(12),
  'Move to B', pg_temp.cid(52))$$, 'P0001', 'admin_transfer_idempotency_conflict',
  'A transfer receipt cannot be reused for a different target');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(3)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window',
  public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT results_eq($$
  SELECT n, (r->>'score_awarded')::integer FROM generate_series(1,3) n
  CROSS JOIN LATERAL public.send_operator_message(pg_temp.cid(31), 'B ' || n,
    current_setting('ac15.b')::uuid, pg_temp.cid(70+n)) AS reply(r) ORDER BY n
$$, $$VALUES (1,1),(2,1),(3,1)$$, 'B gets three fresh points after A already scored twice');
SET LOCAL request.headers = '{}';
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(4)::text, true);
SELECT is(public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(13),
  'Move to B', pg_temp.cid(52))->>'cycle_id', current_setting('ac15.b'), 'Immediate retry keeps B cycle');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(3)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window',
  public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT is(public.send_operator_message(pg_temp.cid(31), 'Fourth', current_setting('ac15.b')::uuid,
  pg_temp.cid(74))->>'score_awarded', '0', 'A replacement window and repeated transfer do not reset the cap');

-- Revoke access after upload intent, then retry the original claim, not a different purchase.
RESET ROLE;
UPDATE public.profiles SET status = 'blocked' WHERE user_id = pg_temp.cid(1);
SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT set_config('ac15.b_headers', current_setting('request.headers'), true) IS NOT NULL;
SET LOCAL request.headers = '{}';
SET LOCAL request.method = 'POST';
SET LOCAL request.headers = '{"x-client-info":"character-web/m252","x-character-price":"1"}';
SELECT throws_ok($$SELECT public.claim_client_media_finalize_for_server(pg_temp.cid(1),current_setting('ac15.upload')::uuid)$$,
  'PT409','price_changed','An upload cannot switch prices at claim');
SET LOCAL request.headers = '{"x-client-info":"character-web/m252","x-character-price":"10"}';
SELECT set_config('ac15.claim', claim_token::text, true) FROM public.claim_client_media_finalize_for_server(
  pg_temp.cid(1), current_setting('ac15.upload')::uuid);
SELECT throws_ok($$SELECT public.finalize_client_media_upload_for_server(pg_temp.cid(1),
  current_setting('ac15.upload')::uuid, 'image-1', 'image/webp', 1024, current_setting('ac15.claim')::uuid)$$,
  'P0001', 'client_account_inactive', 'Revocation between intent and finalize prevents a charge');
RESET ROLE;
SELECT results_eq($$
  SELECT w.balance, w.lifetime_spent, u.message_id, u.message_attachment_id,
    (SELECT count(*) FROM public.credit_transactions WHERE user_id = w.user_id AND type = 'message_spend'),
    (SELECT count(*) FROM public.messages WHERE conversation_id = u.conversation_id AND sender_type = 'client')
  FROM public.client_media_uploads u JOIN public.credit_wallets w ON w.user_id = u.client_id
  WHERE u.id = current_setting('ac15.upload')::uuid
$$, $$VALUES (30,20,NULL::uuid,NULL::uuid,2::bigint,1::bigint)$$,
  'Blocked finalize leaves no new message, upload receipt or debit');
UPDATE public.profiles SET status = 'active' WHERE user_id = pg_temp.cid(1);
SET LOCAL ROLE service_role;
SET LOCAL request.headers = '{"x-client-info":"character-web/m252","x-character-price":"1"}';
SELECT throws_ok($$SELECT public.finalize_client_media_upload_for_server(pg_temp.cid(1), current_setting('ac15.upload')::uuid,
  'image-1', 'image/webp', 1024, current_setting('ac15.claim')::uuid)$$,'PT409','price_changed','Final debit rechecks the upload quote');
SET LOCAL request.headers = '{"x-client-info":"character-web/m252","x-character-price":"10"}';
SELECT is(public.finalize_client_media_upload_for_server(pg_temp.cid(1), current_setting('ac15.upload')::uuid,
  'image-1', 'image/webp', 1024, current_setting('ac15.claim')::uuid)->>'balance', '20',
  'Restoring access permits one photo debit');
SET LOCAL request.headers = '{}';
SELECT is(public.finalize_client_media_upload_for_server(pg_temp.cid(1), current_setting('ac15.upload')::uuid,
  'image-1', 'image/webp', 1024)->>'balance', '20','An existing image receipt survives a quote change');
SET LOCAL request.method = '';
RESET ROLE;
UPDATE public.profiles SET status = 'blocked' WHERE user_id = pg_temp.cid(1);
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT public.finalize_client_media_upload_for_server(pg_temp.cid(1),
  current_setting('ac15.upload')::uuid, 'image-1', 'image/webp', 1024)$$,
  'P0001', 'client_account_inactive', 'A receipt cannot disclose the message to a revoked client');
RESET ROLE;
UPDATE public.profiles SET status = 'active' WHERE user_id = pg_temp.cid(1);
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.headers', current_setting('ac15.b_headers'), true) IS NOT NULL;
SELECT is(public.send_operator_message(pg_temp.cid(31), 'After photo', current_setting('ac15.b')::uuid,
  pg_temp.cid(75))->>'streak_position', '1', 'Client photo resets B after four replies');
SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT is(public.finalize_client_media_upload_for_server(pg_temp.cid(1), current_setting('ac15.upload')::uuid,
  'image-1', 'image/webp', 1024)->>'already_finalized', 'true', 'Original receipt remains replayable');
SELECT throws_ok($$SELECT public.finalize_client_media_upload_for_server(pg_temp.cid(1),
  current_setting('ac15.upload')::uuid, 'image-2', 'image/webp', 1024)$$,
  'P0001', 'client_media_idempotency_key_reused', 'Changing the photo retry key still fails');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT is(public.send_operator_message(pg_temp.cid(31), 'After photo retry', current_setting('ac15.b')::uuid,
  pg_temp.cid(76))->>'streak_position', '2', 'Photo retry cannot reset B a second time');

SET LOCAL request.headers = '{}';
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(4)::text, true);
SELECT set_config('ac15.back', public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(12),
  'Back to A', pg_temp.cid(53))->>'cycle_id', true);
SELECT throws_ok($$SELECT public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(13),
  'Move to B', pg_temp.cid(52))$$, 'P0001', 'admin_transfer_superseded',
  'A delayed retry cannot transfer back to B after A regained ownership');
RESET ROLE;
SELECT results_eq($$
  SELECT count(*), count(*) FILTER (WHERE ended_at IS NULL AND id = current_setting('ac15.back')::uuid
    AND operator_id = pg_temp.cid(12)) FROM public.conversation_handling_cycles WHERE conversation_id = pg_temp.cid(31)
$$, $$VALUES (3::bigint,1::bigint)$$, 'Only three cycles; A still owns the conversation');
SET LOCAL ROLE authenticated;
SELECT set_config('ac15.new_b', public.admin_reassign_conversation_once(pg_temp.cid(31), pg_temp.cid(13),
  'Move to B', pg_temp.cid(54))->>'cycle_id', true);
SELECT isnt(current_setting('ac15.new_b'), current_setting('ac15.b'), 'New intent, same target and reason gets a new cycle');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(3)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window',
  public.acquire_operator_work_window()->>'window_token')::text, true);
SELECT is(public.send_operator_message(pg_temp.cid(31), 'New B', current_setting('ac15.new_b')::uuid,
  pg_temp.cid(77))->>'score_awarded', '1', 'B earns a point after a genuine new transfer');
RESET ROLE;
SET CONSTRAINTS ALL IMMEDIATE;
SELECT results_eq($$
  SELECT operator_id, event_type, sum(amount) FROM public.operator_point_transactions
  WHERE operator_id IN (pg_temp.cid(12), pg_temp.cid(13)) GROUP BY 1,2 ORDER BY 1,2
$$, $$VALUES (pg_temp.cid(12),'admin_adjustment'::text,2::numeric),
             (pg_temp.cid(12),'response_reward',3),(pg_temp.cid(13),'response_reward',6)$$,
  'No fabricated awards, incoming points or extra replies in either conversation');
SELECT results_eq($$
  SELECT balance,lifetime_spent FROM public.credit_wallets WHERE user_id = pg_temp.cid(1)
$$, $$VALUES (20,30)$$, 'Two sends and one photo cost 30 even with replays, transfers and incoming replies');
SELECT * FROM finish();
ROLLBACK;
