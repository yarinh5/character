-- AC21: one conversation-wide reply streak across text, media and ownership transfer.

BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(51);

SELECT ok(private.setting_bool('scoring_enabled', true)
          AND private.setting_int('consecutive_message_limit', 3) = 3,
          'Product scoring is enabled with a three-reply cap');

-- WP02 actors and character assignments, WP05 catalog fixture, WP07 Client wallet.
INSERT INTO auth.users (
  id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at
)
SELECT actor.id, 'authenticated', 'authenticated',
       'ac21-20261127-01-' || actor.label || '@example.invalid', 'offline-test',
       clock_timestamp(), '{"provider":"email","providers":["email"]}'::jsonb,
       '{}'::jsonb, clock_timestamp(), clock_timestamp()
FROM (VALUES
  ('ac210027-1127-4a21-8000-000000000001'::uuid, 'client'),
  ('ac210027-1127-4a21-8000-000000000002'::uuid, 'worker-a'),
  ('ac210027-1127-4a21-8000-000000000003'::uuid, 'worker-b'),
  ('ac210027-1127-4a21-8000-000000000004'::uuid, 'admin')
) actor(id, label);

INSERT INTO public.user_roles (user_id, role) VALUES
  ('ac210027-1127-4a21-8000-000000000002', 'operator'),
  ('ac210027-1127-4a21-8000-000000000003', 'operator'),
  ('ac210027-1127-4a21-8000-000000000004', 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at) VALUES
  ('ac210027-1127-4a21-8000-000000000102', 'ac210027-1127-4a21-8000-000000000002', 'AC21 Worker A', true, 'available', 'online', clock_timestamp()),
  ('ac210027-1127-4a21-8000-000000000103', 'ac210027-1127-4a21-8000-000000000003', 'AC21 Worker B', true, 'available', 'online', clock_timestamp());
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES ('ac210027-1127-4a21-8000-000000000201', 'AC21 Character 20261127-01', true, true, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id) VALUES
  ('ac210027-1127-4a21-8000-000000000201', 'ac210027-1127-4a21-8000-000000000102'),
  ('ac210027-1127-4a21-8000-000000000201', 'ac210027-1127-4a21-8000-000000000103');

INSERT INTO public.discovery_cities (id, slug, display_name_he)
VALUES ('ac210027-1127-4a21-8000-000000000301', 'ac21-20261127-01-city', 'AC21 Fixture City');
UPDATE public.client_profiles
SET first_name = 'AC21', last_name = 'Fixture', computed_age = 30,
    city_id = 'ac210027-1127-4a21-8000-000000000301', bio = 'Synthetic AC21 fixture',
    relationship_status = 'single', smoking_status = 'never',
    preferred_min_age = 25, preferred_max_age = 45, preferred_distance_km = 50,
    content_preferences = '["fixture"]', character_preferences = '["fixture"]',
    onboarding_completed_at = clock_timestamp()
WHERE user_id = 'ac210027-1127-4a21-8000-000000000001';
INSERT INTO public.client_consent_acceptances (client_id, document_id)
SELECT 'ac210027-1127-4a21-8000-000000000001'::uuid, document.id
FROM public.client_consent_documents document
WHERE document.required AND document.lifecycle_status = 'active'
  AND document.approved_at IS NOT NULL AND document.retired_at IS NULL;
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned)
SELECT 'ac210027-1127-4a21-8000-000000000001'::uuid, funding, funding
FROM (SELECT 2 * GREATEST(private.setting_int('client_text_credit_price', 10), 0) AS funding) price
ON CONFLICT (user_id) DO UPDATE SET balance = EXCLUDED.balance, lifetime_earned = EXCLUDED.lifetime_earned;

