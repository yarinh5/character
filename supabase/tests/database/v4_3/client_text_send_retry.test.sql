BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(43);

SELECT function_privs_are('public', 'send_client_message', ARRAY['uuid','text','uuid'],
  'anon', ARRAY[]::text[], 'anon cannot call the keyed send');
SELECT col_is_pk('private', 'client_text_send_receipts', 'request_id', 'request keys are globally unique');
SELECT fk_ok('private', 'client_text_send_receipts', 'message_id', 'public', 'messages', 'id',
  'each receipt references the original message');
SELECT is_empty(
  $$ SELECT column_name FROM information_schema.columns
     WHERE table_schema = 'private' AND table_name = 'client_text_send_receipts'
       AND column_name IN ('client_id', 'user_id', 'sender_id', 'content', 'normalized_content') $$,
  'receipts do not copy the actor or message text'
);
SELECT table_privs_are('private', 'client_text_send_receipts', 'anon', ARRAY[]::text[],
  'anon has no receipt table privileges');
SELECT table_privs_are('private', 'client_text_send_receipts', 'authenticated', ARRAY[]::text[],
  'authenticated has no receipt table privileges');

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at)
VALUES
  ('00000000-0000-4000-8000-0000000a9801', 'authenticated', 'authenticated', 'text-retry-primary@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000a9802', 'authenticated', 'authenticated', 'text-retry-secondary@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000a9803', 'authenticated', 'authenticated', 'text-retry-recovery-owner@example.invalid', now());
INSERT INTO public.user_roles (user_id, role)
VALUES ('00000000-0000-4000-8000-0000000a9803', 'admin');
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES
  ('00000000-0000-4000-8000-0000000a9804', 'Text retry fixture', TRUE, TRUE, 'available'),
  ('00000000-0000-4000-8000-0000000a9805', 'Text retry alternate fixture', TRUE, TRUE, 'available');
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES
  ('00000000-0000-4000-8000-0000000a9811', '00000000-0000-4000-8000-0000000a9801', '00000000-0000-4000-8000-0000000a9804', 'open'),
  ('00000000-0000-4000-8000-0000000a9812', '00000000-0000-4000-8000-0000000a9801', '00000000-0000-4000-8000-0000000a9805', 'open'),
  ('00000000-0000-4000-8000-0000000a9813', '00000000-0000-4000-8000-0000000a9802', '00000000-0000-4000-8000-0000000a9804', 'open');
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
VALUES
  ('00000000-0000-4000-8000-0000000a9801', 30, 30, 0),
  ('00000000-0000-4000-8000-0000000a9802', 9, 9, 0)
ON CONFLICT (user_id) DO UPDATE SET balance = EXCLUDED.balance, lifetime_earned = EXCLUDED.lifetime_earned, lifetime_spent = 0;

