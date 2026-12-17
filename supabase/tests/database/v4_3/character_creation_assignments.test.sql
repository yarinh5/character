BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

-- 1 is an Admin with a takeover actor, 2 and 3 are eligible workers.
-- 4 is inactive, 5 deleted, 6 blocked, 7 a client, 8 awaiting deletion,
-- 9 becomes a worker only after creation, 10 has an archived profile.
INSERT INTO auth.users (id, aud, role, email, raw_app_meta_data, raw_user_meta_data)
SELECT ('00000000-0000-4000-8000-00000023' || lpad(n::text, 4, '0'))::uuid,
  'authenticated', 'authenticated', 'r23-' || n || '@example.invalid', '{}', '{}'
FROM generate_series(1, 10) AS fixture(n);
INSERT INTO public.user_roles (user_id, role)
SELECT ('00000000-0000-4000-8000-00000023' || lpad(n::text, 4, '0'))::uuid,
  CASE WHEN n = 1 THEN 'admin' ELSE 'operator' END::public.app_role
FROM unnest(ARRAY[1,2,3,4,5,6,8,10]) AS fixture(n);
INSERT INTO public.operators (user_id, full_name, is_active, deleted_at, availability_status)
SELECT ('00000000-0000-4000-8000-00000023' || lpad(n::text, 4, '0'))::uuid,
  'R23 actor ' || n, n <> 4, CASE WHEN n = 5 THEN now() END,
  CASE WHEN n = 3 THEN 'offline' ELSE 'available' END::public.availability_status
FROM generate_series(1, 10) AS fixture(n) WHERE n <> 9;
UPDATE public.profiles SET status = 'blocked' WHERE user_id = '00000000-0000-4000-8000-000000230006';
UPDATE public.profiles SET pii_archived_at = now() WHERE user_id = '00000000-0000-4000-8000-000000230010';
INSERT INTO public.account_deletion_requests (user_id, idempotency_key, confirmed_at, status)
VALUES ('00000000-0000-4000-8000-000000230008', gen_random_uuid(), now(), 'cancellation_window');
INSERT INTO public.characters (id, name) VALUES ('00000000-0000-4000-8000-000000231001', 'R23 existing');

SELECT ok(NOT has_function_privilege('anon', 'public.admin_create_character(jsonb,boolean)', 'EXECUTE'),
  'Anonymous users have no execute grant');
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-000000230002"}';
SELECT throws_like($$SELECT * FROM public.admin_create_character('{"name":"R23 denied"}', true)$$,
  'admin_required', 'A worker cannot create and assign a character');
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-000000230001"}';
SELECT throws_like($$SELECT * FROM public.admin_create_character(
  '{"id":"00000000-0000-4000-8000-000000231001","name":"Existing"}', true)$$,
  'invalid_character_creation', 'The RPC cannot target an existing character');
SELECT throws_like($$SELECT * FROM public.admin_create_character('{"name":"R23 no choice"}', NULL)$$,
  'invalid_character_creation', 'A missing decision never grants access');
SELECT set_config('r23.created', id::text, true)
FROM public.admin_create_character(
  '{"name":"R23 assigned","fictional_age":29,"short_description":"Preview","full_description":"Full bio",
    "interests":["Music","Travel"],"is_visible":false,"availability_status":"busy"}', true);
SELECT set_config('r23.optout', id::text, true)
FROM public.admin_create_character('{"name":"R23 opt out"}', false);
RESET ROLE;

SELECT ok(EXISTS (SELECT 1 FROM public.characters
  WHERE id = current_setting('r23.created')::uuid AND name = 'R23 assigned'
    AND fictional_age = 29 AND short_description = 'Preview' AND full_description = 'Full bio'
    AND interests = ARRAY['Music','Travel'] AND NOT is_visible AND availability_status = 'busy'),
  'The returned id identifies the complete new character');
