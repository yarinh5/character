BEGIN;

CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;

CREATE OR REPLACE FUNCTION pg_temp.retry_create_user(_id uuid, _email text)
RETURNS void LANGUAGE sql AS $$
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at
  ) VALUES (
    _id, 'authenticated', 'authenticated', _email, 'not-used-by-local-tests', clock_timestamp(),
    '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, clock_timestamp(), clock_timestamp()
  );
$$;

SELECT pg_temp.retry_create_user('00000000-0000-4000-8000-0000000d0101', 'v4-3-operator-retry-client@example.invalid');
SELECT pg_temp.retry_create_user('00000000-0000-4000-8000-0000000d0102', 'v4-3-operator-retry-owner@example.invalid');
SELECT pg_temp.retry_create_user('00000000-0000-4000-8000-0000000d0103', 'v4-3-operator-retry-other@example.invalid');
SELECT pg_temp.retry_create_user('00000000-0000-4000-8000-0000000d0104', 'v4-3-operator-retry-admin@example.invalid');

INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-4000-8000-0000000d0102', 'operator'),
  ('00000000-0000-4000-8000-0000000d0103', 'operator'),
  ('00000000-0000-4000-8000-0000000d0104', 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at) VALUES
  ('00000000-0000-4000-8000-0000000d1102', '00000000-0000-4000-8000-0000000d0102', 'WP01.4 owner', true, 'available', 'online', clock_timestamp()),
  ('00000000-0000-4000-8000-0000000d1103', '00000000-0000-4000-8000-0000000d0103', 'WP01.4 other', true, 'available', 'online', clock_timestamp());
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status) VALUES
  ('00000000-0000-4000-8000-0000000d2101', 'WP01.4 strict character', true, true, 'available'),
  ('00000000-0000-4000-8000-0000000d2102', 'WP01.4 atomic character', true, true, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
SELECT character_id, operator_id
FROM (VALUES
  ('00000000-0000-4000-8000-0000000d2101'::uuid),
  ('00000000-0000-4000-8000-0000000d2102'::uuid)
) characters(character_id)
CROSS JOIN (VALUES
  ('00000000-0000-4000-8000-0000000d1102'::uuid),
  ('00000000-0000-4000-8000-0000000d1103'::uuid)
) operators(operator_id);

WITH owner_activity AS (SELECT clock_timestamp() AS activity_at)
INSERT INTO public.conversations (
  id, client_id, character_id, assigned_operator_id, status,
  last_business_message_at, inactivity_expires_at
)
SELECT
  '00000000-0000-4000-8000-0000000d3101', '00000000-0000-4000-8000-0000000d0101',
  '00000000-0000-4000-8000-0000000d2101', '00000000-0000-4000-8000-0000000d1102',
  'open', activity_at, activity_at + interval '180 seconds'
FROM owner_activity;

INSERT INTO public.conversations (id, client_id, character_id, assigned_operator_id, status) VALUES
  ('00000000-0000-4000-8000-0000000d3102', '00000000-0000-4000-8000-0000000d0101', '00000000-0000-4000-8000-0000000d2102', NULL, 'open');
INSERT INTO public.conversation_work_items (id, conversation_id, client_id, character_id, status, responsible_operator_id, assigned_at, last_activity_at)
VALUES ('00000000-0000-4000-8000-0000000d5101', '00000000-0000-4000-8000-0000000d3101', '00000000-0000-4000-8000-0000000d0101', '00000000-0000-4000-8000-0000000d2101', 'assigned', '00000000-0000-4000-8000-0000000d1102', clock_timestamp(), clock_timestamp());
INSERT INTO public.conversation_handling_cycles (id, conversation_id, work_item_id, operator_id)
VALUES ('00000000-0000-4000-8000-0000000d6101', '00000000-0000-4000-8000-0000000d3101', '00000000-0000-4000-8000-0000000d5101', '00000000-0000-4000-8000-0000000d1102');

-- A client request projects pending work and routes it into the NEW queue.
INSERT INTO public.messages (id, conversation_id, sender_type, sender_id, content, created_at)
VALUES (
  '00000000-0000-4000-8000-0000000d7102', '00000000-0000-4000-8000-0000000d3102',
  'client', '00000000-0000-4000-8000-0000000d0101', 'pending request for atomic claim', clock_timestamp()
);

SELECT plan(26);
SELECT ok(NOT has_function_privilege('anon', 'public.send_operator_message(uuid, text, uuid, uuid)', 'execute'),
  'Anonymous sessions cannot use keyed sends');
SELECT ok(NOT has_table_privilege('authenticated', 'private.operator_text_send_receipts', 'SELECT'),
  'Callers cannot read the private receipt table directly');
CREATE TEMP TABLE operator_retry_response (attempt text PRIMARY KEY, response jsonb NOT NULL);
GRANT SELECT, INSERT ON operator_retry_response TO authenticated;

CREATE FUNCTION pg_temp.operator_retry_effects() RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'messages', (SELECT count(*) FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-0000000d3101'),
    'authority', (SELECT count(*) FROM private.handling_send_authority_evidence WHERE conversation_id = '00000000-0000-4000-8000-0000000d3101'),
    'points', (SELECT count(*) FROM public.operator_score_events WHERE conversation_id = '00000000-0000-4000-8000-0000000d3101'),
    'conversation', (SELECT jsonb_build_array(last_business_message_at, inactivity_expires_at, assigned_operator_id)
      FROM public.conversations WHERE id = '00000000-0000-4000-8000-0000000d3101')
  );
$$;

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0102"}';
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'legacy text')$$,
  'P0001', 'handling_cycle_token_required', 'The two-argument compatibility rejection is preserved'
);
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Synthetic recovery send', '00000000-0000-4000-8000-0000000d6101', NULL::uuid)$$,
  'P0001', 'operator_text_send_key_required', 'An explicit null request key is rejected'
);
INSERT INTO operator_retry_response VALUES ('first', public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Synthetic recovery send', '00000000-0000-4000-8000-0000000d6101', '00000000-0000-4000-8000-0000000d9101'));
SELECT is((SELECT response->>'cycle_id' FROM operator_retry_response WHERE attempt = 'first'), '00000000-0000-4000-8000-0000000d6101',
  'The initial keyed send uses the existing active cycle');
RESET ROLE;
SELECT set_config('operator_retry.before_replay', pg_temp.operator_retry_effects()::text, true);

SET LOCAL ROLE authenticated;
INSERT INTO operator_retry_response VALUES ('replay', public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Synthetic recovery send', '00000000-0000-4000-8000-0000000d6101', '00000000-0000-4000-8000-0000000d9101'));
SELECT is((SELECT response FROM operator_retry_response WHERE attempt = 'replay'),
  (SELECT response FROM operator_retry_response WHERE attempt = 'first'), 'Same key returns the original full send outcome');
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Changed text', '00000000-0000-4000-8000-0000000d6101', '00000000-0000-4000-8000-0000000d9101')$$,
  'P0001', 'operator_text_send_idempotency_conflict', 'The same key cannot send edited content'
);
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3102', 'Synthetic recovery send', '00000000-0000-4000-8000-0000000d6101', '00000000-0000-4000-8000-0000000d9101')$$,
  'P0001', 'operator_text_send_idempotency_conflict', 'The same key cannot move to another conversation'
);
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Synthetic recovery send', NULL::uuid, '00000000-0000-4000-8000-0000000d9101')$$,
  'P0001', 'handling_cycle_token_invalid', 'An active-cycle request cannot be replayed without its token'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0103"}';
