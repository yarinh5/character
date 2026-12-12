CREATE FUNCTION public.submit_operator_chat_report(
  _client_id uuid, _conversation_id uuid, _reason text, _notes text, _request_id uuid
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  _operator_id uuid;
  _reason_clean text := btrim(COALESCE(_reason, ''));
  _notes_clean text := NULLIF(btrim(COALESCE(_notes, '')), '');
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  _operator_id := private.get_current_active_operator_id();
  IF _conversation_id IS NULL OR _request_id IS NULL THEN
    RAISE EXCEPTION 'operator_report_context_required';
  END IF;
  IF char_length(_reason_clean) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION 'invalid_report_reason';
  END IF;
  IF char_length(_notes_clean) > 2000 THEN
    RAISE EXCEPTION 'report_notes_too_long';
  END IF;

  -- The insert also needs an operator FK lock, so acquire it before the conversation.
  PERFORM 1 FROM public.operators WHERE id = _operator_id FOR KEY SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'operator_record_required'; END IF;

  PERFORM 1
  FROM public.conversations AS conversation
  WHERE conversation.id = _conversation_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_found'; END IF;

  PERFORM private.ensure_recovery_business_open();
  IF NOT private.current_actor_can_read_chat()
     OR private.conversation_deletion_blocks_access(_conversation_id) THEN
    RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
  END IF;
  PERFORM private.assert_operator_client_block_context(_operator_id, _client_id, _conversation_id);

  -- Role and assignment revocation already take the conversation lock.
  IF private.get_current_active_operator_id() IS DISTINCT FROM _operator_id
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS role
       WHERE role.user_id = auth.uid() AND role.role = 'operator'
     ) THEN
    RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
  END IF;

  INSERT INTO public.operator_client_reports (
    id, operator_id, client_id, conversation_id, reason, notes, source
  ) VALUES (
    _request_id, _operator_id, _client_id, _conversation_id, _reason_clean, _notes_clean, 'chat'
  )
  ON CONFLICT (id) DO NOTHING;

  IF NOT FOUND THEN
    -- A concurrent request may have finished while the INSERT waited for this key.
    PERFORM private.ensure_recovery_business_open();
    IF NOT private.current_actor_can_read_chat()
       OR private.conversation_deletion_blocks_access(_conversation_id) THEN
      RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
    END IF;
    IF private.get_current_active_operator_id() IS DISTINCT FROM _operator_id THEN
      RAISE EXCEPTION 'operator_report_request_conflict';
    END IF;
    PERFORM private.assert_operator_client_block_context(_operator_id, _client_id, _conversation_id);
    IF NOT EXISTS (
      SELECT 1 FROM public.operator_client_reports AS report
      WHERE report.id = _request_id AND report.operator_id = _operator_id
        AND report.client_id = _client_id AND report.conversation_id = _conversation_id
        AND report.reason = _reason_clean AND report.notes IS NOT DISTINCT FROM _notes_clean
        AND report.source = 'chat'
    ) THEN
      RAISE EXCEPTION 'operator_report_request_conflict';
    END IF;
    RETURN _request_id;
  END IF;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    auth.uid(), 'operator_client.reported', 'operator_client_report', _request_id::text,
    jsonb_build_object(
      'operator_id', _operator_id, 'client_id', _client_id,
      'conversation_id', _conversation_id, 'reason', _reason_clean,
      'notes_length', COALESCE(char_length(_notes_clean), 0), 'source', 'chat'
    )
  );
  RETURN _request_id;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_operator_chat_report(uuid, uuid, text, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.submit_operator_chat_report(uuid, uuid, text, text, uuid)
  TO authenticated;
NOTIFY pgrst, 'reload schema';
