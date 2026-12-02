CREATE TABLE private.operator_text_send_receipts (
  request_id uuid PRIMARY KEY,
  message_id uuid NOT NULL UNIQUE
    REFERENCES private.handling_send_authority_evidence(message_id) ON DELETE CASCADE,
  outcome jsonb NOT NULL CHECK (jsonb_typeof(outcome) = 'object' AND NOT (outcome ? 'message'))
);

ALTER TABLE private.operator_text_send_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.operator_text_send_receipts FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.send_operator_message(
  _conversation_id uuid, _content text, _expected_cycle_id uuid, _idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _content_clean text := btrim(COALESCE(_content, ''));
  _receipt private.operator_text_send_receipts%ROWTYPE;
  _evidence private.handling_send_authority_evidence%ROWTYPE;
  _message public.messages%ROWTYPE;
  _result jsonb;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _user_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF _idempotency_key IS NULL THEN RAISE EXCEPTION 'operator_text_send_key_required'; END IF;
  IF char_length(_content_clean) = 0 OR char_length(_content_clean) > 2000 THEN
    RAISE EXCEPTION 'invalid_message_content';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('operator-text:' || _idempotency_key::text, 0));
  SELECT * INTO _receipt FROM private.operator_text_send_receipts WHERE request_id = _idempotency_key;
  IF NOT FOUND THEN
    _result := public.send_operator_message(_conversation_id, _content_clean, _expected_cycle_id);
    INSERT INTO private.operator_text_send_receipts (request_id, message_id, outcome)
    VALUES (_idempotency_key, (_result->'message'->>'id')::uuid, _result - 'message');
    RETURN _result;
  END IF;

  SELECT * INTO STRICT _evidence FROM private.handling_send_authority_evidence WHERE message_id = _receipt.message_id;
  IF _evidence.actor_user_id IS DISTINCT FROM _user_id OR _evidence.conversation_id IS DISTINCT FROM _conversation_id THEN
    RAISE EXCEPTION 'operator_text_send_idempotency_conflict';
  END IF;
  IF _expected_cycle_id IS DISTINCT FROM _evidence.handling_cycle_id AND NOT (
    _expected_cycle_id IS NULL AND _receipt.outcome->'claimed_now' IS NOT DISTINCT FROM 'true'::jsonb
  ) THEN RAISE EXCEPTION 'handling_cycle_token_invalid'; END IF;

  -- A receipt may be read only under its still-active cycle, never by claiming again.
  PERFORM private.acquire_operator_send_authority(_conversation_id, _evidence.handling_cycle_id);
  PERFORM private.ensure_recovery_business_open();
  IF private.conversation_deletion_blocks_access(_conversation_id) THEN
    RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO STRICT _message FROM public.messages WHERE id = _receipt.message_id;
  IF _message.content IS DISTINCT FROM _content_clean THEN
    RAISE EXCEPTION 'operator_text_send_idempotency_conflict';
  END IF;
  RETURN _receipt.outcome || jsonb_build_object('message', to_jsonb(_message));
END;
$$;

REVOKE ALL ON FUNCTION public.send_operator_message(uuid, text, uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.send_operator_message(uuid, text, uuid, uuid) TO authenticated;
