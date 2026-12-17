-- Only a new charge or first open needs a signable asset. A receipt is not
-- authorization to serve media; the signer still enforces the live session.
CREATE FUNCTION private.ensure_gift_media_access(
  _client_id UUID,
  _conversation_id UUID,
  _media_asset_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  -- Match the gift branch of resolve_message_attachment_media_for_server.
  -- SHARE conflicts with disable/ingest updates but permits other readers.
  PERFORM 1 FROM public.character_media_assets asset
  WHERE asset.id = _media_asset_id AND asset.ingest_status = 'ready'
    AND asset.status <> 'disabled' AND NULLIF(btrim(asset.preview_path), '') IS NOT NULL
  FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'gift_attachment_not_available'; END IF;

  -- Recheck business access after any waits on the writer's row locks.
  PERFORM private.ensure_active_client(_client_id);
  IF private.can_user_read_conversation(_conversation_id, _client_id) IS NOT TRUE OR EXISTS (
    SELECT 1 FROM public.client_conversation_deletions deletion
    WHERE deletion.client_id = _client_id AND deletion.conversation_id = _conversation_id
  ) THEN
    RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.ensure_gift_media_access(UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.purchase_attachment_gift(
  _attachment_id UUID,
  _gift_id UUID,
  _idempotency_key UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _client_id UUID := auth.uid();
  _attachment public.message_attachments%ROWTYPE;
  _conversation public.conversations%ROWTYPE;
  _purchase public.gift_attachment_purchases%ROWTYPE;
  _balance INTEGER;
  _transaction public.credit_transactions%ROWTYPE;
  _gift_message public.messages%ROWTYPE;
  _collection_name TEXT;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _client_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM private.ensure_active_client(_client_id);
  IF _idempotency_key IS NULL THEN RAISE EXCEPTION 'idempotency_key_required'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('gift-purchase:' || _client_id || ':' || _idempotency_key, 0));
  SELECT purchase.* INTO _purchase FROM public.gift_attachment_purchases purchase
  WHERE purchase.id = COALESCE(
    (SELECT original.id FROM public.gift_attachment_purchases original
     WHERE original.client_id = _client_id AND original.idempotency_key = _idempotency_key),
    (SELECT alias.purchase_id FROM private.gift_attachment_purchase_aliases alias
     WHERE alias.client_id = _client_id AND alias.idempotency_key = _idempotency_key)
  );
  IF NOT FOUND THEN
    SELECT attachment.* INTO _attachment FROM public.message_attachments attachment
    WHERE attachment.id = _attachment_id FOR UPDATE;
    IF NOT FOUND OR _attachment.view_mode <> 'paid_open' OR _attachment.required_gift_id IS NULL THEN
      RAISE EXCEPTION 'gift_attachment_not_available';
    END IF;
    SELECT conversation.* INTO _conversation
    FROM public.messages message JOIN public.conversations conversation ON conversation.id = message.conversation_id
    WHERE message.id = _attachment.message_id FOR UPDATE OF conversation;
    IF NOT FOUND OR _conversation.client_id IS DISTINCT FROM _client_id
      OR _conversation.status = 'closed'::public.conversation_status
      OR _conversation.client_hidden_at IS NOT NULL THEN RAISE EXCEPTION 'conversation_access_denied'; END IF;
    IF _attachment.required_gift_id IS DISTINCT FROM _gift_id THEN RAISE EXCEPTION 'gift_does_not_unlock_attachment'; END IF;

    -- Serialize new entitlements on the attachment. Use the same order as the access
    -- projection so any pre-migration duplicate purchases can still be opened.
    SELECT purchase.* INTO _purchase FROM public.gift_attachment_purchases purchase
    WHERE purchase.client_id = _client_id AND purchase.attachment_id = _attachment_id AND purchase.status = 'purchased'
    ORDER BY purchase.created_at DESC, purchase.id DESC LIMIT 1 FOR UPDATE;
    -- 100000: use a fresh snapshot after waiting for a concurrent open.
    IF NOT FOUND THEN
      SELECT p.* INTO _purchase
      FROM private.gift_attachment_open_sessions s
      JOIN public.gift_attachment_purchases p ON p.id = s.purchase_id
      WHERE s.client_id = _client_id AND s.attachment_id = _attachment_id
        AND p.client_id = _client_id AND p.attachment_id = _attachment_id
        AND p.status = 'opened' AND s.completed_at IS NULL AND s.expires_at > clock_timestamp()
      ORDER BY s.opened_at DESC, s.id DESC LIMIT 1 FOR UPDATE OF p;
    END IF;
    IF FOUND THEN
      INSERT INTO private.gift_attachment_purchase_aliases (client_id, idempotency_key, purchase_id)
      VALUES (_client_id, _idempotency_key, _purchase.id);
    END IF;
  END IF;

  IF _purchase.id IS NOT NULL THEN
    IF _purchase.attachment_id IS DISTINCT FROM _attachment_id OR _purchase.gift_id IS DISTINCT FROM _gift_id THEN
      RAISE EXCEPTION 'idempotency_key_reused';
    END IF;
    RETURN jsonb_build_object(
      'purchase_id', _purchase.id, 'attachment_id', _purchase.attachment_id,
      'gift_id', _purchase.gift_id, 'balance', (SELECT balance FROM public.credit_wallets WHERE user_id = _client_id),
      'already_purchased', _purchase.status IN ('purchased', 'opened')
    );
  END IF;

  INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
  VALUES (_client_id, 0, 0, 0) ON CONFLICT (user_id) DO NOTHING;
  SELECT balance INTO _balance FROM public.credit_wallets WHERE user_id = _client_id FOR UPDATE;
  PERFORM private.ensure_gift_media_access(_client_id, _conversation.id, _attachment.media_asset_id);
  IF COALESCE(_balance, 0) < _attachment.required_gift_price_credits_snapshot THEN
    RAISE EXCEPTION 'insufficient_credits';
  END IF;

  INSERT INTO public.gift_attachment_purchases (
    attachment_id, conversation_id, client_id, gift_id, gift_name_snapshot,
    price_credits_snapshot, idempotency_key
  ) VALUES (
    _attachment.id, _conversation.id, _client_id, _gift_id,
    _attachment.required_gift_name_snapshot, _attachment.required_gift_price_credits_snapshot,
    _idempotency_key
  ) RETURNING * INTO _purchase;

  UPDATE public.credit_wallets
  SET balance = balance - _purchase.price_credits_snapshot,
      lifetime_spent = lifetime_spent + _purchase.price_credits_snapshot
  WHERE user_id = _client_id RETURNING balance INTO _balance;

  INSERT INTO public.messages (conversation_id, sender_type, sender_id, content, created_at)
  VALUES (_conversation.id, 'client'::public.sender_type, _client_id, '[sticker]', clock_timestamp())
  RETURNING * INTO _gift_message;

  SELECT collection.name INTO _collection_name
  FROM public.stickers sticker JOIN public.sticker_collections collection ON collection.id = sticker.collection_id
  WHERE sticker.id = _gift_id;
  INSERT INTO public.message_stickers (
    message_id, sticker_id, sticker_name_snapshot, collection_name_snapshot, price_credits_snapshot
  ) VALUES (
    _gift_message.id, _gift_id, _purchase.gift_name_snapshot,
    COALESCE(_collection_name, 'Gift'), _purchase.price_credits_snapshot
  );

  INSERT INTO public.credit_transactions (
    user_id, amount, balance_after, type, reason, message_id, message_attachment_id, metadata
  ) VALUES (
    _client_id, -_purchase.price_credits_snapshot, _balance, 'sticker_spend', 'attachment_gift_purchase',
    _gift_message.id, _attachment.id,
    jsonb_build_object('purchase_id', _purchase.id, 'gift_id', _gift_id, 'attachment_id', _attachment.id)
  ) RETURNING * INTO _transaction;

  UPDATE public.gift_attachment_purchases
  SET charged_transaction_id = _transaction.id, gift_message_id = _gift_message.id,
      status = 'purchased', purchased_at = clock_timestamp()
  WHERE id = _purchase.id RETURNING * INTO _purchase;

  INSERT INTO private.gift_reward_events (purchase_id, reward_pool_points)
  VALUES (_purchase.id, _purchase.price_credits_snapshot::NUMERIC * 0.10);

  RETURN jsonb_build_object(
    'purchase_id', _purchase.id, 'attachment_id', _purchase.attachment_id,
    'gift_id', _purchase.gift_id, 'balance', _balance,
    'message', to_jsonb(_gift_message), 'already_purchased', FALSE
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.open_attachment_gift_purchase(
  _attachment_id UUID,
  _purchase_id UUID,
  _idempotency_key UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _client_id UUID := auth.uid();
  _purchase public.gift_attachment_purchases%ROWTYPE;
  _session private.gift_attachment_open_sessions%ROWTYPE;
  _attachment public.message_attachments%ROWTYPE;
  _conversation public.conversations%ROWTYPE;
BEGIN
  IF _client_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF _idempotency_key IS NULL THEN RAISE EXCEPTION 'idempotency_key_required'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('gift-open:' || _client_id || ':' || _idempotency_key, 0));
  SELECT * INTO _session FROM private.gift_attachment_open_sessions session
  WHERE session.client_id = _client_id AND session.idempotency_key = _idempotency_key;
  IF FOUND THEN
    IF _session.attachment_id IS DISTINCT FROM _attachment_id OR _session.purchase_id IS DISTINCT FROM _purchase_id THEN
      RAISE EXCEPTION 'idempotency_key_reused';
    END IF;
    RETURN jsonb_build_object('session_id', _session.id, 'expires_at', _session.expires_at, 'already_opened', TRUE);
  END IF;

  -- Follow purchase's attachment -> conversation -> purchase order. The join
  -- scopes the first lock to the caller's receipt; it does not lock purchase.
  SELECT attachment.* INTO _attachment
  FROM public.message_attachments attachment
  JOIN public.gift_attachment_purchases purchase ON purchase.attachment_id = attachment.id
  WHERE attachment.id = _attachment_id AND purchase.id = _purchase_id AND purchase.client_id = _client_id
  FOR SHARE OF attachment;
  IF NOT FOUND THEN RAISE EXCEPTION 'gift_purchase_not_available'; END IF;

  SELECT conversation.* INTO _conversation
  FROM public.messages message JOIN public.conversations conversation ON conversation.id = message.conversation_id
  WHERE message.id = _attachment.message_id FOR SHARE OF conversation;

  SELECT * INTO _purchase FROM public.gift_attachment_purchases purchase
  WHERE purchase.id = _purchase_id AND purchase.client_id = _client_id FOR UPDATE;
  IF NOT FOUND OR _purchase.attachment_id IS DISTINCT FROM _attachment_id THEN
    RAISE EXCEPTION 'gift_purchase_not_available';
  END IF;
  IF _purchase.status <> 'purchased' THEN RAISE EXCEPTION 'gift_purchase_already_consumed'; END IF;

  IF _conversation.id IS DISTINCT FROM _purchase.conversation_id
    OR _conversation.client_id IS DISTINCT FROM _client_id
    OR _conversation.status = 'closed'::public.conversation_status
    OR _conversation.client_hidden_at IS NOT NULL THEN RAISE EXCEPTION 'conversation_access_denied'; END IF;
  IF _attachment.view_mode IS DISTINCT FROM 'paid_open'
    OR _attachment.required_gift_id IS DISTINCT FROM _purchase.gift_id THEN
    RAISE EXCEPTION 'gift_attachment_not_available';
  END IF;
  PERFORM private.ensure_gift_media_access(_client_id, _conversation.id, _attachment.media_asset_id);

  INSERT INTO private.gift_attachment_open_sessions (
    purchase_id, attachment_id, client_id, idempotency_key, expires_at
  ) VALUES (
    _purchase.id, _attachment_id, _client_id, _idempotency_key, clock_timestamp() + interval '60 seconds'
  ) RETURNING * INTO _session;
  UPDATE public.gift_attachment_purchases
  SET status = 'opened', opened_at = _session.opened_at WHERE id = _purchase.id;
  RETURN jsonb_build_object('session_id', _session.id, 'expires_at', _session.expires_at, 'already_opened', FALSE);
END;
$$;
