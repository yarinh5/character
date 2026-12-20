BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

SELECT ok(NOT EXISTS (SELECT FROM pg_publication_tables WHERE pubname='supabase_realtime'
  AND schemaname='public' AND tablename='notifications'), 'Bell rows do not queue ahead of chat messages');
SELECT ok(EXISTS (SELECT FROM pg_publication_tables WHERE pubname='supabase_realtime'
  AND schemaname='public' AND tablename='messages'), 'Message replication stays enabled');
INSERT INTO public.notifications(user_id,type,title,body)
SELECT 'a7000000-0000-4000-8000-000000000001','new_message','Test','Private text'
FROM generate_series(1,3);
UPDATE public.notifications SET is_read=true WHERE user_id='a7000000-0000-4000-8000-000000000001';
SELECT is(count(*),3::bigint,'No rows collapsed in the inbox') FROM public.notifications
WHERE user_id='a7000000-0000-4000-8000-000000000001' AND is_read;
SELECT is(array_agg(event ORDER BY event), ARRAY['INSERT','UPDATE']::text[],
  'One private signal per statement and owner; no content in the payload')
FROM realtime.messages WHERE topic='notif-a7000000-0000-4000-8000-000000000001'
  AND private AND extension='broadcast' AND payload - 'id' = '{}'::jsonb;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"role":"authenticated","sub":"a7000000-0000-4000-8000-000000000001"}';
