BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(11);
INSERT INTO auth.users (id,aud,role,email,raw_app_meta_data,raw_user_meta_data)
SELECT md5('read-seq-user-' || n)::uuid, 'authenticated','authenticated',
  'read-seq-' || n || '@example.invalid','{}','{}' FROM generate_series(1,2) n;
INSERT INTO public.user_roles(user_id,role) VALUES (md5('read-seq-user-1')::uuid,'operator');
INSERT INTO public.operators(id,user_id,full_name,is_active,availability_status,presence_status)
VALUES (md5('read-seq-operator')::uuid,md5('read-seq-user-1')::uuid,
  'Read sequence worker',true,'available','online');
INSERT INTO public.characters(id,name,is_active,is_visible,availability_status)
VALUES (md5('read-seq-character')::uuid,'Read sequence character',true,true,'available');
INSERT INTO public.character_operator_assignments(character_id,operator_id)
VALUES (md5('read-seq-character')::uuid,md5('read-seq-operator')::uuid);
INSERT INTO public.conversations(id,client_id,character_id,status)
VALUES (md5('read-seq-chat')::uuid,md5('read-seq-user-2')::uuid,
  md5('read-seq-character')::uuid,'open');
INSERT INTO public.messages(id,conversation_id,sender_type,sender_id,content,created_at)
VALUES (md5('read-seq-1')::uuid,md5('read-seq-chat')::uuid,'client',
  md5('read-seq-user-2')::uuid,'Initial message','2026-01-02'::timestamptz);
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',md5('read-seq-user-1')::uuid::text,true);
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT public.mark_conversation_read(md5('read-seq-chat')::uuid,'operator');
SELECT is((SELECT unread_count FROM public.get_my_conversation_unread_counts(
  ARRAY[md5('read-seq-chat')::uuid])),0,'Initial message is read');
RESET ROLE;
INSERT INTO public.messages(id,conversation_id,sender_type,sender_id,content,created_at)
VALUES
  (md5('read-seq-2')::uuid,md5('read-seq-chat')::uuid,'client',
    md5('read-seq-user-2')::uuid,'Equal timestamp','2026-01-02'::timestamptz),
  (md5('read-seq-3')::uuid,md5('read-seq-chat')::uuid,'client',
    md5('read-seq-user-2')::uuid,'Earlier timestamp','2026-01-01'::timestamptz);
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',md5('read-seq-user-1')::uuid::text,true);
SELECT is((SELECT unread_count FROM public.get_my_conversation_unread_counts(
  ARRAY[md5('read-seq-chat')::uuid])),2,'Later inserts with equal or earlier timestamps remain unread');
SELECT is(public.get_conversation_read_summary(md5('read-seq-chat')::uuid)
  ->>'operator_has_seen_latest_client_message','false','Summary sees later insertion sequence');
SELECT public.mark_conversation_read(md5('read-seq-chat')::uuid,'operator',
  md5('read-seq-1')::uuid);
SELECT is((SELECT unread_count FROM public.get_my_conversation_unread_counts(
  ARRAY[md5('read-seq-chat')::uuid])),2,
  'An older displayed marker cannot acknowledge newer unseen messages');
SELECT is((SELECT count(*) FROM public.messages WHERE id IN
  (md5('read-seq-2')::uuid,md5('read-seq-3')::uuid) AND is_read IS FALSE),2::bigint,
  'Unseen message receipts remain unread');
SELECT public.mark_conversation_read(md5('read-seq-chat')::uuid,'operator',
  md5('read-seq-3')::uuid);
SELECT is((SELECT unread_count FROM public.get_my_conversation_unread_counts(
  ARRAY[md5('read-seq-chat')::uuid])),0,'Reading advances through both later inserts');
SELECT is(public.get_conversation_read_summary(md5('read-seq-chat')::uuid)
  ->>'operator_has_seen_latest_client_message','true','Summary follows the new read marker');
SELECT public.touch_active_conversation(md5('read-seq-chat')::uuid,'operator',
  md5('read-seq-view-1')::uuid);
SELECT public.touch_active_conversation(md5('read-seq-chat')::uuid,'operator',
  md5('read-seq-view-2')::uuid);
SELECT public.leave_active_conversation(md5('read-seq-chat')::uuid,md5('read-seq-view-1')::uuid);
SELECT is((SELECT count(*) FROM public.user_active_conversations
  WHERE user_id=md5('read-seq-user-1')::uuid
    AND conversation_id=md5('read-seq-chat')::uuid),1::bigint,
  'Leaving one browser view preserves notification suppression for the other');
SELECT public.leave_active_conversation(md5('read-seq-chat')::uuid,md5('read-seq-view-2')::uuid);
SELECT is((SELECT count(*) FROM public.user_active_conversations
  WHERE user_id=md5('read-seq-user-1')::uuid
    AND conversation_id=md5('read-seq-chat')::uuid),0::bigint,
  'Leaving the final view clears notification suppression');
SELECT public.set_conversation_presence(md5('read-seq-chat')::uuid,'operator','ignored',
  true,false,md5('read-seq-view-1')::uuid);
SELECT public.set_conversation_presence(md5('read-seq-chat')::uuid,'operator','ignored',
  true,true,md5('read-seq-view-2')::uuid);
SELECT public.set_conversation_presence(md5('read-seq-chat')::uuid,'operator','ignored',
  false,false,md5('read-seq-view-1')::uuid);
SELECT is((SELECT count(*) FROM public.get_conversation_presence(md5('read-seq-chat')::uuid)
  WHERE user_id=md5('read-seq-user-1')::uuid AND is_typing),1::bigint,
  'Presence and typing of another view survive the first view leaving');
SELECT public.set_conversation_presence(md5('read-seq-chat')::uuid,'operator','ignored',
  false,false,md5('read-seq-view-2')::uuid);
SELECT is((SELECT count(*) FROM public.get_conversation_presence(md5('read-seq-chat')::uuid)
  WHERE user_id=md5('read-seq-user-1')::uuid),0::bigint,
  'Final presence view leaving removes the aggregate');
ROLLBACK;