INSERT INTO public.media_tags (id, character_id, name, is_default)
VALUES ('ac210027-1127-4a21-8000-000000000401', 'ac210027-1127-4a21-8000-000000000201', 'AC21 Media', true);
INSERT INTO public.character_media_assets (
  id, character_id, media_tag_id, source_path, preview_path, content_type,
  status, ingest_status, display_name, preview_generated_at
) VALUES (
  'ac210027-1127-4a21-8000-000000000402', 'ac210027-1127-4a21-8000-000000000201',
  'ac210027-1127-4a21-8000-000000000401', 'assets/ac21-20261127-01/source.webp',
  'assets/ac21-20261127-01/preview.webp', 'image/webp', 'available', 'ready',
  'AC21 Regular Image', clock_timestamp()
);
INSERT INTO public.character_media_asset_characters (media_asset_id, character_id)
VALUES ('ac210027-1127-4a21-8000-000000000402', 'ac210027-1127-4a21-8000-000000000201');
INSERT INTO public.character_media_asset_tags (media_asset_id, media_tag_id)
VALUES ('ac210027-1127-4a21-8000-000000000402', 'ac210027-1127-4a21-8000-000000000401');

SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000001';
SET LOCAL ROLE authenticated;
DO $$ BEGIN
  PERFORM set_config('ac21.conversation',
    public.start_or_get_conversation('ac210027-1127-4a21-8000-000000000201')::text, true);
END $$;
RESET ROLE;
SELECT is((SELECT status::text FROM public.conversations
  WHERE id = current_setting('ac21.conversation')::uuid), 'waiting', 'Client starts a real waiting conversation');

-- Four checks after each send: persisted identity/order, handling/expiry,
-- cycle and owner continuity, and exact per-message plus cumulative points.
CREATE FUNCTION pg_temp.ac21_check_write(
  _step integer, _label text, _content text, _actor uuid, _owner uuid,
  _cycle uuid, _cycles integer, _streak integer, _points integer, _total integer
) RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE
  _conversation uuid := current_setting('ac21.conversation')::uuid;
  _result jsonb := NULLIF(current_setting('ac21.step_' || _step, true), '')::jsonb;
  _message uuid := (_result->'message'->>'id')::uuid;
  _client boolean := _streak IS NULL;
  _item uuid := NULLIF(current_setting('ac21.item', true), '')::uuid;