SET LOCAL "realtime.topic" = 'notif-a7000000-0000-4000-8000-000000000001';
SELECT is(count(*),2::bigint,'Owner receives both signals') FROM realtime.messages
WHERE topic='notif-a7000000-0000-4000-8000-000000000001';
SET LOCAL "request.jwt.claims" = '{"role":"authenticated","sub":"a7000000-0000-4000-8000-000000000002"}';
SELECT is(count(*),0::bigint,'Foreign subscriber cannot read signals') FROM realtime.messages
WHERE topic='notif-a7000000-0000-4000-8000-000000000001';
RESET ROLE;
INSERT INTO auth.users (id,aud,role,email,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES ('a7000000-0000-4000-8000-000000000003','authenticated','authenticated','wp12-alerts@example.invalid',now(),'{}','{}');
DO $$
BEGIN
  FOR i IN 1..20 LOOP
    INSERT INTO public.notifications(user_id,type,title,link)
    VALUES ('a7000000-0000-4000-8000-000000000003',
      CASE WHEN i%2=0 THEN 'new_message' ELSE 'new_available' END, 'test', '/operator/chat/test');
  END LOOP;
END;
$$;
SELECT is(count(*),20::bigint,'Every queue notification remains in the inbox') FROM public.notifications
WHERE user_id='a7000000-0000-4000-8000-000000000003' AND title='test';
SELECT is(count(*),1::bigint,'Queue fan-out is bounded across separate insert statements')
FROM realtime.messages WHERE topic='notif-a7000000-0000-4000-8000-000000000003'
AND event='QUEUE' AND private AND extension='broadcast' AND payload - 'id' = '{}'::jsonb;

-- Replaying a semantic key must return the existing ID, not just suppress a row.
DO $test$
DECLARE
  _actor uuid := 'a7000000-0000-4000-8000-000000000003';
  _meta jsonb;
BEGIN
  FOR i IN 1..2 LOOP
    _meta := jsonb_build_object('dedupe_key', 'wp12-key-' || i);
    PERFORM public.create_notification(_actor, 'new_available', 'dedupe', _metadata => _meta);
    PERFORM private.create_analytics_event('new_available', _actor, 'operator', _metadata => _meta);
  END LOOP;
END;
$test$;
SELECT is(public.create_notification('a7000000-0000-4000-8000-000000000003',
    'new_available', 'dedupe', _metadata => '{"dedupe_key":"wp12-key-1"}'),
  (SELECT id FROM public.notifications WHERE user_id='a7000000-0000-4000-8000-000000000003'
    AND type='new_available' AND metadata->>'dedupe_key'='wp12-key-1'),
  'Inbox retry returns the same notification');
SELECT is(private.create_analytics_event('new_available',
    'a7000000-0000-4000-8000-000000000003', 'operator', _metadata => '{"dedupe_key":"wp12-key-1"}'),
  (SELECT id FROM public.analytics_events WHERE event_name='new_available'
    AND metadata->>'dedupe_key'='wp12-key-1'),
  'Analytics retry returns the same event');
SELECT is(count(*),2::bigint,'Distinct inbox keys stay distinct') FROM public.notifications
WHERE user_id='a7000000-0000-4000-8000-000000000003' AND title='dedupe';
SELECT is(count(*),2::bigint,'Distinct analytics keys stay distinct') FROM public.analytics_events
WHERE actor_user_id='a7000000-0000-4000-8000-000000000003' AND event_name='new_available';

-- Both event types are hints, not a second copy of chat content.
INSERT INTO public.characters(id,name,is_active,is_visible,availability_status)
VALUES ('a7000000-0000-4000-8000-000000000004','WP12 probe',true,true,'available');
INSERT INTO public.conversations(id,client_id,character_id,status)
VALUES ('a7000000-0000-4000-8000-000000000005','a7000000-0000-4000-8000-000000000003',
  'a7000000-0000-4000-8000-000000000004','open');
INSERT INTO public.messages(id,conversation_id,sender_type,sender_id,content)
VALUES ('a7000000-0000-4000-8000-000000000006','a7000000-0000-4000-8000-000000000005',
  'client','a7000000-0000-4000-8000-000000000003','Synthetic private text');
UPDATE public.messages SET is_read=true WHERE id='a7000000-0000-4000-8000-000000000006';
SET LOCAL "realtime.topic" = 'client-chat:a7000000-0000-4000-8000-000000000003:a7000000-0000-4000-8000-000000000005';
SELECT is(array_agg(event ORDER BY event),ARRAY['INSERT','UPDATE']::text[],
  'Only the message id is broadcast for inserts and updates')
FROM realtime.messages WHERE topic=realtime.topic() AND private AND extension='broadcast'
AND payload='{"id":"a7000000-0000-4000-8000-000000000006"}'::jsonb;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"role":"authenticated","sub":"a7000000-0000-4000-8000-000000000003"}';
SELECT is(count(*),2::bigint,'Owner can receive chat hints for the current topic')
FROM realtime.messages WHERE topic=realtime.topic();
SET LOCAL "request.jwt.claims" = '{"role":"authenticated","sub":"a7000000-0000-4000-8000-000000000002"}';
SELECT is(count(*),0::bigint,'Another subscriber cannot receive chat hints')
FROM realtime.messages WHERE topic=realtime.topic();
SET LOCAL "request.jwt.claims" = '{"role":"authenticated","sub":"a7000000-0000-4000-8000-000000000003"}';
SET LOCAL "realtime.topic" = 'client-chat:a7000000-0000-4000-8000-000000000003:a7000000-0000-4000-8000-000000000099';
SELECT is(count(*),0::bigint,'Different conversation topic cannot read the hints')
FROM realtime.messages WHERE topic='client-chat:a7000000-0000-4000-8000-000000000003:a7000000-0000-4000-8000-000000000005';
RESET ROLE;

-- Competing heartbeats must not wait for each other's rows after allocation.
WITH body AS (
  SELECT pg_get_functiondef('public.operator_heartbeat()'::regprocedure) AS def
), positions AS (
  SELECT strpos(def,'private.return_stale_work_items_to_new(_operator_id)') AS stale,
         strpos(def,'FOR NO KEY UPDATE') AS own_row,
         strpos(def,'private.allocate_new_conversations(50, _operator_id)') AS allocate
  FROM body
)
SELECT ok(stale > 0 AND stale < own_row AND own_row < allocate,
  'Heartbeat reserves its own row between stale-cycle recovery and cross-worker allocation')
FROM positions;
SELECT ok(
  (SELECT prosrc LIKE '%FOR UPDATE OF conversation SKIP LOCKED%'
      AND prosrc LIKE '%FOR UPDATE OF operator SKIP LOCKED%'
   FROM pg_proc WHERE oid='private.allocate_new_conversations(integer,uuid)'::regprocedure),
  'Allocator never waits on another heartbeat owner or a locked conversation');
SELECT * FROM finish();
ROLLBACK;
