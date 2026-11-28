DROP POLICY "Clients create own reports" ON public.reports;
REVOKE INSERT ON TABLE public.reports FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.submit_client_conversation_report(
  _conversation_id uuid, _reason text, _details text, _request_id uuid
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  _client uuid := auth.uid();
  _reason_clean text := btrim(COALESCE(_reason, ''));
  _details_clean text := NULLIF(btrim(COALESCE(_details, '')), '');
  _conversation public.conversations%ROWTYPE;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _client IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF _request_id IS NULL THEN RAISE EXCEPTION 'client_report_request_id_required'; END IF;
  IF char_length(_reason_clean) NOT BETWEEN 1 AND 200 OR char_length(_details_clean) > 1000 THEN
    RAISE EXCEPTION 'invalid_client_report_content';
  END IF;

  SELECT * INTO _conversation FROM public.conversations
  WHERE id = _conversation_id AND client_id = _client FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501'; END IF;
  PERFORM private.ensure_active_client(_client);
  IF _conversation.client_hidden_at IS NOT NULL
     OR private.conversation_deletion_blocks_access(_conversation_id)
     OR EXISTS (
       SELECT 1 FROM public.client_conversation_deletions
       WHERE client_id = _client AND conversation_id = _conversation_id
     ) THEN RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501'; END IF;

  INSERT INTO public.reports (id, reporter_id, conversation_id, reason, details)
  VALUES (_request_id, _client, _conversation_id, _reason_clean, _details_clean)
  ON CONFLICT (id) DO NOTHING;
  IF FOUND THEN RETURN _request_id; END IF;

  -- The unique constraint serializes concurrent uses of the same request ID.
  -- An identical retry has no INSERT triggers; it returns only its existing ID.
  PERFORM private.ensure_active_client(_client);
  IF NOT EXISTS (
    SELECT 1 FROM public.reports report
    WHERE report.id = _request_id AND report.reporter_id = _client
      AND report.conversation_id = _conversation_id AND report.reason = _reason_clean
      AND report.details IS NOT DISTINCT FROM _details_clean
  ) THEN RAISE EXCEPTION 'client_report_request_conflict'; END IF;
  RETURN _request_id;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_client_conversation_report(uuid, text, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.submit_client_conversation_report(uuid, text, text, uuid) TO authenticated;
NOTIFY pgrst, 'reload schema';
