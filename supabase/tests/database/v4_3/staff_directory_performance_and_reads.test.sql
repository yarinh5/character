BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

INSERT INTO auth.users (id,aud,role,email,raw_app_meta_data,raw_user_meta_data)
SELECT md5('directory-user-' || n)::uuid, 'authenticated','authenticated',
       'directory-staff-' || n || '@example.invalid','{}','{}' FROM generate_series(1,5) n;
INSERT INTO public.user_roles (user_id,role) VALUES
  (md5('directory-user-1')::uuid,'operator'),(md5('directory-user-2')::uuid,'admin'),
  (md5('directory-user-5')::uuid,'operator');
INSERT INTO public.operators (id,user_id,full_name,is_active,availability_status,presence_status)
SELECT md5('directory-operator-' || n)::uuid,md5('directory-user-' || n)::uuid,
       'Directory staff ' || n,true,'available','online' FROM unnest(ARRAY[1,5]) n;
UPDATE public.profiles SET display_name = 'A20 Oldest client' WHERE user_id = md5('directory-user-4')::uuid;
INSERT INTO public.discovery_cities (id,slug,display_name_he) VALUES
  (md5('directory-city')::uuid, 'directory-staff-old-city', 'A20 Oldest City');
UPDATE public.client_profiles SET city_id = md5('directory-city')::uuid, computed_age = 67
  WHERE user_id = md5('directory-user-4')::uuid;
INSERT INTO public.characters (id,name,is_active,is_visible,availability_status)
SELECT md5('directory-char-' || n)::uuid,'A20 staff character ' || n,true,true,'available'
FROM generate_series(1,305) n;
INSERT INTO public.character_operator_assignments (character_id,operator_id)
SELECT md5('directory-char-' || n)::uuid,md5('directory-operator-1')::uuid FROM generate_series(1,305) n;
INSERT INTO public.conversations (id, client_id, character_id, status, last_message_at)
SELECT md5('directory-chat-' || n)::uuid,
       md5('directory-user-' || CASE WHEN n = 305 THEN 4 ELSE 3 END)::uuid,
       md5('directory-char-' || n)::uuid,'open',CASE WHEN n < 304 THEN '2026-01-01'::timestamptz END
FROM generate_series(1,305) n;

CREATE FUNCTION pg_temp.directory_page_after(_cursor uuid)
RETURNS uuid[] LANGUAGE sql AS $$
  SELECT ARRAY(SELECT page.conversation_id
    FROM public.get_staff_conversation_directory_page(true, _before_id => _cursor,
      _before_activity => (SELECT c.last_message_at FROM public.conversations c WHERE c.id = _cursor)) page
    LIMIT 50)
$$;

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.jwt.claim.sub', md5('directory-user-1')::uuid::text, true);
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT results_eq($$SELECT conversation_id FROM public.get_staff_conversation_directory_page(true,'A20 Oldest client')$$,
  $$VALUES (md5('directory-chat-305')::uuid)$$,'assigned operator finds the client beyond 300');
SELECT results_eq($$SELECT conversation_id FROM public.get_staff_conversation_directory_page(true,'oldest city')$$,
  $$VALUES (md5('directory-chat-305')::uuid)$$,'city search includes older conversations');
SELECT results_eq($$SELECT conversation_id FROM public.get_staff_conversation_directory_page(true,'67')$$,
  $$VALUES (md5('directory-chat-305')::uuid)$$,'age search includes older conversations');
SELECT is((SELECT count(*) FROM public.get_staff_conversation_directory_page(true)),51::bigint,'bounded page plus lookahead');
SELECT is((WITH first_page AS (
  SELECT conversation_id FROM public.get_staff_conversation_directory_page(true) LIMIT 50
), next_page AS (
  SELECT conversation_id FROM public.get_staff_conversation_directory_page(true, _before_activity => '2026-01-01',
    _before_id => (SELECT conversation_id FROM first_page ORDER BY conversation_id LIMIT 1))
) SELECT count(*) FROM first_page JOIN next_page USING (conversation_id)),0::bigint,'equal-time pages do not overlap');
SELECT results_eq($$SELECT conversation_id FROM public.get_staff_conversation_directory_page(true,
  _before_id => greatest(md5('directory-chat-304')::uuid,md5('directory-chat-305')::uuid))$$,
  $$VALUES (least(md5('directory-chat-304')::uuid,md5('directory-chat-305')::uuid))$$,'cursor advances through null timestamps');
