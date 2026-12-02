BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(2);

INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT user_id, 'authenticated', 'authenticated', email, 'offline-test', clock_timestamp(),
  '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb,
  clock_timestamp(), clock_timestamp()
FROM (VALUES
  ('00000000-0000-4000-8000-000000099001'::uuid, 'allocation-operator@example.invalid')
) AS users(user_id, email);
INSERT INTO auth.users (id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT ('00000000-0000-4000-8000-' || lpad((99100 + n)::text, 12, '0'))::uuid,
  'authenticated', 'authenticated', 'allocation-client-' || n || '@example.invalid',
  'offline-test', clock_timestamp(),
  '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb,
  clock_timestamp(), clock_timestamp()
FROM generate_series(1, 51) AS n;

INSERT INTO public.user_roles (user_id, role)
VALUES ('00000000-0000-4000-8000-000000099001', 'operator');
INSERT INTO public.operators (
  id, user_id, full_name, is_active, availability_status, presence_status, last_seen_at
) VALUES (
  '00000000-0000-4000-8000-000000099101',
  '00000000-0000-4000-8000-000000099001',
  'Allocation window worker', TRUE, 'available', 'online', clock_timestamp()
);
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES
  ('00000000-0000-4000-8000-000000099201', 'No assigned worker', TRUE, TRUE, 'available'),
  ('00000000-0000-4000-8000-000000099202', 'Assigned worker', TRUE, TRUE, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES ('00000000-0000-4000-8000-000000099202', '00000000-0000-4000-8000-000000099101');

INSERT INTO public.conversations (id, client_id, character_id, status)
SELECT ('00000000-0000-4000-8000-' || lpad((99300 + n)::text, 12, '0'))::uuid,
  ('00000000-0000-4000-8000-' || lpad((99100 + n)::text, 12, '0'))::uuid,
  CASE WHEN n <= 50 THEN '00000000-0000-4000-8000-000000099201'::uuid
       ELSE '00000000-0000-4000-8000-000000099202'::uuid END,
  'open'::public.conversation_status
FROM generate_series(1, 51) AS n;
INSERT INTO public.messages (id, conversation_id, sender_type, sender_id, content, created_at)
SELECT ('00000000-0000-4000-8000-' || lpad((99400 + n)::text, 12, '0'))::uuid,
  ('00000000-0000-4000-8000-' || lpad((99300 + n)::text, 12, '0'))::uuid,
  'client'::public.sender_type,
  ('00000000-0000-4000-8000-' || lpad((99100 + n)::text, 12, '0'))::uuid,
  'Allocation request ' || n,
  clock_timestamp() - make_interval(secs => 120 - n)
FROM generate_series(1, 51) AS n;

SELECT is(private.allocate_new_conversations(50), 1,
  'Eligible conversation after 50 ineligible conversations is still assigned');
SELECT is((SELECT assigned_operator_id FROM public.conversations
  WHERE id = '00000000-0000-4000-8000-000000099351'),
  '00000000-0000-4000-8000-000000099101'::uuid,
  'Assignment is given to the eligible worker');
ROLLBACK;
