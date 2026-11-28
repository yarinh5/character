CREATE OR REPLACE FUNCTION private.send_sticker_message(_conversation_id uuid, _sticker_id uuid, _idempotency_key uuid, _actor_kind text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
DECLARE
  _user_id UUID := auth.uid();
  _operator_guard RECORD;
  _operator_id UUID;
  _client_guard RECORD;
  _client_id UUID;
  _sticker RECORD;
  _attempt private.sticker_send_attempts%ROWTYPE;
  _message public.messages%ROWTYPE;
  _message_sticker public.message_stickers%ROWTYPE;
  _charge public.credit_transactions%ROWTYPE;
  _conversation_character_id UUID;
  _payout_operator_id UUID;
  _payout_user_id UUID;
  _client_balance INTEGER;
  _client_balance_after INTEGER;
  _payout_balance_after INTEGER;
  _fingerprint TEXT := format('sticker:%s:%s:%s', _actor_kind, _conversation_id, _sticker_id);
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _user_id IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  IF _idempotency_key IS NULL THEN
    RAISE EXCEPTION 'sticker_idempotency_key_required';
  END IF;

  IF _actor_kind = 'client' THEN
    SELECT * INTO _client_guard
    FROM private.assert_client_can_send_sticker_message(_conversation_id);
    _client_id := _client_guard.user_id;
  ELSIF _actor_kind = 'operator' THEN
    SELECT * INTO _operator_guard
    FROM private.assert_operator_can_send_conversation_message(_conversation_id);
    _operator_id := _operator_guard.operator_id;
  ELSIF _actor_kind = 'admin' THEN
    SELECT * INTO _operator_guard
    FROM private.assert_admin_can_send_conversation_message(_conversation_id);
    _operator_id := _operator_guard.operator_id;
  ELSE
    RAISE EXCEPTION 'invalid_sticker_sender';
  END IF;

  SELECT conversation.character_id INTO _conversation_character_id
  FROM public.conversations conversation
  WHERE conversation.id = _conversation_id;

  SELECT * INTO _attempt
  FROM private.sticker_send_attempts attempt
  WHERE attempt.actor_user_id = _user_id
    AND attempt.idempotency_key = _idempotency_key
  FOR UPDATE;

  IF FOUND THEN
    IF _attempt.request_fingerprint <> _fingerprint THEN
      RAISE EXCEPTION 'sticker_idempotency_key_reused';
    END IF;

    IF _attempt.status <> 'succeeded' OR _attempt.message_id IS NULL THEN
      RAISE EXCEPTION 'sticker_send_in_progress';
    END IF;

    SELECT * INTO _message FROM public.messages message WHERE message.id = _attempt.message_id;
    SELECT * INTO _message_sticker FROM public.message_stickers message_sticker
    WHERE message_sticker.message_id = _attempt.message_id;

    IF _attempt.charged_transaction_id IS NOT NULL THEN
      SELECT * INTO _charge
      FROM public.credit_transactions transaction
      WHERE transaction.id = _attempt.charged_transaction_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'sticker_attempt_payment_invariant_failed';
      END IF;
    END IF;

    RETURN jsonb_build_object(
      'message', to_jsonb(_message),
      'message_sticker', jsonb_build_object(
        'id', _message_sticker.id,
        'message_id', _message_sticker.message_id,
        'sticker_id', _message_sticker.sticker_id,
        'sticker_name_snapshot', _message_sticker.sticker_name_snapshot,
        'collection_name_snapshot', _message_sticker.collection_name_snapshot,
        'created_at', _message_sticker.created_at
      ),
      'balance', CASE WHEN _actor_kind = 'client' AND _attempt.charged_transaction_id IS NOT NULL THEN _charge.balance_after ELSE NULL END,
      'already_sent', TRUE
    );
  END IF;

  IF private.setting_bool('stickers_enabled', false) IS NOT TRUE THEN
    RAISE EXCEPTION 'stickers_disabled';
  END IF;

  SELECT
    sticker.id,
    sticker.name AS sticker_name,
    sticker.price_credits,
    collection.name AS collection_name
  INTO _sticker
  FROM public.stickers sticker
  JOIN public.sticker_collections collection ON collection.id = sticker.collection_id
  WHERE sticker.id = _sticker_id
    AND sticker.is_active = TRUE
    AND sticker.ingest_status = 'ready'
    AND collection.is_active = TRUE
    AND (collection.character_id IS NULL OR collection.character_id = _conversation_character_id)
  FOR UPDATE OF sticker;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'sticker_not_available';
  END IF;

  IF _actor_kind = 'client' AND _sticker.price_credits > 0 THEN
    SELECT resolved.operator_id, resolved.user_id
    INTO _payout_operator_id, _payout_user_id
    FROM private.resolve_paid_sticker_payout_operator(_conversation_id) resolved;

    IF _payout_operator_id IS NULL OR _payout_user_id IS NULL THEN
      RAISE EXCEPTION 'paid_sticker_requires_operator_context';
    END IF;

    IF _payout_user_id = _client_guard.user_id THEN
      RAISE EXCEPTION 'paid_sticker_invalid_payout_operator';
    END IF;
  END IF;

  INSERT INTO private.sticker_send_attempts (
    actor_user_id,
    actor_kind,
    conversation_id,
    sticker_id,
    idempotency_key,
    request_fingerprint,
    price_credits_snapshot
  )
  VALUES (
    _user_id,
    _actor_kind,
    _conversation_id,
    _sticker.id,
    _idempotency_key,
    _fingerprint,
    _sticker.price_credits
  )
  ON CONFLICT (actor_user_id, idempotency_key) DO NOTHING
  RETURNING * INTO _attempt;

  IF NOT FOUND THEN
    SELECT * INTO _attempt
    FROM private.sticker_send_attempts attempt
    WHERE attempt.actor_user_id = _user_id
      AND attempt.idempotency_key = _idempotency_key
    FOR UPDATE;

    IF _attempt.request_fingerprint <> _fingerprint THEN
      RAISE EXCEPTION 'sticker_idempotency_key_reused';
    END IF;

    IF _attempt.status <> 'succeeded' OR _attempt.message_id IS NULL THEN
      RAISE EXCEPTION 'sticker_send_in_progress';
    END IF;

    SELECT * INTO _message FROM public.messages message WHERE message.id = _attempt.message_id;
    SELECT * INTO _message_sticker FROM public.message_stickers message_sticker
    WHERE message_sticker.message_id = _attempt.message_id;

    IF _attempt.charged_transaction_id IS NOT NULL THEN
      SELECT * INTO _charge FROM public.credit_transactions transaction
      WHERE transaction.id = _attempt.charged_transaction_id;
    END IF;

    RETURN jsonb_build_object(
      'message', to_jsonb(_message),
      'message_sticker', jsonb_build_object(
        'id', _message_sticker.id,
        'message_id', _message_sticker.message_id,
        'sticker_id', _message_sticker.sticker_id,
        'sticker_name_snapshot', _message_sticker.sticker_name_snapshot,
        'collection_name_snapshot', _message_sticker.collection_name_snapshot,
        'created_at', _message_sticker.created_at
      ),
      'balance', CASE WHEN _actor_kind = 'client' AND _attempt.charged_transaction_id IS NOT NULL THEN _charge.balance_after ELSE NULL END,
      'already_sent', TRUE
    );
  END IF;

  PERFORM private.consume_sticker_send_rate_limit(_conversation_id, _user_id, _actor_kind);

  IF _actor_kind = 'client' AND _sticker.price_credits > 0 THEN
    INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
    VALUES
      (_client_guard.user_id, 0, 0, 0),
      (_payout_user_id, 0, 0, 0)
    ON CONFLICT (user_id) DO NOTHING;

    IF _client_guard.user_id < _payout_user_id THEN
      SELECT wallet.balance INTO _client_balance
      FROM public.credit_wallets wallet
      WHERE wallet.user_id = _client_guard.user_id
      FOR UPDATE;

      PERFORM 1
      FROM public.credit_wallets wallet
      WHERE wallet.user_id = _payout_user_id
      FOR UPDATE;
    ELSE
      PERFORM 1
      FROM public.credit_wallets wallet
      WHERE wallet.user_id = _payout_user_id
      FOR UPDATE;

      SELECT wallet.balance INTO _client_balance
      FROM public.credit_wallets wallet
      WHERE wallet.user_id = _client_guard.user_id
      FOR UPDATE;
    END IF;

    IF COALESCE(_client_balance, 0) < _sticker.price_credits THEN
      RAISE EXCEPTION 'insufficient_credits';
    END IF;

    UPDATE public.credit_wallets
    SET
      balance = balance - _sticker.price_credits,
      lifetime_spent = lifetime_spent + _sticker.price_credits
    WHERE user_id = _client_guard.user_id
    RETURNING balance INTO _client_balance_after;

    UPDATE public.credit_wallets
    SET
      balance = balance + _sticker.price_credits,
      lifetime_earned = lifetime_earned + _sticker.price_credits
    WHERE user_id = _payout_user_id
    RETURNING balance INTO _payout_balance_after;
  END IF;

  -- The authorized Operator's message cannot predate its active cycle on a clock step.
  INSERT INTO public.messages (
    conversation_id,
    sender_type,
    sender_id,
    operator_id,
    content,
    created_at
  )
  VALUES (
    _conversation_id,
    CASE WHEN _actor_kind = 'client' THEN 'client'::public.sender_type ELSE 'operator'::public.sender_type END,
    _user_id,
    _operator_id,
    '[sticker]',
    GREATEST(clock_timestamp(), (
      SELECT cycle.started_at
      FROM public.conversation_handling_cycles AS cycle
      WHERE _actor_kind = 'operator'
        AND cycle.conversation_id = _conversation_id
        AND cycle.operator_id = _operator_id
        AND cycle.ended_at IS NULL
    ))
  )
  RETURNING * INTO _message;

  IF _actor_kind = 'client' AND _sticker.price_credits > 0 THEN
    INSERT INTO public.credit_transactions (
      user_id,
      amount,
      balance_after,
      type,
      reason,
      message_id,
      metadata
    )
    VALUES (
      _client_guard.user_id,
      -_sticker.price_credits,
      _client_balance_after,
      'sticker_spend',
      'paid_sticker_send',
      _message.id,
      jsonb_build_object(
        'sticker_id', _sticker.id,
        'price_credits_snapshot', _sticker.price_credits,
        'payout_operator_id', _payout_operator_id,
        'source', 'send_client_sticker_message'
      )
    )
    RETURNING * INTO _charge;

    INSERT INTO public.credit_transactions (
      user_id,
      amount,
      balance_after,
      type,
      reason,
      message_id,
      metadata
    )
    VALUES (
      _payout_user_id,
      _sticker.price_credits,
      _payout_balance_after,
      'sticker_payout',
      'paid_sticker_payout',
      _message.id,
      jsonb_build_object(
        'sticker_id', _sticker.id,
        'price_credits_snapshot', _sticker.price_credits,
        'payer_client_id', _client_guard.user_id,
        'payout_operator_id', _payout_operator_id,
        'source', 'send_client_sticker_message'
      )
    )
    RETURNING id INTO _attempt.payout_transaction_id;
  END IF;

  INSERT INTO public.message_stickers (
    message_id,
    sticker_id,
    sticker_name_snapshot,
    collection_name_snapshot,
    price_credits_snapshot,
    payer_client_id,
    charged_transaction_id,
    payout_operator_id,
    payout_transaction_id
  )
  VALUES (
    _message.id,
    _sticker.id,
    _sticker.sticker_name,
    _sticker.collection_name,
    _sticker.price_credits,
    CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _client_id ELSE NULL END,
    CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _charge.id ELSE NULL END,
    CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _payout_operator_id ELSE NULL END,
    CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _attempt.payout_transaction_id ELSE NULL END
  )
  RETURNING * INTO _message_sticker;

  UPDATE private.sticker_send_attempts
  SET
    message_id = _message.id,
    charged_transaction_id = CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _charge.id ELSE NULL END,
    payout_operator_id = CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _payout_operator_id ELSE NULL END,
    payout_transaction_id = CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _attempt.payout_transaction_id ELSE NULL END,
    status = 'succeeded',
    updated_at = clock_timestamp()
  WHERE id = _attempt.id;

  IF _actor_kind = 'admin' THEN
    INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (
      _user_id,
      'admin_sticker.message_sent',
      'message_sticker',
      _message_sticker.id::TEXT,
      jsonb_build_object(
        'actor_kind', 'admin',
        'conversation_id', _conversation_id,
        'sticker_id', _sticker.id,
        'message_id', _message.id
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'message', to_jsonb(_message),
    'message_sticker', jsonb_build_object(
      'id', _message_sticker.id,
      'message_id', _message_sticker.message_id,
      'sticker_id', _message_sticker.sticker_id,
      'sticker_name_snapshot', _message_sticker.sticker_name_snapshot,
      'collection_name_snapshot', _message_sticker.collection_name_snapshot,
      'created_at', _message_sticker.created_at
    ),
    'balance', CASE WHEN _actor_kind = 'client' AND _sticker.price_credits > 0 THEN _client_balance_after ELSE NULL END,
    'already_sent', FALSE
  );
END;
$function$;
