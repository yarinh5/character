BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

-- Isolated synthetic database, like WP04: the auth trigger owns both profiles and the client role.
INSERT INTO auth.users (
  id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) VALUES (
  '00000000-0000-4000-8000-000000070001', 'authenticated', 'authenticated',
  't07-discovery@example.invalid', 'x', now(), '{}', '{}', now(), now()
);
INSERT INTO public.discovery_cities (id, slug, display_name_he, latitude, longitude) VALUES
  ('00000000-0000-4000-8000-000000070101', 't07-origin', 'Origin', 0, 0),
  ('00000000-0000-4000-8000-000000070102', 't07-edge', 'Edge', 0, 0.09),
  ('00000000-0000-4000-8000-000000070103', 't07-unknown', 'Unknown', NULL, NULL);
UPDATE public.client_profiles SET city_id = '00000000-0000-4000-8000-000000070101'
WHERE user_id = '00000000-0000-4000-8000-000000070001';
INSERT INTO public.characters (id, name, interests, is_active, is_visible) VALUES
  ('00000000-0000-4000-8000-000000070303', 'Hidden', ARRAY['art','music'], TRUE, FALSE),
  ('00000000-0000-4000-8000-000000070304', 'Inactive', ARRAY['art','music'], FALSE, TRUE);

SELECT is((SELECT filter_hash FROM private.normalize_discovery_filters('{"interests":[]}')),
  (SELECT filter_hash FROM private.normalize_discovery_filters('{}')),
  'An empty list retains the unfiltered cycle');
SELECT is((SELECT filter_hash FROM private.normalize_discovery_filters('{"interests":[" MUSIC ","music"]}')),
  (SELECT filter_hash FROM private.normalize_discovery_filters('{"interest":"music"}')),
  'One distinct term uses the old single-interest cycle');
SELECT ok(NOT has_function_privilege('anon', 'public.get_discovery_characters(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.get_discovery_characters_base(jsonb)', 'EXECUTE'),
  'No unauthenticated discovery or direct access to the old selector');
SELECT ok(NOT has_function_privilege('anon', 'public.get_discovery_card(jsonb,integer)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'private.discovery_request(jsonb)', 'EXECUTE'),
  'No anonymous cards or direct client access to request normalization');
SELECT is((SELECT filter_hash FROM private.normalize_discovery_filters('{"interests":["music","art"]}')),
  (SELECT filter_hash FROM private.normalize_discovery_filters('{"interests":["art","music"],"interest_match":"any"}')),
  'Omitting the relation defaults to the existing ANY cycle');

SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000070001';
SET LOCAL "t07.broad" = '{"suggestions":true,"favorites_only":false}';
SET LOCAL "t07.art" = '{"interests":[" ART ","absent","art"]}';
SET LOCAL "t07.either" = '{"interests":["music","art"],"interest_match":"any"}';
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM public.get_discovery_characters(current_setting('t07.broad')::jsonb)),
  0::bigint, 'No visible stock: even suggestions exclude hidden and inactive cards');
SELECT is((SELECT count(*) FROM public.get_discovery_card(current_setting('t07.broad')::jsonb, 9)),
  0::bigint, 'Card projection also excludes hidden and inactive stock');
SELECT throws_ok($$SELECT public.get_discovery_characters('{"interests":["music","art"],"interest_match":"all"}')$$,
  'P0001', 'invalid_discovery_interest_match', 'ALL is not a supported relation');
SELECT throws_ok($$SELECT public.get_discovery_card('{"recycled_only":true}')$$,
  'P0001', 'unsupported_discovery_filter', 'Card requests cannot select by prior views');
SELECT throws_ok($$SELECT public.get_discovery_card('{}', 9)$$,
  'P0001', 'invalid_discovery_suggestions', 'A label radius cannot bypass an exact filter');
SELECT throws_ok($$SELECT public.get_discovery_card('{"suggestions":true}', 0)$$,
  'P0001', 'discovery_distance_out_of_range', 'Invalid radius rejected before recording a view');
