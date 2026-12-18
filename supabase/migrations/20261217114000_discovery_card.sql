-- Answer 15: selection and swipe validation share the existing canonical ANY hash.
ALTER FUNCTION private.discovery_request(JSONB) RENAME TO discovery_request_v5;

CREATE FUNCTION private.discovery_request(_filters JSONB)
RETURNS TABLE (
  filter_hash TEXT, min_age INTEGER, max_age INTEGER, city_id UUID,
  terms TEXT[], match_all BOOLEAN, suggestions BOOLEAN
)
LANGUAGE plpgsql
SET search_path = pg_catalog, public, private, pg_temp
AS $$
BEGIN
  IF _filters ? 'interest_match' AND (_filters ->> 'interest_match') IS DISTINCT FROM 'any' THEN
    RAISE EXCEPTION 'invalid_discovery_interest_match';
  END IF;
  IF jsonb_typeof(_filters) = 'object' AND _filters ? 'interests' THEN
    _filters := _filters || '{"interest_match":"any"}'::JSONB;
  END IF;
  RETURN QUERY SELECT d.* FROM private.discovery_request_v5(_filters) d;
END;
$$;

REVOKE ALL ON FUNCTION private.discovery_request(JSONB) FROM PUBLIC, anon, authenticated;

-- Keep the selector's admission, visibility, ordering, locking and finite suggestion deck.
-- Only the opaque cycle ID is needed for a swipe. A suggestion's label never affects its hash.
CREATE FUNCTION public.get_discovery_card(
  _filters JSONB,
  _suggestion_radius_km INTEGER DEFAULT NULL
)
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
  is_liked BOOLEAN,
  is_favorite BOOLEAN,
  conversation_id UUID,
  radius_status TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, pg_temp
AS $$
BEGIN
  IF _filters ? 'recycled_only' THEN
    RAISE EXCEPTION 'unsupported_discovery_filter';
  END IF;
  IF _suggestion_radius_km IS NOT NULL THEN
    IF _filters -> 'suggestions' IS DISTINCT FROM 'true'::JSONB THEN
      RAISE EXCEPTION 'invalid_discovery_suggestions';
    END IF;
    IF _suggestion_radius_km NOT BETWEEN 1 AND 1000 THEN
      RAISE EXCEPTION 'discovery_distance_out_of_range';
    END IF;
  END IF;

  RETURN QUERY
  SELECT d.id, d.name, d.avatar_url, d.fictional_age, d.short_description, d.category,
         d.interests, d.availability_status, d.created_at, d.cycle_id,
         d.is_liked, d.is_favorite, d.conversation_id,
         CASE
           WHEN _filters ->> 'max_distance_km' IS NOT NULL THEN 'within'
           WHEN _suggestion_radius_km IS NULL THEN 'not_selected'
           ELSE CASE private.discovery_distance_km(p.city_id, c.discovery_city_id) > _suggestion_radius_km
             WHEN TRUE THEN 'outside'
             WHEN FALSE THEN 'within'
             ELSE 'unknown'
           END
         END
  FROM public.get_discovery_characters(_filters) d
  JOIN public.characters c ON c.id = d.id AND c.is_active IS TRUE AND c.is_visible IS TRUE
  LEFT JOIN public.client_profiles p ON p.user_id = auth.uid();
END;
$$;

REVOKE ALL ON FUNCTION public.get_discovery_card(JSONB, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_discovery_card(JSONB, INTEGER) TO authenticated;
