ALTER TABLE public.customer_info_entries
  ADD COLUMN version INTEGER NOT NULL DEFAULT 1 CHECK (version > 0),
  ADD COLUMN updated_by UUID REFERENCES auth.users(id) ON DELETE SET NULL;
CREATE INDEX customer_info_entries_updated_by_idx
  ON public.customer_info_entries(updated_by) WHERE updated_by IS NOT NULL;

-- The two existing permissive SELECT policies are ORed, including an admin
-- exception. Apply deletion and current staff checks to both, including Realtime.
CREATE FUNCTION private.customer_info_visible(_client_id UUID, _conversation_id UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT auth.uid() IS NOT NULL AND auth.uid() <> _client_id
    AND private.recovery_business_open()
    AND NOT private.account_deletion_blocks_business_activity(auth.uid())
    AND NOT EXISTS (
      SELECT FROM public.account_deletion_requests d
      WHERE d.user_id = _client_id AND d.confirmed_at IS NOT NULL AND d.status <> 'cancelled'
    )
    AND NOT EXISTS (
      SELECT FROM public.profiles p
      WHERE p.user_id = _client_id AND (p.deleted_at IS NOT NULL OR p.pii_archived_at IS NOT NULL)
    )
    AND NOT private.conversation_deletion_blocks_access(_conversation_id)
    AND (
      public.is_admin() OR (
        public.is_operator() AND EXISTS (
          SELECT FROM public.conversations c
          JOIN public.character_operator_assignments a ON a.character_id = c.character_id
          JOIN public.operators o ON o.id = a.operator_id
          WHERE c.client_id = _client_id
            AND (_conversation_id IS NULL OR c.id = _conversation_id)
            AND NOT private.conversation_deletion_blocks_access(c.id)
            AND o.user_id = auth.uid() AND o.is_active AND o.deleted_at IS NULL
        )
      )
    );
$$;
REVOKE ALL ON FUNCTION private.customer_info_visible(UUID, UUID) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION private.customer_info_visible(UUID, UUID) TO authenticated;
CREATE POLICY "Current customer info access" ON public.customer_info_entries
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (private.customer_info_visible(client_id, conversation_id));
REVOKE INSERT, UPDATE, DELETE ON public.customer_info_entries FROM PUBLIC, anon, authenticated;

-- Once RLS hides a conversation, its redaction UPDATE cannot reach an open
-- card. Use WP01's content-free signal, as account deletion already does.
CREATE FUNCTION private.invalidate_deleted_customer_info()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _reader UUID;
BEGIN
  IF NOT EXISTS (SELECT FROM public.customer_info_entries WHERE conversation_id = NEW.conversation_id) THEN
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
REVOKE ALL ON FUNCTION private.invalidate_deleted_customer_info()
  FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER invalidate_deleted_customer_info AFTER INSERT ON public.conversation_deletion_requests
  FOR EACH ROW WHEN (NEW.status <> 'cancelled')
  EXECUTE FUNCTION private.invalidate_deleted_customer_info();

-- WP01 locks the conversation and active cycle against transfers and assignment
-- revocations. An admin need not be assigned, so pin their role/profile too.
CREATE FUNCTION private.lock_customer_info_writer(_conversation_id UUID)
RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _actor UUID := auth.uid();
  _client_id UUID;
  _operator_id UUID;
BEGIN
  _operator_id := private.assert_conversation_content_writer(_conversation_id);
  IF _operator_id IS NULL THEN
    -- Revocation may already hold these rows while waiting on the conversation.
    PERFORM 1 FROM public.user_roles r JOIN public.operators o ON o.user_id = r.user_id
    WHERE r.user_id = _actor AND r.role = 'admin' AND o.is_active AND o.deleted_at IS NULL
    FOR SHARE OF r, o NOWAIT;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'conversation_write_forbidden' USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT client_id INTO _client_id FROM public.conversations
  WHERE id = _conversation_id AND (_operator_id IS NULL OR status <> 'closed');
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation_write_forbidden' USING ERRCODE = '42501';
  END IF;
  -- Account verification locks the pending request before confirming deletion.
  PERFORM 1 FROM public.account_deletion_requests d
  WHERE d.user_id IN (_actor, _client_id) AND d.status <> 'cancelled'
  ORDER BY d.id FOR SHARE NOWAIT;
  IF private.customer_info_visible(_client_id, _conversation_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'conversation_write_forbidden' USING ERRCODE = '42501';
  END IF;
  RETURN _client_id;
END;
$$;
REVOKE ALL ON FUNCTION private.lock_customer_info_writer(UUID)
  FROM PUBLIC, anon, authenticated, service_role;

-- Both existing add RPCs must serialize with the last-entry check. Keep
-- privileged imports and retention updates outside the interactive write path.
CREATE FUNCTION private.guard_customer_info_insert()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.client_id IS DISTINCT FROM private.lock_customer_info_writer(NEW.conversation_id)
     OR NEW.created_by_user_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'conversation_write_forbidden' USING ERRCODE = '42501';
  END IF;
  IF NEW.content = '[deleted]' THEN RAISE EXCEPTION 'invalid_customer_info'; END IF;
  NEW.created_at := clock_timestamp();
  NEW.updated_at := NEW.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_customer_info_insert() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER guard_customer_info_insert BEFORE INSERT ON public.customer_info_entries
  FOR EACH ROW WHEN (auth.uid() IS NOT NULL)
  EXECUTE FUNCTION private.guard_customer_info_insert();

CREATE FUNCTION public.update_customer_info_entry(
  _conversation_id UUID, _entry_id UUID, _expected_version INTEGER, _content TEXT
)
RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _client_id UUID;
  _latest UUID;
  _text TEXT := btrim(_content);
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501'; END IF;
  IF _text IS NULL OR _text !~ '[^[:space:]]' OR char_length(_text) > 2000 OR _text = '[deleted]' THEN
    RAISE EXCEPTION 'invalid_customer_info';
  END IF;
  _client_id := private.lock_customer_info_writer(_conversation_id);

  SELECT e.id INTO _latest FROM public.customer_info_entries e
  WHERE e.conversation_id = _conversation_id AND e.client_id = _client_id
  ORDER BY e.created_at DESC, e.id DESC LIMIT 1 FOR UPDATE;

  -- Compare and swap only the existing row. The existing updated_at trigger
  -- stamps the edit; neither authorship nor metadata is rewritten.
  UPDATE public.customer_info_entries e
  SET content = _text, version = e.version + 1, updated_by = auth.uid()
  WHERE e.id = _latest AND e.id = _entry_id AND e.version = _expected_version
    AND e.content <> '[deleted]';
  IF NOT FOUND THEN RAISE EXCEPTION 'customer_info_conflict'; END IF;
  RETURN _entry_id;
END;
$$;
REVOKE ALL ON FUNCTION public.update_customer_info_entry(UUID, UUID, INTEGER, TEXT)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.update_customer_info_entry(UUID, UUID, INTEGER, TEXT)
  TO authenticated;