SELECT is((SELECT array_agg(op.user_id ORDER BY op.user_id)
  FROM public.character_operator_assignments a JOIN public.operators op ON op.id = a.operator_id
  WHERE a.character_id = current_setting('r23.created')::uuid
    AND op.user_id::text LIKE '00000000-0000-4000-8000-00000023%'),
  ARRAY['00000000-0000-4000-8000-000000230002','00000000-0000-4000-8000-000000230003']::uuid[],
  'Only eligible workers, including the offline one, receive one ordinary assignment each');
SELECT ok(EXISTS (SELECT 1 FROM public.characters WHERE id = current_setting('r23.optout')::uuid)
  AND NOT EXISTS (SELECT 1 FROM public.character_operator_assignments
    WHERE character_id = current_setting('r23.optout')::uuid),
  'Opt-out creates the character without any assignment');
SELECT is((SELECT count(*) FROM public.character_operator_assignments
  WHERE character_id = '00000000-0000-4000-8000-000000231001'), 0::bigint,
  'Pre-existing characters stay untouched');
SELECT ok(EXISTS (
  SELECT 1 FROM public.audit_logs log
  WHERE log.actor_user_id = '00000000-0000-4000-8000-000000230001'
    AND log.action = 'character.created' AND log.entity_id = current_setting('r23.created')
    AND log.metadata->>'assign_active_operators' = 'true'
    AND (log.metadata->>'assigned_count')::bigint = (
      SELECT count(*) FROM public.character_operator_assignments
      WHERE character_id = current_setting('r23.created')::uuid
    )
), 'Creation records the admin decision and actual assignment count');

DELETE FROM public.character_operator_assignments a USING public.operators op
WHERE a.operator_id = op.id AND op.user_id = '00000000-0000-4000-8000-000000230002'
  AND a.character_id = current_setting('r23.created')::uuid;
UPDATE public.operators SET is_active = true WHERE user_id = '00000000-0000-4000-8000-000000230004';
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-4000-8000-000000230009','operator');
INSERT INTO public.operators (user_id, full_name) VALUES ('00000000-0000-4000-8000-000000230009','R23 late');
SET LOCAL ROLE authenticated;
UPDATE public.characters SET name = 'R23 edited' WHERE id = current_setting('r23.created')::uuid;
SELECT set_config('r23.later', id::text, true)
FROM public.admin_create_character('{"name":"R23 later"}', true);
RESET ROLE;
SELECT is((SELECT name FROM public.characters WHERE id = current_setting('r23.created')::uuid),
  'R23 edited', 'The ordinary admin edit actually changed the original character');
SELECT is((SELECT array_agg(op.user_id ORDER BY op.user_id)
  FROM public.character_operator_assignments a JOIN public.operators op ON op.id = a.operator_id
  WHERE a.character_id = current_setting('r23.created')::uuid
    AND op.user_id::text LIKE '00000000-0000-4000-8000-00000023%'),
  ARRAY['00000000-0000-4000-8000-000000230003']::uuid[],
  'Ordinary edits, raw worker fixture writes and later character creation do not repopulate this character');
SELECT is((SELECT count(*) FROM public.character_operator_assignments a
  JOIN public.operators op ON op.id = a.operator_id
  WHERE a.character_id = current_setting('r23.later')::uuid
    AND op.user_id IN ('00000000-0000-4000-8000-000000230004','00000000-0000-4000-8000-000000230009')),
  2::bigint, 'A later creation uses its own current worker set');

CREATE FUNCTION pg_temp.reject_r23_assignment() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'synthetic_assignment_failure'; END;
$$;
CREATE TRIGGER reject_r23_assignment BEFORE INSERT ON public.character_operator_assignments
FOR EACH ROW EXECUTE FUNCTION pg_temp.reject_r23_assignment();
SET LOCAL ROLE authenticated;
SELECT throws_like($$SELECT * FROM public.admin_create_character('{"name":"R23 rollback"}', true)$$,
  'synthetic_assignment_failure', 'Failure to assign aborts creation');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.characters WHERE name IN ('R23 denied','R23 rollback','R23 no choice')),
  0::bigint, 'Neither a refused nor a failed creation leaves a character');
SELECT finish();
ROLLBACK;