SELECT throws_ok($$SELECT public.get_discovery_characters('{"interests":["a",2],"interest_match":"any"}')$$,
  'P0001', 'invalid_discovery_interest', 'Terms must be strings');
SELECT throws_ok($$SELECT public.get_discovery_characters('{"interest":"a","interests":["b"]}')$$,
  'P0001', 'invalid_discovery_interest', 'Conflicting legacy and list choices are not discarded');
SELECT throws_ok($$SELECT public.get_discovery_characters('{"suggestions":true,"favorites_only":true}')$$,
  'P0001', 'invalid_discovery_suggestions', 'Suggestions cannot claim a favorites-only snapshot');
RESET ROLE;

INSERT INTO public.characters (
  id, name, discovery_city_id, interests, short_description, full_description,
  fictional_age, is_active, is_visible, created_at
) VALUES
  ('00000000-0000-4000-8000-000000070301', 'One', '00000000-0000-4000-8000-000000070103',
   ARRAY['Music'], 'Preview', 'Other text', 25, TRUE, TRUE, now()),
  ('00000000-0000-4000-8000-000000070302', 'Both', '00000000-0000-4000-8000-000000070102',
   ARRAY['ART','music'], '   ', repeat('b', 161), 30, TRUE, TRUE, now() - interval '1 minute');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM public.get_discovery_characters('{"favorites_only":true}')),
  0::bigint, 'An empty favorite list does not produce pretend favorites');
SELECT is((SELECT count(*) FROM public.get_discovery_characters('{"recycled_only":true}')),
  0::bigint, 'An unseen deck does not manufacture prior views');
SELECT is((SELECT count(*) FROM public.get_discovery_characters(
  '{"interests":["absent","other"],"interest_match":"any"}')), 0::bigint, 'No overlap');
SELECT is((SELECT count(*) FROM public.get_discovery_characters(
  '{"city_id":"00000000-0000-4000-8000-000000070103","max_distance_km":1000}')),
  0::bigint, 'Unknown coordinates never pass a radius');
SELECT is((SELECT count(*) FROM public.get_discovery_characters(
  '{"city_id":"00000000-0000-4000-8000-000000070102","max_distance_km":9}')),
  0::bigint, 'Matching the city does not override a conflicting radius');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.client_discovery_cycles WHERE client_id = auth.uid()),
  0::bigint, 'Empty intersections create no cycles');
SET LOCAL ROLE authenticated;
SELECT set_config('t07.first', (SELECT to_jsonb(d)::text
  FROM public.get_discovery_card(current_setting('t07.art')::jsonb) d), true);
SELECT is(current_setting('t07.first')::jsonb->>'name', 'Both', 'One overlap suffices; no overlap is excluded');
SELECT is(current_setting('t07.first')::jsonb->>'short_description', repeat('b', 160),
  'Blank legacy preview uses only the first 160 public bio characters');
SELECT is((SELECT count(*) FROM public.client_character_preferences WHERE client_id = auth.uid()),
  1::bigint, 'Rejected candidates did not gain seen history');
SELECT is((SELECT d.cycle_id FROM public.get_discovery_characters(
  '{"interests":["absent","art"],"interest_match":"any"}') d),
  (current_setting('t07.first')::jsonb->>'cycle_id')::uuid, 'Reordering resumes the pending cycle');
SELECT throws_ok($$SELECT public.set_character_swipe(
  (current_setting('t07.first')::jsonb->>'id')::uuid,
  (current_setting('t07.first')::jsonb->>'cycle_id')::uuid,
  current_setting('t07.either')::jsonb, 'pass')$$,
  'P0001', 'stale_discovery_cycle', 'A different set of interests cannot swipe this card');
SELECT is(public.set_character_swipe(
  (current_setting('t07.first')::jsonb->>'id')::uuid,
  (current_setting('t07.first')::jsonb->>'cycle_id')::uuid,
  '{"interests":["absent","art"],"interest_match":"any"}', 'pass')->>'action',
  'pass', 'Equivalent reordered filters can swipe the card');
SELECT is((SELECT cycle_number FROM public.get_discovery_characters(current_setting('t07.art')::jsonb)),
  2, 'True exact exhaustion advances one cycle');
