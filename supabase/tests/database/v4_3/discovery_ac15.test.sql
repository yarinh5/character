BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

-- Isolated synthetic fixture, using the same profile trigger as discovery_multi_interest.
INSERT INTO auth.users (
  id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) VALUES (
  '00000000-0000-4000-8000-000000071001', 'authenticated', 'authenticated',
  'discovery-ac15@example.invalid', 'x', now(), '{}', '{}', now(), now()
);
INSERT INTO public.characters (
  id, name, interests, fictional_age, full_description, short_description, is_active, is_visible
) VALUES
  ('00000000-0000-4000-8000-000000071002', 'Padded', ARRAY['  Live MusicAC15  '], 81,
   repeat('a', 170), repeat('a', 159) || chr(8230), TRUE, TRUE),
  ('00000000-0000-4000-8000-000000071003', 'Legacy', ARRAY['other'], 82,
   'Live MusicAC15', 'Handwritten summary', TRUE, TRUE);

SELECT ok((SELECT short_description_generated FROM public.characters
  WHERE id = '00000000-0000-4000-8000-000000071002'), 'A new bounded preview is marked generated');
UPDATE public.characters SET full_description = 'Changed bio'
WHERE id = '00000000-0000-4000-8000-000000071003';
SELECT ok((SELECT NOT short_description_generated AND short_description = 'Handwritten summary'
  FROM public.characters WHERE id = '00000000-0000-4000-8000-000000071003'),
  'A distinct summary remains independent on a bio-only edit');
UPDATE public.characters SET short_description = 'Changed bio'
WHERE id = '00000000-0000-4000-8000-000000071003';
SELECT ok((SELECT short_description_generated FROM public.characters
  WHERE id = '00000000-0000-4000-8000-000000071003'), 'An explicitly regenerated preview can follow later edits');

SELECT throws_ok($$INSERT INTO public.characters (name, interests)
  VALUES ('Too long', ARRAY[repeat('x', 81)])$$,
  'P0001', 'invalid_discovery_interest', 'New tags must be filterable');
SELECT throws_ok($$UPDATE public.characters SET interests = ARRAY['art', repeat('x', 81)]
  WHERE id = '00000000-0000-4000-8000-000000071003'$$,
  'P0001', 'invalid_discovery_interest', 'Adding an unfilterable tag is rejected');
UPDATE public.characters SET interests = ARRAY[repeat('x', 80)]
WHERE id = '00000000-0000-4000-8000-000000071003';

SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000071001';
SET LOCAL ROLE authenticated;
SELECT is((SELECT name FROM public.get_discovery_card('{"interest":"live musicac15","min_age":30}')),
  'Padded', 'Open upper age includes 81 with a trimmed stored multiword tag');
SELECT is((SELECT count(*) FROM public.get_discovery_card('{"interest":"live musicac15","max_age":79}')),
  0::bigint, 'A finite upper age still filters');
SELECT is((SELECT count(*) FROM public.get_discovery_card('{"interest":"musicac15"}')),
  0::bigint, 'Internal word boundaries do not split tags');
SELECT is((SELECT name FROM public.get_discovery_card('{"interests":["art-ac15","live musicac15"]}')),
  'Padded', 'One padded overlap out of two');
SELECT is((SELECT name FROM public.get_discovery_card('{"interests":["art-ac15","LIVE MUSICAC15","books-ac15"]}')),
  'Padded', 'One padded overlap out of three');
SELECT is((SELECT name FROM public.get_discovery_card('{"interests":["art-ac15","travel-ac15","books-ac15","live musicac15"]}')),
  'Padded', 'Four choices work without a cap');
SELECT is((SELECT name FROM public.get_discovery_card(jsonb_build_object('interest', repeat('x', 80)))),
  'Legacy', 'The existing 80-character boundary is inclusive');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