SELECT set_config('request.headers', set_config('fixture.worker_2', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Synthetic recovery send', '00000000-0000-4000-8000-0000000d6101', '00000000-0000-4000-8000-0000000d9101')$$,
  'P0001', 'operator_text_send_idempotency_conflict', 'A second assigned operator cannot use the receipt'
);
RESET ROLE;
SELECT is(pg_temp.operator_retry_effects(), current_setting('operator_retry.before_replay')::jsonb,
  'Replay and rejections do not change messages, authority, points, ownership, or expiry');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0103"}';
INSERT INTO operator_retry_response VALUES ('claimed', public.send_operator_message('00000000-0000-4000-8000-0000000d3102', 'Atomic recovery send', NULL::uuid, '00000000-0000-4000-8000-0000000d9102'));
SELECT ok((SELECT (response->>'claimed_now')::boolean FROM operator_retry_response WHERE attempt = 'claimed'),
  'First keyed NEW reply can still atomically claim and send');
INSERT INTO operator_retry_response VALUES ('claim-replayed', public.send_operator_message('00000000-0000-4000-8000-0000000d3102', 'Atomic recovery send', NULL::uuid, '00000000-0000-4000-8000-0000000d9102'));
SELECT is((SELECT response FROM operator_retry_response WHERE attempt = 'claim-replayed'),
  (SELECT response FROM operator_retry_response WHERE attempt = 'claimed'), 'Original null-token retry returns the original claim receipt');
INSERT INTO operator_retry_response VALUES ('claim-current', public.send_operator_message('00000000-0000-4000-8000-0000000d3102', 'Atomic recovery send', (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'claimed'), '00000000-0000-4000-8000-0000000d9102'));
SELECT is((SELECT response FROM operator_retry_response WHERE attempt = 'claim-current'),
  (SELECT response FROM operator_retry_response WHERE attempt = 'claimed'), 'A refreshed cycle token can replay the original null-token request');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.conversation_handling_cycles WHERE conversation_id = '00000000-0000-4000-8000-0000000d3102'),
  1::bigint, 'Replay creates no additional handling cycle');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0104"}';
SET LOCAL request.headers = '{}';
INSERT INTO operator_retry_response VALUES ('transfer', public.admin_reassign_conversation(
  '00000000-0000-4000-8000-0000000d3101', '00000000-0000-4000-8000-0000000d1103', 'Synthetic clock regression handoff'
));
RESET ROLE;

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0102"}';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Synthetic recovery send', '00000000-0000-4000-8000-0000000d6101', '00000000-0000-4000-8000-0000000d9101')$$,
  'P0001', 'handling_cycle_token_invalid', 'An ended cycle cannot read a receipt or create another message'
);
RESET ROLE;
SELECT is((SELECT count(*) FROM private.operator_text_send_receipts WHERE request_id IN ('00000000-0000-4000-8000-0000000d9101', '00000000-0000-4000-8000-0000000d9102')),
  2::bigint, 'Only the two original sends created receipts');