SELECT is(
  jsonb_build_array(private.setting_bool('credits_enabled', true), private.setting_int('client_text_credit_price', 0)),
  '[true, 10]'::jsonb, 'the paid fixture starts with ten-credit pricing'
);
SELECT lives_ok(
  $$ SELECT private.ensure_active_client('00000000-0000-4000-8000-0000000a9802') $$,
  'the other actor is also an eligible client'
);

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000a9801"}';
CREATE TEMP TABLE text_send_responses (attempt text PRIMARY KEY, response jsonb);
INSERT INTO text_send_responses VALUES ('first', public.send_client_message(
  _conversation_id => '00000000-0000-4000-8000-0000000a9811',
  _content => '  Synthetic retry message  ',
  _idempotency_key => '00000000-0000-4000-8000-0000000a9821'
));
SELECT is(
  (SELECT jsonb_build_array(response#>'{message,content}', response->'balance', response->'credits_enabled', response->'price_credits')
   FROM text_send_responses WHERE attempt = 'first'),
  '["Synthetic retry message", 20, true, 10]'::jsonb, 'the first send trims text and charges ten credits'
);
RESET ROLE;

CREATE TEMP TABLE text_send_handling_before AS
SELECT needs_handling, pending_since, last_business_message_at, inactivity_expires_at,
       handling_next_sequence, last_handling_message_sequence
FROM public.conversations WHERE id = '00000000-0000-4000-8000-0000000a9811';
SELECT ok(EXISTS (
  SELECT 1 FROM text_send_responses r
  JOIN public.messages m ON m.id = (r.response#>>'{message,id}')::uuid
  CROSS JOIN text_send_handling_before h
  WHERE r.attempt = 'first' AND h.needs_handling AND h.last_handling_message_sequence = m.handling_sequence
    AND m.conversation_id = '00000000-0000-4000-8000-0000000a9811'
    AND m.sender_id = '00000000-0000-4000-8000-0000000a9801' AND m.sender_type = 'client'
), 'the first response identifies a stored client message projected into handling');

SET LOCAL ROLE authenticated;
INSERT INTO text_send_responses VALUES ('retry', public.send_client_message(
  '00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821'
));
SELECT results_eq(
  $$ SELECT response#>>'{message,id}', response->>'balance', response->>'credits_enabled', response->>'price_credits'
     FROM text_send_responses WHERE attempt = 'retry' $$,
  $$ SELECT response#>>'{message,id}', response->>'balance', response->>'credits_enabled', response->>'price_credits'
     FROM text_send_responses WHERE attempt = 'first' $$,
  'replaying equivalent normalized text returns the original message and paid terms'
);
RESET ROLE;
SELECT results_eq(
  $$ SELECT balance, lifetime_earned, lifetime_spent FROM public.credit_wallets
     WHERE user_id = '00000000-0000-4000-8000-0000000a9801' $$,
  $$ VALUES (20, 30, 10) $$, 'replay took no second debit'
);
SELECT results_eq(
  $$ SELECT id FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-0000000a9811' $$,
  $$ SELECT (response#>>'{message,id}')::uuid FROM text_send_responses WHERE attempt = 'first' $$,
  'replay did not insert another message'
);
SELECT results_eq(
  $$ SELECT message_id, amount, balance_after, metadata->>'price_version' FROM public.credit_transactions
     WHERE user_id = '00000000-0000-4000-8000-0000000a9801' AND type = 'message_spend' $$,
  $$ SELECT (response#>>'{message,id}')::uuid, -10, 20, 'wp07-v3'::text FROM text_send_responses WHERE attempt = 'first' $$,
  'only the original message produced a ledger debit'
);
SELECT results_eq(
  $$ SELECT needs_handling, pending_since, last_business_message_at, inactivity_expires_at,
            handling_next_sequence, last_handling_message_sequence
     FROM public.conversations WHERE id = '00000000-0000-4000-8000-0000000a9811' $$,
  $$ SELECT * FROM text_send_handling_before $$, 'replay left the handling projection unchanged'
);
SELECT results_eq(
  $$ SELECT message_id, source_kind FROM private.client_level_message_events
     WHERE client_id = '00000000-0000-4000-8000-0000000a9801' $$,
  $$ SELECT (response#>>'{message,id}')::uuid, 'text'::text FROM text_send_responses WHERE attempt = 'first' $$,
  'only the original message produced level activity'
);
SELECT is((SELECT eligible_message_count FROM public.client_level_progress
  WHERE client_id = '00000000-0000-4000-8000-0000000a9801'), 1, 'replay did not increment level progress');

SET LOCAL ROLE authenticated;
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', NULL) $$,
  'P0001', 'client_text_send_key_required', 'explicit NULL cannot take the legacy path'
);
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Changed text', '00000000-0000-4000-8000-0000000a9821') $$,
  'P0001', 'client_text_send_idempotency_conflict', 'an occupied key cannot change the normalized text'
);
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9812', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821') $$,
  'P0001', 'client_text_send_idempotency_conflict', 'an occupied key cannot move to another conversation of the same client'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000a9802"}';
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9813', 'Nine is not enough', '00000000-0000-4000-8000-0000000a9824') $$,
  'P0001', 'insufficient_credits', 'nine credits cannot fund a new text'
);
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9813', U&'\+01F642') $$,
  'P0001', 'insufficient_credits', 'the legacy emoji-only path also requires ten credits'
);
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9813', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821') $$,
  'P0001', 'client_text_send_idempotency_conflict', 'another eligible client cannot reuse the occupied key in their own conversation'
);
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821') $$,
  'P0001', 'conversation_access_denied', 'ownership is checked before returning an existing receipt'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated"}';
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821') $$,
  'P0001', 'not_authenticated', 'a role without a user cannot replay an existing receipt'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000a9801"}';
