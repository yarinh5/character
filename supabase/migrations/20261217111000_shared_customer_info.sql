-- Only a new, explicitly shared row can span characters. Historical rows
-- without a surviving conversation are retained but never treated as shared.
ALTER TABLE public.customer_info_entries
  ADD COLUMN is_shared BOOLEAN NOT NULL DEFAULT FALSE,
  ADD CONSTRAINT customer_info_shared_scope CHECK (NOT is_shared OR conversation_id IS NULL);
CREATE UNIQUE INDEX customer_info_one_shared_per_client
  ON public.customer_info_entries(client_id) WHERE is_shared;
CREATE POLICY "Direct customer info reads require a source conversation"
  ON public.customer_info_entries AS RESTRICTIVE FOR SELECT TO authenticated
  USING (NOT is_shared AND conversation_id IS NOT NULL);

-- The original guard handles the two scoped add RPCs. Shared saves use the
-- same writer lock with the caller's current conversation, not a stored source.
CREATE OR REPLACE TRIGGER guard_customer_info_insert BEFORE INSERT ON public.customer_info_entries
  FOR EACH ROW WHEN (NOT NEW.is_shared AND auth.uid() IS NOT NULL)
  EXECUTE FUNCTION private.guard_customer_info_insert();

-- Realtime conveys only an invalidation. Each open card must re-authorize
-- through its own conversation to get the new text.
CREATE TABLE public.customer_info_shared_updates (
  client_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.customer_info_shared_updates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.customer_info_shared_updates FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.customer_info_shared_updates TO authenticated;
CREATE POLICY "Staff observe shared customer info through authorized conversations"
  ON public.customer_info_shared_updates FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT FROM public.conversations c
    WHERE c.client_id = customer_info_shared_updates.client_id
      AND private.customer_info_visible(c.client_id, c.id)
  ));
ALTER PUBLICATION supabase_realtime ADD TABLE public.customer_info_shared_updates;

CREATE FUNCTION public.get_shared_customer_info(_conversation_id UUID)
RETURNS TABLE (
  id UUID, client_id UUID, content TEXT, created_by_user_id UUID, created_at TIMESTAMPTZ,
  updated_by UUID, updated_at TIMESTAMPTZ, version INTEGER
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _client_id UUID;
BEGIN
  SELECT c.client_id INTO _client_id FROM public.conversations c
  WHERE c.id = _conversation_id AND private.customer_info_visible(c.client_id, c.id);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation_read_forbidden' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT e.id, e.client_id, e.content, e.created_by_user_id, e.created_at,
      e.updated_by, e.updated_at, e.version
    FROM public.customer_info_entries e
    WHERE e.client_id = _client_id AND e.is_shared;
END;
$$;

CREATE FUNCTION public.save_shared_customer_info(
  _conversation_id UUID, _content TEXT, _expected_version INTEGER, _entry_id UUID DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _client_id UUID;
  _saved_id UUID;
  _text TEXT := btrim(_content);
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501'; END IF;
  IF _text IS NULL OR _text !~ '[^[:space:]]' OR char_length(_text) > 2000 OR _text = '[deleted]' THEN
    RAISE EXCEPTION 'invalid_customer_info';
  END IF;
  _client_id := private.lock_customer_info_writer(_conversation_id);

  -- Different conversations lock different parents. The partial unique index
  -- arbitrates first saves; subsequent edits compare versions on the row itself.
  IF _expected_version = 0 AND _entry_id IS NULL THEN
    INSERT INTO public.customer_info_entries
      (client_id, is_shared, operator_id, created_by_user_id, content)
    SELECT _client_id, TRUE, o.id, auth.uid(), _text
    FROM public.operators o WHERE o.user_id = auth.uid() AND o.is_active AND o.deleted_at IS NULL
    ON CONFLICT (client_id) WHERE is_shared DO NOTHING
    RETURNING id INTO _saved_id;
  ELSE
    UPDATE public.customer_info_entries e
    SET content = _text, updated_by = auth.uid(), version = e.version + 1
    WHERE e.client_id = _client_id AND e.is_shared AND e.id = _entry_id
      AND e.version = _expected_version AND e.content <> '[deleted]'
    RETURNING e.id INTO _saved_id;
  END IF;
  IF _saved_id IS NULL THEN RAISE EXCEPTION 'customer_info_conflict'; END IF;

  INSERT INTO public.customer_info_shared_updates (client_id) VALUES (_client_id)
  ON CONFLICT (client_id) DO UPDATE SET updated_at = clock_timestamp();
  RETURN _saved_id;
END;
$$;

REVOKE ALL ON FUNCTION public.get_shared_customer_info(UUID),
  public.save_shared_customer_info(UUID, TEXT, INTEGER, UUID) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_shared_customer_info(UUID),
  public.save_shared_customer_info(UUID, TEXT, INTEGER, UUID) TO authenticated;

-- Closing access to a conversation must also invalidate a card that had
-- shared information only, even if this character never recorded a detail.
CREATE OR REPLACE FUNCTION private.invalidate_deleted_customer_info()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _reader UUID;
BEGIN
  IF NOT EXISTS (
    SELECT FROM public.conversations c
    JOIN public.customer_info_entries e ON e.client_id = c.client_id
    WHERE c.id = NEW.conversation_id AND (e.conversation_id = c.id OR e.is_shared)
  ) THEN
    RETURN NEW;
  END IF;
  FOR _reader IN
    SELECT user_id FROM public.user_roles WHERE role = 'admin'
    UNION
    SELECT o.user_id FROM public.conversations c
    JOIN public.character_operator_assignments a ON a.character_id = c.character_id
    JOIN public.operators o ON o.id = a.operator_id
    JOIN public.user_roles r ON r.user_id = o.user_id AND r.role = 'operator'
    WHERE c.id = NEW.conversation_id AND o.is_active AND o.deleted_at IS NULL
    ORDER BY 1
  LOOP
    PERFORM private.bump_conversation_access_version(_reader);
  END LOOP;
  RETURN NEW;
END;
$$;