-- Model a backward clock step after handoff without changing the host clock.
UPDATE public.conversation_handling_cycles
SET started_at = clock_timestamp() + interval '60 seconds'
WHERE id = (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'transfer');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0102"}';
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3101', 'Former worker denied',
    (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'transfer'),
    '00000000-0000-4000-8000-0000000d9103')$$,
  'P0001', 'conversation_not_responsible_operator', 'A backwards clock does not allow the former worker to send'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0103"}';
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT lives_ok(
  $$INSERT INTO operator_retry_response VALUES ('after-transfer', public.send_operator_message(
    '00000000-0000-4000-8000-0000000d3101', 'New owner after a backwards clock step',
    (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'transfer'),
    '00000000-0000-4000-8000-0000000d9104'))$$,
  'The new owner can send after handoff even when the wall clock is behind the cycle'
);
RESET ROLE;
SELECT ok(EXISTS (
  SELECT 1 FROM private.operator_text_send_receipts receipt
  JOIN private.handling_send_authority_evidence evidence ON evidence.message_id = receipt.message_id
  JOIN public.messages message ON message.id = evidence.message_id
  JOIN public.conversation_handling_cycles cycle ON cycle.id = evidence.handling_cycle_id
  WHERE receipt.request_id = '00000000-0000-4000-8000-0000000d9104'
    AND cycle.id = (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'transfer')
    AND cycle.started_at > clock_timestamp()
    AND message.created_at = cycle.started_at
    AND message.handling_cycle_id = cycle.id
    AND message.handling_effect = 'staff_response'
    AND evidence.operator_id = '00000000-0000-4000-8000-0000000d1103'
), 'The stored business timestamp and authority evidence agree with the new cycle');
SELECT is((SELECT count(*) FROM public.messages
  WHERE conversation_id = '00000000-0000-4000-8000-0000000d3101'
    AND content IN ('Former worker denied', 'New owner after a backwards clock step')
), 1::bigint, 'Only the authorized send is stored');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0104"}';
SET LOCAL request.headers = '{}';
INSERT INTO operator_retry_response VALUES ('transfer-back', public.admin_reassign_conversation(
  '00000000-0000-4000-8000-0000000d3101', '00000000-0000-4000-8000-0000000d1102', 'Synthetic second handoff during clock regression'
));
RESET ROLE;
SELECT ok(EXISTS (
  SELECT 1 FROM private.operator_text_send_receipts receipt
  JOIN private.handling_send_authority_evidence evidence ON evidence.message_id = receipt.message_id
  JOIN public.messages message ON message.id = evidence.message_id
  JOIN public.conversation_handling_cycles cycle ON cycle.id = evidence.handling_cycle_id
  WHERE receipt.request_id = '00000000-0000-4000-8000-0000000d9104'
    AND cycle.started_at > clock_timestamp()
    AND cycle.end_reason = 'reassigned'
    AND message.created_at BETWEEN cycle.started_at AND cycle.ended_at
), 'A second handoff keeps the committed send inside its closed cycle, even while the clock is behind');
SELECT ok(EXISTS (
  SELECT 1 FROM public.conversation_handling_cycles previous
  JOIN public.conversation_handling_cycles successor ON successor.conversation_id = previous.conversation_id
  WHERE previous.id = (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'transfer')
    AND successor.id = (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'transfer-back')
    AND successor.started_at > previous.ended_at
), 'The successor starts after the preserved end of the previous cycle');
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0102"}';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT lives_ok(
  $$INSERT INTO operator_retry_response VALUES ('after-transfer-back', public.send_operator_message(
    '00000000-0000-4000-8000-0000000d3101', 'Returned owner during a backwards clock step',
    (SELECT (response->>'cycle_id')::uuid FROM operator_retry_response WHERE attempt = 'transfer-back'),
    '00000000-0000-4000-8000-0000000d9105'))$$,
  'The returned owner can send using the new cycle while the clock is behind'
);
RESET ROLE;

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SET LOCAL request.headers = '{}';
SELECT results_eq(
  $$SELECT status FROM public.begin_restore_recovery_for_server(
    '00000000-0000-4000-8000-0000000d9301', 'operator-text-retry-drill', 'fixture-authority',
    'fixture-snapshot', now(), '00000000-0000-4000-8000-0000000d0104', repeat('a', 64))$$,
  ARRAY['blocked'], 'The recovery fixture closes business access'
);
RESET ROLE;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000d0103"}';
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT throws_ok(
  $$SELECT public.send_operator_message('00000000-0000-4000-8000-0000000d3102', 'Atomic recovery send', NULL::uuid, '00000000-0000-4000-8000-0000000d9102')$$,
  '42501', 'system_recovery_blocked', 'An existing receipt cannot be read after recovery closes access'
);
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