INSERT INTO text_send_responses VALUES ('second', public.send_client_message(
  '00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9822'
));
SELECT ok(
  (SELECT (b.response#>>'{message,id}') <> (a.response#>>'{message,id}') AND b.response->'balance' = '10'::jsonb
   FROM text_send_responses a, text_send_responses b WHERE a.attempt = 'first' AND b.attempt = 'second'),
  'a new request key sends identical text as a separate paid message'
);
INSERT INTO text_send_responses VALUES ('legacy', public.send_client_message(
  '00000000-0000-4000-8000-0000000a9811', U&'\+01F642'
));
SELECT is(
  (SELECT jsonb_build_array(response#>>'{message,content}', response->'balance', response->'price_credits')
   FROM text_send_responses WHERE attempt = 'legacy'),
  jsonb_build_array(U&'\+01F642', 0, 10), 'the legacy overload stores an emoji-only message and charges ten credits'
);
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9823') $$,
  'P0001', 'insufficient_credits', 'a fresh paid send still requires sufficient credits'
);
SELECT results_eq(
  $$ SELECT receipt#>>'{message,id}', receipt->>'balance'
     FROM public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message',
                                    '00000000-0000-4000-8000-0000000a9821') AS replay(receipt) $$,
  $$ SELECT response#>>'{message,id}', '0'::text FROM text_send_responses WHERE attempt = 'first' $$,
  'paid replay succeeds below the price and returns the current wallet balance'
);
RESET ROLE;

-- A stale price cannot turn a rejected send into a free send.
UPDATE public.system_settings SET value = '0'::jsonb WHERE key = 'client_text_credit_price';
SET LOCAL ROLE authenticated;
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9823') $$,
  'P0001', 'insufficient_credits', 'a stale zero setting cannot waive a new charge'
);
RESET ROLE;
UPDATE public.credit_wallets SET balance = 10, lifetime_earned = 40
WHERE user_id = '00000000-0000-4000-8000-0000000a9801';
SET LOCAL ROLE authenticated;
INSERT INTO text_send_responses VALUES ('funded', public.send_client_message(
  '00000000-0000-4000-8000-0000000a9811', U&'Text \+01F642\+01F642', '00000000-0000-4000-8000-0000000a9823'
));
SELECT is(
  (SELECT jsonb_build_array(response#>>'{message,content}', response->'balance', response->'credits_enabled', response->'price_credits')
   FROM text_send_responses WHERE attempt = 'funded'),
  jsonb_build_array(U&'Text \+01F642\+01F642', 0, true, 10),
  'the previously rejected key can send once after funding; multiple emojis add no surcharge'
);
RESET ROLE;
UPDATE public.system_settings SET value = 'false'::jsonb WHERE key = 'credits_enabled';
SELECT is(private.setting_bool('credits_enabled', true), FALSE, 'current credits are disabled for the historical-terms check');
SET LOCAL ROLE authenticated;
SELECT results_eq(
  $$ SELECT receipt#>>'{message,id}', receipt->>'balance', receipt->>'credits_enabled', receipt->>'price_credits'
     FROM public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message',
                                    '00000000-0000-4000-8000-0000000a9821') AS replay(receipt) $$,
  $$ SELECT response#>>'{message,id}', '0'::text, 'true'::text, '10'::text
     FROM text_send_responses WHERE attempt = 'first' $$,
  'replay reports historical credits-enabled and price even after both settings change'
);
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'New while disabled') $$,
  'P0001', 'credits_disabled', 'disabled billing cannot create a free send or an unauthorized debit'
);
RESET ROLE;

