-- Keep v4 validation and hashes for existing clients and in-flight single-interest swipes.
ALTER FUNCTION private.normalize_discovery_filters(JSONB) RENAME TO normalize_discovery_filters_v4;

CREATE FUNCTION private.discovery_request(_filters JSONB)
RETURNS TABLE (
  filter_hash TEXT, min_age INTEGER, max_age INTEGER, city_id UUID,
  terms TEXT[], match_all BOOLEAN, suggestions BOOLEAN
)
LANGUAGE plpgsql
SET search_path = pg_catalog, public, private, pg_temp
AS $$
DECLARE
  _input JSONB := COALESCE(_filters, '{}'::JSONB);
  _legacy JSONB;
  _relation TEXT := _input ->> 'interest_match';
BEGIN
  IF jsonb_typeof(_input) <> 'object' THEN
    RAISE EXCEPTION 'invalid_discovery_filters';
  END IF;
  _legacy := _input - 'interests' - 'interest_match' - 'suggestions';
  suggestions := _input ? 'suggestions';
  IF suggestions AND (
    _input -> 'suggestions' <> 'true'::JSONB
    OR _input - 'suggestions' - 'favorites_only' - 'recycled_only' <> '{}'::JSONB
    OR COALESCE(_input -> 'favorites_only', 'false'::JSONB) <> 'false'::JSONB
    OR COALESCE(_input -> 'recycled_only', 'false'::JSONB) <> 'false'::JSONB
  ) THEN
    RAISE EXCEPTION 'invalid_discovery_suggestions';
  END IF;

  terms := ARRAY[]::TEXT[];
  IF _input ? 'interests' THEN
    IF _input ->> 'interest' IS NOT NULL OR jsonb_typeof(_input -> 'interests') <> 'array' THEN
      RAISE EXCEPTION 'invalid_discovery_interest';
    END IF;
    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(_input -> 'interests') tag(value)
      WHERE jsonb_typeof(tag.value) <> 'string'
        OR char_length(lower(btrim(tag.value #>> '{}'))) NOT BETWEEN 1 AND 80
    ) THEN
      RAISE EXCEPTION 'invalid_discovery_interest';
    END IF;
    terms := ARRAY(
      SELECT DISTINCT lower(btrim(tag.value)) COLLATE "C"
      FROM jsonb_array_elements_text(_input -> 'interests') tag(value)
      ORDER BY 1
    );
    IF cardinality(terms) = 1 THEN
      _legacy := _legacy || jsonb_build_object('interest', terms[1]);
    END IF;
  ELSIF _input ->> 'interest' IS NOT NULL THEN
    terms := ARRAY[lower(btrim(_input ->> 'interest'))];
  END IF;

  IF (_input ? 'interest_match' AND NOT (_input ? 'interests'))
    OR ((_input ? 'interest_match' OR cardinality(terms) > 1)
        AND COALESCE(_relation, '') NOT IN ('any', 'all')) THEN
    RAISE EXCEPTION 'invalid_discovery_interest_match';
  END IF;
  match_all := cardinality(terms) > 1 AND _relation = 'all';

  SELECT n.filter_hash, n.min_age, n.max_age, n.city_id
  INTO filter_hash, min_age, max_age, city_id
  FROM private.normalize_discovery_filters_v4(_legacy) n;

  IF suggestions THEN
    filter_hash := 'suggestions:v1';
  ELSIF cardinality(terms) > 1 THEN
    filter_hash := 'v5:' || md5(jsonb_build_array(filter_hash, terms, _relation)::TEXT);
  END IF;
  RETURN NEXT;
END;
$$;

-- set_character_swipe continues to validate ownership, the same canonical hash and the open item.
CREATE FUNCTION private.normalize_discovery_filters(_filters JSONB)
RETURNS TABLE (filter_hash TEXT, min_age INTEGER, max_age INTEGER, city_id UUID)
LANGUAGE SQL
SET search_path = pg_catalog, public, private, pg_temp
AS $$
  SELECT n.filter_hash, n.min_age, n.max_age, n.city_id
  FROM private.discovery_request(_filters) n;
$$;

REVOKE ALL ON FUNCTION private.discovery_request(JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.normalize_discovery_filters(JSONB) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_discovery_characters(_filters JSONB DEFAULT '{}'::JSONB)
RETURNS TABLE (
  id UUID,
  name TEXT,
  avatar_url TEXT,
  fictional_age INTEGER,
  short_description TEXT,
  category TEXT,
  interests TEXT[],
  availability_status public.availability_status,
  created_at TIMESTAMPTZ,
  cycle_id UUID,
  cycle_number INTEGER,
  is_liked BOOLEAN,
  is_favorite BOOLEAN,
  conversation_id UUID,
  is_recycled BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, pg_temp
AS $$
DECLARE
  _client UUID := auth.uid();
  _request RECORD;
  _origin UUID;
  _distance INTEGER;
  _favorites BOOLEAN;
  _seen BOOLEAN;
  _cycle UUID;
  _number INTEGER;
  _next_cycle UUID := gen_random_uuid();
  _candidate UUID;
  _pending BOOLEAN;
  _exhausted BOOLEAN;
  _recycled BOOLEAN;
BEGIN
  IF _client IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;
  PERFORM private.ensure_active_client(_client);
  SELECT * INTO _request FROM private.discovery_request(_filters);
  _distance := (_filters ->> 'max_distance_km')::INTEGER;
  _favorites := COALESCE((_filters ->> 'favorites_only')::BOOLEAN, FALSE);
  _seen := COALESCE((_filters ->> 'recycled_only')::BOOLEAN, FALSE);
  SELECT p.city_id INTO _origin FROM public.client_profiles p WHERE p.user_id = _client;

  PERFORM pg_advisory_xact_lock(hashtext(_client::TEXT), hashtext(_request.filter_hash));
  SELECT d.id, d.cycle_number INTO _cycle, _number
  FROM public.client_discovery_cycles d
  WHERE d.client_id = _client AND d.filter_hash = _request.filter_hash AND d.completed_at IS NULL
  FOR UPDATE;

  -- Filter before recording a view. Pending, unused and consumed rows sort in that order.
  -- A consumed winner proves true exhaustion; no winner must leave history untouched.
  SELECT c.id, i.character_id IS NOT NULL AND i.action IS NULL, i.action IS NOT NULL,
         CASE WHEN i.character_id IS NOT NULL AND i.action IS NULL THEN i.is_recycled
              ELSE COALESCE(p.shown_count, 0) > 0 END
  INTO _candidate, _pending, _exhausted, _recycled
  FROM public.characters c
  LEFT JOIN public.client_character_preferences p
    ON p.client_id = _client AND p.character_id = c.id
  LEFT JOIN public.client_discovery_cycle_items i
    ON i.cycle_id = _cycle AND i.character_id = c.id
  WHERE c.is_active IS TRUE AND c.is_visible IS TRUE
    -- Only exact decks recycle. Suggestions can resume when more stock becomes eligible.
    AND (NOT _request.suggestions OR i.action IS NULL)
    AND (_request.city_id IS NULL OR c.discovery_city_id = _request.city_id)
    AND (_request.min_age IS NULL OR c.fictional_age >= _request.min_age)
    AND (_request.max_age IS NULL OR c.fictional_age <= _request.max_age)
    AND (_distance IS NULL OR private.discovery_distance_km(_origin, c.discovery_city_id) <= _distance)
    AND (NOT _favorites OR p.is_favorite IS TRUE)
    AND (NOT _seen OR p.shown_count > 0)
    AND (cardinality(_request.terms) = 0 OR CASE WHEN _request.match_all THEN
      ARRAY(SELECT lower(t.value) FROM unnest(c.interests) t(value)) @> _request.terms
    ELSE
      ARRAY(SELECT lower(t.value) FROM unnest(c.interests) t(value)) && _request.terms
    END)
  ORDER BY
    CASE WHEN i.character_id IS NULL THEN 1 WHEN i.action IS NULL THEN 0 ELSE 2 END,
    CASE WHEN COALESCE(p.shown_count, 0) = 0 THEN 0 ELSE 1 END,
    CASE WHEN COALESCE(p.shown_count, 0) = 0 THEN c.created_at END DESC NULLS LAST,
    md5((CASE WHEN _cycle IS NULL OR i.action IS NOT NULL THEN _next_cycle ELSE _cycle END)::TEXT
      || ':' || c.id::TEXT)
  LIMIT 1
  FOR SHARE OF c;

  IF NOT FOUND THEN RETURN; END IF;

  IF NOT _pending THEN
    IF _cycle IS NOT NULL THEN
      UPDATE public.client_discovery_cycle_items i SET action = 'expired', acted_at = now()
      WHERE i.cycle_id = _cycle AND i.action IS NULL;
    END IF;
    IF _exhausted THEN
      UPDATE public.client_discovery_cycles d SET completed_at = now() WHERE d.id = _cycle;
    END IF;

    IF _cycle IS NULL OR _exhausted THEN
      SELECT COALESCE(max(d.cycle_number), 0) + 1 INTO _number
      FROM public.client_discovery_cycles d
      WHERE d.client_id = _client AND d.filter_hash = _request.filter_hash;
      _cycle := _next_cycle;
      INSERT INTO public.client_discovery_cycles (id, client_id, filter_hash, cycle_number)
      VALUES (_cycle, _client, _request.filter_hash, _number);
    END IF;

    INSERT INTO public.client_character_preferences AS p (client_id, character_id, last_seen_at, shown_count)
    VALUES (_client, _candidate, now(), 1)
    ON CONFLICT (client_id, character_id) DO UPDATE
    SET last_seen_at = EXCLUDED.last_seen_at, shown_count = p.shown_count + 1;
    INSERT INTO public.client_discovery_cycle_items (cycle_id, character_id, is_recycled)
    VALUES (_cycle, _candidate, _recycled);
  END IF;

  RETURN QUERY
  SELECT c.id, c.name, c.avatar_url, c.fictional_age,
         CASE WHEN c.short_description IS NULL OR c.short_description ~ '^[[:space:]]*$'
              THEN left(c.full_description, 160) ELSE c.short_description END,
         c.category, c.interests, private.character_live_availability(c.id, c.availability_status),
         c.created_at, _cycle, _number, p.liked_at IS NOT NULL, COALESCE(p.is_favorite, FALSE),
         (
           SELECT v.id FROM public.conversations v
           WHERE v.client_id = _client AND v.character_id = c.id
             AND v.status <> 'closed'::public.conversation_status AND v.client_hidden_at IS NULL
           ORDER BY v.updated_at DESC LIMIT 1
         ), _recycled
  FROM public.characters c
  LEFT JOIN public.client_character_preferences p ON p.client_id = _client AND p.character_id = c.id
  WHERE c.id = _candidate AND c.is_active IS TRUE AND c.is_visible IS TRUE;
END;
$$;