BEGIN
  RETURN NEXT ok((
    SELECT count(*) = _step FROM public.messages m WHERE m.conversation_id = _conversation
  ) AND EXISTS (
    SELECT 1 FROM public.messages m
    WHERE m.id = _message AND m.conversation_id = _conversation
      AND m.handling_sequence = _step AND m.sender_id = _actor AND m.content = _content
      AND m.sender_type::text = CASE WHEN _client THEN 'client' ELSE 'operator' END
      AND m.handling_effect = CASE WHEN _client THEN 'client_request' ELSE 'staff_response' END
      AND m.operator_id IS NOT DISTINCT FROM CASE WHEN _client THEN NULL ELSE _owner END
      AND (_client OR (m.handling_cycle_id = _cycle AND EXISTS (
        SELECT 1 FROM private.handling_send_authority_evidence e
        WHERE e.message_id = m.id AND e.conversation_id = _conversation
          AND e.actor_user_id = _actor AND e.operator_id = _owner
          AND e.handling_cycle_id = _cycle AND e.authority_source = 'cycle_token'
      )))
  ), _label || ': one new business message persisted in order under the expected authority');

  RETURN NEXT ok(EXISTS (
    SELECT 1 FROM public.conversations c JOIN public.messages m ON m.conversation_id = c.id
    LEFT JOIN public.messages prior ON prior.conversation_id = c.id AND prior.handling_sequence = _step - 1
    WHERE c.id = _conversation AND m.id = _message
      AND c.last_handling_message_sequence = m.handling_sequence
      AND c.needs_handling = _client
      AND c.pending_since IS NOT DISTINCT FROM CASE WHEN _client THEN m.created_at ELSE NULL END
      AND c.last_business_message_at = m.created_at
      AND c.inactivity_expires_at = m.created_at + interval '180 seconds'
      AND (_step = 1 OR m.created_at > prior.created_at)
  ), _label || ': handling flag and exact 180-second deadline reflect this write');

  RETURN NEXT ok((
    SELECT count(*) = _cycles FROM public.conversation_handling_cycles h WHERE h.conversation_id = _conversation
  ) AND (
    SELECT count(*) = 1 FROM public.conversation_work_items w WHERE w.conversation_id = _conversation
  ) AND EXISTS (
    SELECT 1 FROM public.conversations c JOIN public.conversation_work_items w ON w.conversation_id = c.id
    WHERE c.id = _conversation AND c.assigned_operator_id IS NOT DISTINCT FROM _owner
      AND w.responsible_operator_id IS NOT DISTINCT FROM _owner
      AND (NOT _client OR w.last_client_message_id = _message)
      AND CASE WHEN _cycles = 0 THEN w.status = 'new' AND _owner IS NULL
        ELSE w.id = _item AND w.status IN ('assigned', 'in_progress') AND EXISTS (
          SELECT 1 FROM public.conversation_handling_cycles h
          WHERE h.id = _cycle AND h.conversation_id = c.id AND h.work_item_id = w.id
            AND h.operator_id = _owner AND h.ended_at IS NULL
        ) AND (SELECT count(*) = 1 FROM public.conversation_handling_cycles h
               WHERE h.conversation_id = c.id AND h.ended_at IS NULL)
      END
  ), _label || ': no cycle or owner change from the business write');

  RETURN NEXT ok((
    SELECT count(*) = _points FROM public.operator_score_events e WHERE e.message_id = _message
  ) AND (
    SELECT count(*) = _total FROM public.operator_score_events e WHERE e.conversation_id = _conversation
  ) AND (
    SELECT count(*) = _total FROM public.operator_point_transactions t
    WHERE t.operator_id IN ('ac210027-1127-4a21-8000-000000000102', 'ac210027-1127-4a21-8000-000000000103')
  ) AND (_client OR (
    (_result->>'streak_position')::integer = _streak
    AND (_result->>'score_awarded')::integer = _points
    AND (_result->>'consecutive_message_limit')::integer = 3
  )) AND (_points = 0 OR EXISTS (
    SELECT 1 FROM public.operator_score_events e
    JOIN public.operator_point_transactions t ON t.source_score_event_id = e.id
    WHERE e.message_id = _message AND e.conversation_id = _conversation
      AND e.user_id = _actor AND e.operator_id = _owner
      AND e.points = 1 AND e.streak_position = _streak AND e.limit_applied = 3
      AND t.operator_id = _owner AND t.amount = 1 AND t.event_type = 'response_reward'
  )), _label || ': expected conversation streak and exact point ledger');
END;
$$;

SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000001';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.step_1', public.send_client_message(
  current_setting('ac21.conversation')::uuid, 'AC21 initial Client request')::text, true)$$,
  'Client starts the streak through the authorized text RPC');
RESET ROLE;
SELECT * FROM pg_temp.ac21_check_write(1, 'Initial Client', 'AC21 initial Client request',
  'ac210027-1127-4a21-8000-000000000001', NULL, NULL, 0, NULL, 0, 0);

SELECT set_config('ac21.item', id::text, true) FROM public.conversation_work_items
WHERE conversation_id = current_setting('ac21.conversation')::uuid AND status = 'new';
SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000002';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.claim', public.claim_new_conversation(
  NULLIF(current_setting('ac21.item', true), '')::uuid)::text, true)$$, 'Worker A claims the actual NEW item');
RESET ROLE;
SELECT set_config('ac21.cycle_a', NULLIF(current_setting('ac21.claim', true), '')::jsonb->>'cycle_id', true);
SELECT ok(NULLIF(current_setting('ac21.claim', true), '')::jsonb @> jsonb_build_object(
  'claimed', true, 'already_claimed', false, 'work_item_id', current_setting('ac21.item', true),
  'conversation_id', current_setting('ac21.conversation')) AND EXISTS (
    SELECT 1 FROM public.conversation_handling_cycles h
    WHERE h.id = NULLIF(current_setting('ac21.cycle_a', true), '')::uuid AND h.ended_at IS NULL
      AND h.conversation_id = current_setting('ac21.conversation')::uuid
      AND h.work_item_id = NULLIF(current_setting('ac21.item', true), '')::uuid
      AND h.operator_id = 'ac210027-1127-4a21-8000-000000000102'
  ), 'Claim establishes the initial cycle and token for Worker A');

SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT public.reserve_character_media_for_delivery(
  current_setting('ac21.conversation')::uuid, 'ac210027-1127-4a21-8000-000000000402', 'standard')$$,
  'The active owner can reserve media immediately after claiming a waiting conversation');
SELECT lives_ok($$SELECT set_config('ac21.step_2', public.send_operator_message(
  current_setting('ac21.conversation')::uuid, 'AC21 reply 1 text',
  NULLIF(current_setting('ac21.cycle_a', true), '')::uuid)::text, true)$$, 'Reply 1: Worker A sends text');
RESET ROLE;
SELECT * FROM pg_temp.ac21_check_write(2, 'Reply 1', 'AC21 reply 1 text',
  'ac210027-1127-4a21-8000-000000000002', 'ac210027-1127-4a21-8000-000000000102',
  NULLIF(current_setting('ac21.cycle_a', true), '')::uuid, 1, 1, 1, 1);
SELECT is((SELECT status::text FROM public.conversations
  WHERE id = current_setting('ac21.conversation')::uuid), 'answered', 'A text reply does not close the answered conversation');

SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000003';
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.reserve_character_media_for_delivery(
  current_setting('ac21.conversation')::uuid, 'ac210027-1127-4a21-8000-000000000402', 'standard')$$,
  'P0001', 'conversation_closed', 'An assigned nonowner cannot reserve media for an answered conversation');
RESET ROLE;
SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000002';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.reservation', public.reserve_character_media_for_delivery(
  current_setting('ac21.conversation')::uuid, 'ac210027-1127-4a21-8000-000000000402', 'standard'
)->>'reservation_id', true)$$, 'Worker A reserves real catalog media under the active cycle');
SELECT lives_ok($$SELECT set_config('ac21.step_3', public.send_operator_media_message(
  NULLIF(current_setting('ac21.reservation', true), '')::uuid, NULL, 'permanent',
  NULLIF(current_setting('ac21.cycle_a', true), '')::uuid)::text, true)$$, 'Reply 2: Worker A sends a regular image');
RESET ROLE;
SELECT * FROM pg_temp.ac21_check_write(3, 'Reply 2', '[image]',
  'ac210027-1127-4a21-8000-000000000002', 'ac210027-1127-4a21-8000-000000000102',
  NULLIF(current_setting('ac21.cycle_a', true), '')::uuid, 1, 2, 1, 2);

SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000004';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.transfer', public.admin_reassign_conversation(
  current_setting('ac21.conversation')::uuid, 'ac210027-1127-4a21-8000-000000000103',
  'AC21 20261127-01 explicit transfer to Worker B')::text, true)$$, 'Admin explicitly transfers the answered conversation to Worker B');
RESET ROLE;
SELECT set_config('ac21.cycle_b', NULLIF(current_setting('ac21.transfer', true), '')::jsonb->>'cycle_id', true);
SELECT ok(NULLIF(current_setting('ac21.transfer', true), '')::jsonb @> jsonb_build_object(
  'already_assigned', false, 'operator_id', 'ac210027-1127-4a21-8000-000000000103',
  'conversation_id', current_setting('ac21.conversation')) AND (
  SELECT count(*) = 1 FROM public.conversations c
  JOIN public.conversation_handling_cycles old ON old.conversation_id = c.id
  JOIN public.conversation_handling_cycles new ON new.conversation_id = c.id AND new.work_item_id = old.work_item_id
  JOIN public.conversation_work_items w ON w.id = new.work_item_id
  JOIN public.messages m ON m.conversation_id = c.id AND m.handling_sequence = 3
  JOIN public.audit_logs a ON a.entity_type = 'conversation' AND a.entity_id = c.id::text AND a.action = 'conversation.reassigned'
  WHERE c.id = current_setting('ac21.conversation')::uuid AND old.id <> new.id
    AND old.id = NULLIF(current_setting('ac21.cycle_a', true), '')::uuid
    AND old.operator_id = 'ac210027-1127-4a21-8000-000000000102'
    AND old.ended_at IS NOT NULL AND old.end_reason = 'reassigned'
    AND new.id = NULLIF(current_setting('ac21.cycle_b', true), '')::uuid
    AND new.ended_at IS NULL AND new.started_at >= old.ended_at
    AND new.operator_id = 'ac210027-1127-4a21-8000-000000000103'
    AND c.assigned_operator_id = new.operator_id AND w.responsible_operator_id = new.operator_id
    AND c.needs_handling IS FALSE AND c.pending_since IS NULL
    AND c.last_business_message_at = m.created_at AND c.inactivity_expires_at = m.created_at + interval '180 seconds'
    AND a.actor_user_id = 'ac210027-1127-4a21-8000-000000000004'
    AND a.metadata @> jsonb_build_object('previous_cycle_id', old.id, 'cycle_id', new.id,
      'previous_operator_id', old.operator_id, 'operator_id', new.operator_id,
      'reason', 'AC21 20261127-01 explicit transfer to Worker B')
) AND (
  SELECT count(*) = 2 AND count(*) FILTER (WHERE ended_at IS NULL) = 1
  FROM public.conversation_handling_cycles WHERE conversation_id = current_setting('ac21.conversation')::uuid
), 'Only the audited transfer replaces the cycle; it does not refresh the deadline or reopen handling');

SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000003';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.step_4', public.send_operator_message(
  current_setting('ac21.conversation')::uuid, 'AC21 reply 3 text',
  NULLIF(current_setting('ac21.cycle_b', true), '')::uuid)::text, true)$$, 'Reply 3: Worker B sends text after transfer');
RESET ROLE;
SELECT * FROM pg_temp.ac21_check_write(4, 'Reply 3', 'AC21 reply 3 text',
  'ac210027-1127-4a21-8000-000000000003', 'ac210027-1127-4a21-8000-000000000103',
  NULLIF(current_setting('ac21.cycle_b', true), '')::uuid, 2, 3, 1, 3);

SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.step_5', public.send_operator_message(
  current_setting('ac21.conversation')::uuid, 'AC21 reply 4 text',
  NULLIF(current_setting('ac21.cycle_b', true), '')::uuid)::text, true)$$, 'Reply 4: Worker B can still send text at the points cap');
RESET ROLE;
SELECT * FROM pg_temp.ac21_check_write(5, 'Reply 4', 'AC21 reply 4 text',
  'ac210027-1127-4a21-8000-000000000003', 'ac210027-1127-4a21-8000-000000000103',
  NULLIF(current_setting('ac21.cycle_b', true), '')::uuid, 2, 4, 0, 3);

SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000001';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.step_6', public.send_client_message(
  current_setting('ac21.conversation')::uuid, 'AC21 next Client request')::text, true)$$,
  'Client sends again through the real RPC while Worker B still owns the cycle');
RESET ROLE;
SELECT * FROM pg_temp.ac21_check_write(6, 'Next Client', 'AC21 next Client request',
  'ac210027-1127-4a21-8000-000000000001', 'ac210027-1127-4a21-8000-000000000103',
  NULLIF(current_setting('ac21.cycle_b', true), '')::uuid, 2, NULL, 0, 3);

SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000003';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.step_7', public.send_operator_message(
  current_setting('ac21.conversation')::uuid, 'AC21 new streak owner reply',
  NULLIF(current_setting('ac21.cycle_b', true), '')::uuid)::text, true)$$, 'Worker B replies on the same token after the Client reset');
RESET ROLE;
SELECT * FROM pg_temp.ac21_check_write(7, 'New streak reply 1', 'AC21 new streak owner reply',
  'ac210027-1127-4a21-8000-000000000003', 'ac210027-1127-4a21-8000-000000000103',
  NULLIF(current_setting('ac21.cycle_b', true), '')::uuid, 2, 1, 1, 4);

SELECT is((
  SELECT array_agg(id ORDER BY handling_sequence) FROM public.messages
  WHERE conversation_id = current_setting('ac21.conversation')::uuid
), ARRAY(
  SELECT (NULLIF(current_setting('ac21.step_' || step, true), '')::jsonb->'message'->>'id')::uuid
  FROM generate_series(1, 7) AS steps(step) ORDER BY step
), 'All seven returned message IDs still persist in their exact business-write order');

