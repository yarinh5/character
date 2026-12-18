-- Drain handling writers (including deferred awards) before switching both policies.
SELECT private.acquire_handling_cutover_barrier();

-- These are accounting triggers only. Waiting business messages, work items,
-- handling cycles, level progress and historical ledgers stay in place.
DROP TRIGGER zz_queue_held_client_message_point ON public.messages;
DROP TRIGGER queue_waiting_client_message_points ON public.conversation_handling_cycles;
DROP TRIGGER settle_client_message_points ON private.pending_client_message_points;
DROP FUNCTION private.queue_held_client_message_point();
DROP FUNCTION private.queue_waiting_client_message_points();
DROP FUNCTION private.is_client_message_point_operator(uuid);
DROP FUNCTION private.settle_client_message_points();

-- Keep the private staging table and lock_operator_point_wallets: the Gift
-- distributor reads this transaction's recipients before locking in UUID order.
-- With both producers removed, only the normal ordered Gift allocation runs.

-- Mirror the versioned price for existing readers. A stale text setting cannot
-- discount a new message or put image and text pricing out of sync.
INSERT INTO public.system_settings (key, value)
VALUES ('client_text_credit_price', '10'::jsonb)
ON CONFLICT (key) DO UPDATE
SET value = EXCLUDED.value, updated_at = clock_timestamp();

CREATE FUNCTION private.client_message_price_credits()
RETURNS integer LANGUAGE plpgsql STABLE SET search_path = '' AS $$
BEGIN
  IF NOT private.setting_bool('credits_enabled', true) THEN
    RAISE EXCEPTION 'credits_disabled';
  END IF;
  RETURN 10;