SELECT ok((SELECT d.name = 'One' AND NOT d.is_recycled AND d.short_description = 'Preview'
  FROM public.get_discovery_characters(current_setting('t07.either')::jsonb) d),
  'ANY accepts an unseen single overlap with unknown distance and preserves its short preview');
SELECT is((SELECT d.name FROM public.get_discovery_characters(
  '{"interest":"  Art  ","max_distance_km":10}') d), 'Both',
  'Legacy interest and inclusive distance boundary still match');
RESET ROLE;

UPDATE public.characters SET short_description = NULL
WHERE id = '00000000-0000-4000-8000-000000070301';
UPDATE public.characters SET is_visible = FALSE
WHERE id = '00000000-0000-4000-8000-000000070302';
SET LOCAL ROLE authenticated;
SELECT set_config('t07.alternative', (SELECT to_jsonb(d)::text
  FROM public.get_discovery_card(current_setting('t07.broad')::jsonb, 9) d), true);
SELECT ok(current_setting('t07.alternative')::jsonb @> '{"name":"One","is_favorite":false,"short_description":"Other text"}',
  'Suggestion ignores geography, preserves real flags and fills a null preview from the bio');
SELECT is(current_setting('t07.alternative')::jsonb->>'radius_status', 'unknown',
  'Missing coordinates do not imply outside the selected radius');
SELECT is(current_setting('t07.alternative')::jsonb - ARRAY[
    'id','name','avatar_url','fictional_age','short_description','category','interests',
    'availability_status','created_at','cycle_id','is_liked','is_favorite','conversation_id','radius_status'
  ], '{}'::jsonb, 'Card exposes no repeat indicators, coordinates, exact distance or internal details');
SELECT is((SELECT p.name FROM public.get_character_profile(
  (current_setting('t07.alternative')::jsonb->>'id')::uuid) p), 'One', 'Suggestion opens a real profile');
SELECT is(public.set_character_swipe(
  (current_setting('t07.alternative')::jsonb->>'id')::uuid,
  (current_setting('t07.alternative')::jsonb->>'cycle_id')::uuid,
  current_setting('t07.broad')::jsonb, 'like')->>'is_liked', 'true',
  'Suggestion Like uses its actual cycle');
SELECT is((SELECT count(*) FROM public.get_discovery_characters(current_setting('t07.broad')::jsonb)),
  0::bigint, 'No automatic rollover to the same suggestion');
SELECT is((SELECT count(*) FROM public.get_discovery_characters(current_setting('t07.broad')::jsonb)),
  0::bigint, 'Refreshing the exhausted suggestions cannot restart the loop');
RESET ROLE;
UPDATE public.characters SET is_visible = TRUE
WHERE id = '00000000-0000-4000-8000-000000070302';
SET LOCAL ROLE authenticated;
SELECT is((SELECT radius_status FROM public.get_discovery_card(current_setting('t07.broad')::jsonb, 9)),
  'outside', 'Newly visible stock outside the selected radius has a coarse label');
SELECT is((SELECT radius_status FROM public.get_discovery_card(current_setting('t07.broad')::jsonb, 10)),
  'within', 'The radius boundary is inclusive for labels as for exact selection');
SELECT ok((SELECT d.radius_status = 'not_selected' AND d.cycle_id =
    (current_setting('t07.alternative')::jsonb->>'cycle_id')::uuid
  FROM public.get_discovery_card(current_setting('t07.broad')::jsonb) d),
  'No radius makes no distance claim and label changes do not restart suggestions');
RESET ROLE;
UPDATE public.profiles SET status = 'blocked' WHERE user_id = '00000000-0000-4000-8000-000000070001';
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.get_discovery_characters('{"suggestions":true}')$$,
  'P0001', 'client_account_inactive', 'Broader suggestions retain business admission');
SELECT throws_ok($$SELECT public.get_discovery_card('{"suggestions":true}', 9)$$,
  'P0001', 'client_account_inactive', 'The label projection cannot bypass business admission');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
