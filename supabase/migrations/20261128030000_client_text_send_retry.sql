CREATE TABLE private.client_text_send_receipts (
  request_id uuid PRIMARY KEY,
  message_id uuid NOT NULL UNIQUE REFERENCES public.messages(id) ON DELETE CASCADE,
  credits_enabled boolean NOT NULL,
  price_credits integer NOT NULL CHECK (price_credits >= 0)
);

ALTER TABLE private.client_text_send_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.client_text_send_receipts FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.send_client_text_message(_conversation_id uuid, _content text, _idempotency_key uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _content_clean text := btrim(COALESCE(_content, ''));
  _conversation public.conversations%rowtype;
  _credits_enabled boolean;
  _price integer;
  _balance integer;
  _message public.messages%rowtype;
  _receipt private.client_text_send_receipts%rowtype;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _user_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM private.ensure_active_client(_user_id);
  IF char_length(_content_clean) = 0 OR char_length(_content_clean) > 2000 THEN
    RAISE EXCEPTION 'invalid_message_content';
  END IF;
  IF _idempotency_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('client-text:' || _idempotency_key::text, 0));
  END IF;

  SELECT * INTO _conversation FROM public.conversations WHERE id = _conversation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_found'; END IF;
  IF _conversation.client_id IS DISTINCT FROM _user_id THEN RAISE EXCEPTION 'conversation_access_denied'; END IF;
  IF _conversation.status = 'closed'::public.conversation_status THEN RAISE EXCEPTION 'conversation_closed'; END IF;
  IF private.conversation_deletion_blocks_access(_conversation_id) THEN
    RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
  END IF;
  IF _conversation.client_hidden_at IS NOT NULL OR EXISTS (
    SELECT 1 FROM public.client_conversation_deletions deletion
    WHERE deletion.client_id = _user_id AND deletion.conversation_id = _conversation_id
  ) THEN RAISE EXCEPTION 'conversation_deleted_for_client'; END IF;

  SELECT * INTO _receipt FROM private.client_text_send_receipts WHERE request_id = _idempotency_key;
  IF FOUND THEN
    -- The request or conversation lock may have outlived the initial access check.
    PERFORM private.ensure_active_client(_user_id);
    SELECT * INTO STRICT _message FROM public.messages WHERE id = _receipt.message_id;
    IF _message.conversation_id IS DISTINCT FROM _conversation_id
       OR _message.sender_type IS DISTINCT FROM 'client'::public.sender_type
       OR _message.sender_id IS DISTINCT FROM _user_id
       OR _message.content IS DISTINCT FROM _content_clean THEN
      RAISE EXCEPTION 'client_text_send_idempotency_conflict';
    END IF;

    SELECT balance INTO _balance FROM public.credit_wallets WHERE user_id = _user_id;
    RETURN jsonb_build_object(
      'message', to_jsonb(_message), 'balance', COALESCE(_balance, 0),
      'credits_enabled', _receipt.credits_enabled, 'price_credits', _receipt.price_credits
    );
  END IF;

  _credits_enabled := private.setting_bool('credits_enabled', true);
  _price := GREATEST(private.setting_int('client_text_credit_price', 10), 0);
  INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
  VALUES (_user_id, 0, 0, 0) ON CONFLICT (user_id) DO NOTHING;
  SELECT balance INTO _balance FROM public.credit_wallets WHERE user_id = _user_id FOR UPDATE;
  IF _credits_enabled AND COALESCE(_balance, 0) < _price THEN RAISE EXCEPTION 'insufficient_credits'; END IF;

  INSERT INTO public.messages (conversation_id, sender_type, sender_id, content, created_at)
  VALUES (_conversation_id, 'client'::public.sender_type, _user_id, _content_clean, clock_timestamp())
  RETURNING * INTO _message;

  IF _credits_enabled AND _price > 0 THEN
    UPDATE public.credit_wallets
    SET balance = balance - _price, lifetime_spent = lifetime_spent + _price
    WHERE user_id = _user_id RETURNING balance INTO _balance;
    INSERT INTO public.credit_transactions (
      user_id, amount, balance_after, type, reason, message_id, metadata
    ) VALUES (
      _user_id, -_price, _balance, 'message_spend', 'Client text message', _message.id,
      jsonb_build_object('conversation_id', _conversation_id, 'price_version', 'wp07-v1')
    );
  END IF;

  IF _idempotency_key IS NOT NULL THEN
    INSERT INTO private.client_text_send_receipts (request_id, message_id, credits_enabled, price_credits)
    VALUES (_idempotency_key, _message.id, _credits_enabled, CASE WHEN _credits_enabled THEN _price ELSE 0 END);
  END IF;

  RETURN jsonb_build_object(
    'message', to_jsonb(_message), 'balance', COALESCE(_balance, 0),
    'credits_enabled', _credits_enabled, 'price_credits', CASE WHEN _credits_enabled THEN _price ELSE 0 END
  );
END;
$$;

REVOKE ALL ON FUNCTION private.send_client_text_message(uuid, text, uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.send_client_message(_conversation_id uuid, _content text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT private.send_client_text_message(_conversation_id, _content, NULL::uuid);
$$;

CREATE FUNCTION public.send_client_message(_conversation_id uuid, _content text, _idempotency_key uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF _idempotency_key IS NULL THEN
    RAISE EXCEPTION 'client_text_send_key_required';
  END IF;
  RETURN private.send_client_text_message(_conversation_id, _content, _idempotency_key);
END;
$$;

REVOKE ALL ON FUNCTION public.send_client_message(uuid, text, uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.send_client_message(uuid, text, uuid) TO authenticated;