UPDATE public.conversations SET client_hidden_at = now() WHERE id = '00000000-0000-4000-8000-0000000a9811';
SET LOCAL ROLE authenticated;
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821') $$,
  'P0001', 'conversation_deleted_for_client', 'a receipt cannot be replayed after the client hides the conversation'
);
RESET ROLE;
UPDATE public.conversations SET client_hidden_at = NULL, status = 'closed' WHERE id = '00000000-0000-4000-8000-0000000a9811';
SET LOCAL ROLE authenticated;
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821') $$,
  'P0001', 'conversation_closed', 'a receipt cannot be replayed after the conversation closes'
);
RESET ROLE;
UPDATE public.conversations SET status = 'open' WHERE id = '00000000-0000-4000-8000-0000000a9811';
SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SELECT results_eq(
  $$ SELECT status FROM public.begin_restore_recovery_for_server(
       '00000000-0000-4000-8000-0000000a9831', 'text-retry-lock', 'fixture-authority',
       'fixture-snapshot', now(), '00000000-0000-4000-8000-0000000a9803', repeat('a', 64)) $$,
  ARRAY['blocked'], 'the recovery fixture closes business access'
);
RESET ROLE;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000a9801"}';
SELECT throws_ok(
  $$ SELECT public.send_client_message('00000000-0000-4000-8000-0000000a9811', 'Synthetic retry message', '00000000-0000-4000-8000-0000000a9821') $$,
  '42501', 'system_recovery_blocked', 'an existing receipt cannot bypass the recovery gate'
);
RESET ROLE;

SELECT results_eq(
  $$ SELECT id FROM public.messages
     WHERE conversation_id IN ('00000000-0000-4000-8000-0000000a9811', '00000000-0000-4000-8000-0000000a9812', '00000000-0000-4000-8000-0000000a9813')
     ORDER BY id $$,
  $$ SELECT (response#>>'{message,id}')::uuid FROM text_send_responses WHERE attempt <> 'retry' ORDER BY 1 $$,
  'only the four accepted sends inserted business messages'
);
SELECT results_eq(
  $$ SELECT message_id, amount, balance_after FROM public.credit_transactions
     WHERE user_id IN ('00000000-0000-4000-8000-0000000a9801', '00000000-0000-4000-8000-0000000a9802')
       AND type = 'message_spend' ORDER BY balance_after DESC, message_id $$,
  $$ SELECT (response#>>'{message,id}')::uuid, -10, CASE attempt WHEN 'first' THEN 20 WHEN 'second' THEN 10 ELSE 0 END
     FROM text_send_responses WHERE attempt <> 'retry' ORDER BY 3 DESC, 1 $$,
  'only the three paid keys and the legacy send wrote ledger debits'
);
SELECT results_eq(
  $$ SELECT balance, lifetime_earned, lifetime_spent FROM public.credit_wallets
     WHERE user_id IN ('00000000-0000-4000-8000-0000000a9801', '00000000-0000-4000-8000-0000000a9802')
     ORDER BY user_id $$,
  $$ VALUES (0, 40, 40), (9, 9, 0) $$, 'neither replay nor rejected calls altered either wallet'
);
SELECT results_eq(
  $$ SELECT message_id, source_kind FROM private.client_level_message_events
     WHERE client_id IN ('00000000-0000-4000-8000-0000000a9801', '00000000-0000-4000-8000-0000000a9802')
     ORDER BY message_id $$,
  $$ SELECT (response#>>'{message,id}')::uuid, 'text'::text FROM text_send_responses WHERE attempt <> 'retry' ORDER BY 1 $$,
  'level activity corresponds exactly to accepted messages'
);
SELECT results_eq(
  $$ SELECT request_id, message_id FROM private.client_text_send_receipts
     WHERE request_id IN ('00000000-0000-4000-8000-0000000a9821', '00000000-0000-4000-8000-0000000a9822', '00000000-0000-4000-8000-0000000a9823', '00000000-0000-4000-8000-0000000a9824')
        OR message_id IN (SELECT (response#>>'{message,id}')::uuid FROM text_send_responses)
     ORDER BY request_id $$,
  $$ SELECT k.request_id, (r.response#>>'{message,id}')::uuid
     FROM (VALUES ('first', '00000000-0000-4000-8000-0000000a9821'::uuid),
                  ('second', '00000000-0000-4000-8000-0000000a9822'::uuid),
                  ('funded', '00000000-0000-4000-8000-0000000a9823'::uuid)) k(attempt, request_id)
     JOIN text_send_responses r USING (attempt) ORDER BY k.request_id $$,
  'there is one receipt per accepted request key and no receipt for a legacy send'
);

SELECT * FROM finish();
ROLLBACK;