END;
$$;
REVOKE ALL ON FUNCTION private.client_message_price_credits() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.send_client_text_message(_conversation_id uuid, _content text, _idempotency_key uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _content_clean text := btrim(COALESCE(_content, ''));
  _conversation public.conversations%rowtype;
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

  _price := private.client_message_price_credits();
  INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
  VALUES (_user_id, 0, 0, 0) ON CONFLICT (user_id) DO NOTHING;
  SELECT balance INTO _balance FROM public.credit_wallets WHERE user_id = _user_id FOR UPDATE;
  IF COALESCE(_balance, 0) < _price THEN RAISE EXCEPTION 'insufficient_credits'; END IF;

  INSERT INTO public.messages (conversation_id, sender_type, sender_id, content, created_at)
  VALUES (_conversation_id, 'client'::public.sender_type, _user_id, _content_clean, clock_timestamp())
  RETURNING * INTO _message;

  UPDATE public.credit_wallets
  SET balance = balance - _price, lifetime_spent = lifetime_spent + _price
  WHERE user_id = _user_id RETURNING balance INTO _balance;
  INSERT INTO public.credit_transactions (
    user_id, amount, balance_after, type, reason, message_id, metadata
  ) VALUES (
    _user_id, -_price, _balance, 'message_spend', 'Client text message', _message.id,
    jsonb_build_object('conversation_id', _conversation_id, 'price_version', 'wp07-v3')
  );

  IF _idempotency_key IS NOT NULL THEN
    INSERT INTO private.client_text_send_receipts (request_id, message_id, credits_enabled, price_credits)
    VALUES (_idempotency_key, _message.id, true, _price);
  END IF;

  RETURN jsonb_build_object(
    'message', to_jsonb(_message), 'balance', COALESCE(_balance, 0),
    'credits_enabled', true, 'price_credits', _price
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.finalize_client_media_upload_for_server(
  _actor_user_id UUID,
  _upload_id UUID,
  _idempotency_key TEXT,
  _content_type TEXT,
  _byte_size BIGINT,
  _finalize_claim_token UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _upload public.client_media_uploads%ROWTYPE;
  _conversation public.conversations%ROWTYPE;
  _message public.messages%ROWTYPE;
  _attachment public.message_attachments%ROWTYPE;
  _balance INTEGER;
  _price INTEGER;
  _key TEXT := btrim(COALESCE(_idempotency_key, ''));
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF _actor_user_id IS NULL OR _upload_id IS NULL THEN RAISE EXCEPTION 'invalid_client_media_finalize'; END IF;
  IF char_length(_key) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'client_media_idempotency_key_required'; END IF;
  IF _content_type NOT IN ('image/jpeg', 'image/png', 'image/webp')
    OR _byte_size NOT BETWEEN 1 AND 10485760 THEN
    RAISE EXCEPTION 'client_media_validation_failed';
  END IF;

  SELECT * INTO _upload
  FROM public.client_media_uploads upload
  WHERE upload.id = _upload_id
  FOR UPDATE;
  IF NOT FOUND OR _upload.client_id IS DISTINCT FROM _actor_user_id THEN
    RAISE EXCEPTION 'client_media_upload_not_available';
  END IF;

  IF _upload.status <> 'processing' THEN
    IF _upload.finalized_at IS NULL
       OR _upload.message_id IS NULL
       OR _upload.message_attachment_id IS NULL THEN
      RAISE EXCEPTION 'client_media_upload_expired_or_changed';
    END IF;
    IF _upload.idempotency_key IS DISTINCT FROM _key THEN
      RAISE EXCEPTION 'client_media_idempotency_key_reused';
    END IF;
    SELECT * INTO _message
    FROM public.messages message
    WHERE message.id = _upload.message_id;
    SELECT * INTO _attachment
    FROM public.message_attachments attachment
    WHERE attachment.id = _upload.message_attachment_id
      AND attachment.message_id = _upload.message_id
      AND attachment.client_upload_id = _upload.id;
    IF _message.id IS NULL OR _attachment.id IS NULL THEN
      RAISE EXCEPTION 'client_media_finalize_state_invalid';
    END IF;
    SELECT wallet.balance INTO _balance
    FROM public.credit_wallets wallet
    WHERE wallet.user_id = _actor_user_id;
    RETURN jsonb_build_object(
      'message', to_jsonb(_message),
      'attachment', jsonb_build_object(
        'id', _attachment.id, 'message_id', _attachment.message_id, 'kind', _attachment.kind,
        'position', _attachment.position, 'caption', _attachment.caption,
        'metadata', _attachment.metadata, 'created_at', _attachment.created_at
      ),
      'access_expires_at', _upload.access_expires_at,
      'balance', COALESCE(_balance, 0),
      'already_finalized', TRUE
    );
  END IF;

  IF _upload.finalize_claim_token IS DISTINCT FROM _finalize_claim_token
    OR _upload.finalize_claim_expires_at <= clock_timestamp()
    OR _upload.content_type IS DISTINCT FROM _content_type THEN
    RAISE EXCEPTION 'client_media_upload_expired_or_changed';
  END IF;

  SELECT * INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = _upload.conversation_id
  FOR UPDATE;
  IF NOT FOUND OR _conversation.client_id IS DISTINCT FROM _actor_user_id
    OR _conversation.status = 'closed'::public.conversation_status
    OR _conversation.client_hidden_at IS NOT NULL THEN
    RAISE EXCEPTION 'conversation_access_denied';
  END IF;

  _price := private.client_message_price_credits();
  INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
  VALUES (_actor_user_id, 0, 0, 0)
  ON CONFLICT (user_id) DO NOTHING;
  SELECT wallet.balance INTO _balance
  FROM public.credit_wallets wallet
  WHERE wallet.user_id = _actor_user_id
  FOR UPDATE;
  IF COALESCE(_balance, 0) < _price THEN
    RAISE EXCEPTION 'insufficient_credits';
  END IF;

  INSERT INTO public.messages (conversation_id, sender_type, sender_id, content, created_at)
  VALUES (_conversation.id, 'client'::public.sender_type, _actor_user_id, '[image]', clock_timestamp())
  RETURNING * INTO _message;

  INSERT INTO public.message_attachments (
    message_id, client_upload_id, kind, position, caption, metadata,
    access_mode, view_mode, access_expires_at
  ) VALUES (
    _message.id, _upload.id, 'image', 0, NULL,
    jsonb_build_object('source', 'client_media_upload'),
    'standard', 'client_24h', _message.created_at + interval '24 hours'
  ) RETURNING * INTO _attachment;

  UPDATE public.credit_wallets
  SET balance = balance - _price,
      lifetime_spent = lifetime_spent + _price
  WHERE user_id = _actor_user_id
  RETURNING balance INTO _balance;
  INSERT INTO public.credit_transactions (
    user_id, amount, balance_after, type, reason, message_id, message_attachment_id, metadata
  ) VALUES (
    _actor_user_id, -_price, _balance, 'message_spend', 'Client image spend',
    _message.id, _attachment.id,
    jsonb_build_object('conversation_id', _conversation.id, 'client_upload_id', _upload.id, 'unit_price', _price, 'price_version', 'wp07-v3')
  );

  UPDATE public.client_media_uploads
  SET status = 'cleanup_pending',
      preview_path = COALESCE(
        preview_path,
        regexp_replace(source_path, '/source\.[^/]+$', '/preview.webp')
      ),
      byte_size = _byte_size,
      finalized_at = _message.created_at,
      access_expires_at = _attachment.access_expires_at,
      message_id = _message.id,
      message_attachment_id = _attachment.id,
      idempotency_key = _key,
      finalize_claimed_at = NULL,
      finalize_claim_token = NULL,
      finalize_claim_expires_at = NULL,
      next_cleanup_at = _attachment.access_expires_at,
      updated_at = clock_timestamp()
  WHERE id = _upload.id;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    _actor_user_id,
    'client_media.finalized',
    'client_media_upload',
    _upload.id::TEXT,
    jsonb_build_object('conversation_id', _conversation.id, 'message_id', _message.id, 'attachment_id', _attachment.id, 'access_expires_at', _attachment.access_expires_at)
  );

  RETURN jsonb_build_object(
    'message', to_jsonb(_message),
    'attachment', jsonb_build_object(
      'id', _attachment.id, 'message_id', _attachment.message_id, 'kind', _attachment.kind,
      'position', _attachment.position, 'caption', _attachment.caption,
      'metadata', _attachment.metadata, 'created_at', _attachment.created_at
    ),
    'access_expires_at', _attachment.access_expires_at,
    'balance', COALESCE(_balance, 0),
    'already_finalized', FALSE
  );
END;
$$;