SELECT ok(EXISTS (
  SELECT 1 FROM public.message_attachments a
  JOIN public.character_media_reservations r ON r.id = a.reservation_id
  JOIN public.character_media_deliveries d ON d.message_attachment_id = a.id AND d.reservation_id = r.id
  WHERE a.message_id = (NULLIF(current_setting('ac21.step_3', true), '')::jsonb->'message'->>'id')::uuid
    AND a.id = (NULLIF(current_setting('ac21.step_3', true), '')::jsonb->'attachment'->>'id')::uuid
    AND a.kind = 'image' AND a.access_mode = 'standard' AND a.view_mode = 'permanent'
    AND a.media_asset_id = 'ac210027-1127-4a21-8000-000000000402' AND d.media_asset_id = a.media_asset_id
    AND r.id = NULLIF(current_setting('ac21.reservation', true), '')::uuid AND r.state = 'consumed'
    AND r.handling_cycle_id = NULLIF(current_setting('ac21.cycle_a', true), '')::uuid
    AND d.client_id = 'ac210027-1127-4a21-8000-000000000001'
    AND d.conversation_id = current_setting('ac21.conversation')::uuid
), 'Reply 2 retains its genuine image attachment, consumed reservation and Client delivery');

SELECT results_eq($$
  SELECT operator_id, balance::numeric, lifetime_earned::numeric
  FROM public.operator_point_wallets
  WHERE operator_id IN ('ac210027-1127-4a21-8000-000000000102', 'ac210027-1127-4a21-8000-000000000103')
  ORDER BY operator_id
$$, $$VALUES ('ac210027-1127-4a21-8000-000000000102'::uuid, 2::numeric, 2::numeric),
             ('ac210027-1127-4a21-8000-000000000103'::uuid, 2::numeric, 2::numeric)$$,
  'Worker A retains points for replies 1 and 2; B for reply 3 and the post-reset reply only');

-- Model a wall-clock reversal without changing the committed conversation order.
UPDATE public.messages
SET created_at = clock_timestamp() + interval '1 minute'
WHERE id = (current_setting('ac21.step_6')::jsonb->'message'->>'id')::uuid;

SET LOCAL "request.jwt.claim.sub" = 'ac210027-1127-4a21-8000-000000000003';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT set_config('ac21.step_8', public.send_operator_message(
  current_setting('ac21.conversation')::uuid, 'AC21 reply with reversed wall clock',
  current_setting('ac21.cycle_b')::uuid)::text, true)$$,
  'The active owner can send even when the preceding Client timestamp is later');
RESET ROLE;

SELECT ok(EXISTS (
  SELECT 1 FROM public.messages reply
  JOIN public.messages client ON client.conversation_id = reply.conversation_id
  WHERE reply.id = (NULLIF(current_setting('ac21.step_8', true), '')::jsonb->'message'->>'id')::uuid
    AND client.id = (current_setting('ac21.step_6')::jsonb->'message'->>'id')::uuid
    AND client.created_at > reply.created_at
    AND client.handling_sequence = 6 AND reply.handling_sequence = 8
), 'The timestamps disagree with the persisted Client and Operator message order');

SELECT ok(EXISTS (
  SELECT 1 FROM public.operator_score_events event
  JOIN public.operator_point_transactions points ON points.source_score_event_id = event.id
  WHERE event.message_id = (NULLIF(current_setting('ac21.step_8', true), '')::jsonb->'message'->>'id')::uuid
    AND event.streak_position = 2 AND event.points = 1 AND points.amount = 1
    AND event.operator_id = 'ac210027-1127-4a21-8000-000000000103'
) AND (
  SELECT count(*) = 1 FROM public.operator_score_events event
  WHERE event.message_id = (NULLIF(current_setting('ac21.step_8', true), '')::jsonb->'message'->>'id')::uuid
), 'The second reply after the ordered Client message earns exactly one point');

SELECT * FROM finish();
ROLLBACK;