SELECT results_eq($$
  WITH RECURSIVE pages(ids) AS (
    SELECT pg_temp.directory_page_after(NULL)
    UNION ALL
    SELECT pg_temp.directory_page_after(ids[50]) FROM pages WHERE cardinality(ids) = 50
  )
  SELECT count(*), count(DISTINCT conversation_id)
  FROM pages CROSS JOIN LATERAL unnest(ids) AS item(conversation_id)
$$,$$VALUES (305::bigint,305::bigint)$$,'all 305 authorized rows appear once across normal pages and the projection batch boundary');
SELECT throws_like($$SELECT * FROM public.get_staff_conversation_directory_page(false)$$,
  'admin_required','an operator cannot read the admin directory');
SELECT set_config('request.jwt.claim.sub', md5('directory-user-5')::uuid::text, true);
SELECT set_config('request.headers', set_config('fixture.worker_2', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT is((SELECT count(*) FROM public.get_staff_conversation_directory_page(true,'A20 Oldest client')),0::bigint,
  'another operator cannot discover the matching unassigned client');
SELECT is((SELECT count(*) FROM public.get_staff_conversation_directory_page(true)),0::bigint,
  'the batched unfiltered directory has no rows for a staff member without assignments');
SELECT set_config('request.jwt.claim.sub', md5('directory-user-2')::uuid::text, true);
SET LOCAL request.headers = '{}';
SELECT results_eq($$SELECT conversation_id FROM public.get_staff_conversation_directory_page(false,'A20 Oldest client')$$,
  $$VALUES (md5('directory-chat-305')::uuid)$$,'admin finds the client beyond 200');
RESET ROLE;

INSERT INTO public.operator_score_events (operator_id,user_id,conversation_id,points,period_month,reason)
SELECT md5('directory-operator-1')::uuid,md5('directory-user-1')::uuid,md5('directory-chat-1')::uuid,
       1,date_trunc('month',current_date)::date,kind FROM unnest(ARRAY['operator_message','operator_sticker']) kind;
INSERT INTO public.operator_point_transactions (operator_id,amount,balance_after,event_type,reason) VALUES
  (md5('directory-operator-1')::uuid,4.5,6.5,'gift_pool','synthetic gift'),
  (md5('directory-operator-1')::uuid,7,13.5,'admin_adjustment','synthetic addition'),
  (md5('directory-operator-1')::uuid,-2,11.5,'correction','synthetic correction');
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', md5('directory-user-1')::uuid::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT results_eq($$SELECT points,scored_messages FROM public.get_operator_performance_months(
  md5('directory-operator-1')::uuid,date_trunc('month',current_date)::date)$$,
  $$VALUES (13.5::numeric,2::bigint)$$,'gift, adjustment and correction are separate from qualifying replies');
SELECT set_config('request.jwt.claim.sub', md5('directory-user-5')::uuid::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT is((SELECT count(*) FROM public.get_operator_performance_months(md5('directory-operator-1')::uuid,
  date_trunc('month',current_date)::date)),0::bigint,'another operator cannot read the first operator’s totals');
RESET ROLE;

INSERT INTO public.messages (id,conversation_id,sender_type,sender_id,content)
VALUES (md5('directory-read-message')::uuid, md5('directory-chat-1')::uuid, 'client',
        md5('directory-user-3')::uuid,'Synthetic unread');
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', md5('directory-user-1')::uuid::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT is((SELECT unread_count FROM public.get_my_conversation_unread_counts(ARRAY[md5('directory-chat-1')::uuid])),
  1,'incoming message starts unread');
SELECT public.mark_conversation_read(md5('directory-chat-1')::uuid,'operator');
SELECT is((SELECT unread_count FROM public.get_my_conversation_unread_counts(ARRAY[md5('directory-chat-1')::uuid])),
  0,'read receipt clears the inbox count');
SELECT public.touch_active_conversation(md5('directory-chat-1')::uuid,'operator');
RESET ROLE;
SELECT is(public.create_notification(md5('directory-user-1')::uuid,'new_message','Synthetic live chat',
  NULL,NULL,md5('directory-chat-1')::uuid),NULL::uuid,'open chat suppresses its notification');
SET LOCAL ROLE authenticated;
SELECT public.leave_active_conversation(md5('directory-chat-1')::uuid);
RESET ROLE;
SELECT ok(NOT EXISTS (SELECT FROM public.user_active_conversations WHERE user_id = md5('directory-user-1')::uuid),
 'leaving the conversation removes the suppression row');
SELECT * FROM finish();
ROLLBACK;
