-- Forward correction for the 15-answer acceptance review.
-- Existing summaries (including ones identical to the bio) have unknown provenance.
ALTER TABLE public.characters
  ADD COLUMN short_description_generated BOOLEAN NOT NULL DEFAULT FALSE;

CREATE FUNCTION private.check_character_discovery_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _previous_tags TEXT[];
  _bio TEXT;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    _previous_tags := OLD.interests;
  END IF;

  -- Keep old values editable without allowing new tags the selector would reject.
  IF NEW.interests IS DISTINCT FROM _previous_tags AND EXISTS (
    SELECT 1 FROM unnest(NEW.interests) AS tag(value)
    WHERE (tag.value IS NULL OR char_length(lower(btrim(tag.value))) NOT BETWEEN 1 AND 80)
      AND NOT EXISTS (
        SELECT 1 FROM unnest(_previous_tags) AS prior(value)
        WHERE btrim(prior.value) IS NOT DISTINCT FROM btrim(tag.value)
      )
  ) THEN
    RAISE EXCEPTION 'invalid_discovery_interest';
  END IF;

  -- Only a newly written preview can acquire provenance. Match characterPreview
  -- (one line, 160 code points including the ellipsis) without changing the prose.
  IF TG_OP = 'INSERT' OR NEW.short_description IS DISTINCT FROM OLD.short_description THEN
    _bio := nullif(btrim(regexp_replace(NEW.full_description, '[[:space:]]+', ' ', 'g')), '');
    NEW.short_description_generated := NEW.short_description IS NOT NULL AND _bio IS NOT NULL
      AND NEW.short_description = CASE WHEN char_length(_bio) > 160
        THEN rtrim(left(_bio, 159)) || chr(8230)
        ELSE _bio END;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.check_character_discovery_fields()
  FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER check_character_discovery_fields
BEFORE INSERT OR UPDATE OF interests, short_description ON public.characters
FOR EACH ROW EXECUTE FUNCTION private.check_character_discovery_fields();

-- Preserve selector admission, locks, cycle handling and grants. Both comparisons
-- must trim stored tags just as discovery_request trims the requested terms.
DO $$
DECLARE
  _selector TEXT := pg_get_functiondef('public.get_discovery_characters(jsonb)'::regprocedure);
  _old TEXT := 'lower(t.value) FROM unnest(c.interests)';
BEGIN
  IF cardinality(string_to_array(_selector, _old)) <> 3 THEN
    RAISE EXCEPTION 'unexpected_discovery_tag_selector';
  END IF;
  EXECUTE replace(_selector, _old, 'lower(btrim(t.value)) FROM unnest(c.interests)');
END;
$$;
