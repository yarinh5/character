-- Regular Gift receipts use the existing sticker send attempt. Both kinds of Gift
-- purchase enter the same reward event trigger, with exactly one source receipt.
ALTER TABLE private.gift_reward_events
  ALTER COLUMN purchase_id DROP NOT NULL,
  ADD COLUMN sticker_send_attempt_id uuid UNIQUE REFERENCES private.sticker_send_attempts(id) ON DELETE RESTRICT,
  ADD CONSTRAINT gift_reward_event_source_check CHECK (num_nonnulls(purchase_id, sticker_send_attempt_id) = 1);

ALTER TABLE public.message_stickers
  ADD COLUMN is_gift_purchase boolean NOT NULL DEFAULT false,
  DROP CONSTRAINT message_stickers_payment_shape_check,
  ADD CONSTRAINT message_stickers_payment_shape_check CHECK (
    (NOT is_gift_purchase AND num_nonnulls(payer_client_id, charged_transaction_id,
      payout_operator_id, payout_transaction_id) = 0)
    OR (price_credits_snapshot > 0 AND payer_client_id IS NOT NULL AND charged_transaction_id IS NOT NULL
      AND num_nonnulls(payout_operator_id, payout_transaction_id) = CASE WHEN is_gift_purchase THEN 0 ELSE 2 END)
  );

ALTER TABLE private.sticker_send_attempts
  ADD COLUMN is_gift_purchase boolean NOT NULL DEFAULT false,
  DROP CONSTRAINT sticker_send_attempts_payment_shape_check,
  ADD CONSTRAINT sticker_send_attempts_payment_shape_check CHECK (
    status <> 'succeeded'
    OR (NOT is_gift_purchase AND num_nonnulls(charged_transaction_id, payout_operator_id, payout_transaction_id) = 0)
    OR (price_credits_snapshot > 0 AND charged_transaction_id IS NOT NULL
      AND num_nonnulls(payout_operator_id, payout_transaction_id) = CASE WHEN is_gift_purchase THEN 0 ELSE 2 END)
  );

CREATE FUNCTION private.send_sticker_message(
  _conversation_id uuid, _sticker_id uuid, _idempotency_key uuid, _actor_kind text, _accepted_price_credits integer
)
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
  _is_gift_purchase BOOLEAN;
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
    sticker.is_gift,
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

  _is_gift_purchase := _actor_kind = 'client' AND _sticker.is_gift;
  -- The three-argument Client API can still replay historical purchases and send ordinary stickers.
  IF _actor_kind = 'client' AND (_is_gift_purchase OR _accepted_price_credits IS NOT NULL)
    AND _sticker.price_credits IS DISTINCT FROM _accepted_price_credits THEN
    RAISE EXCEPTION 'sticker_price_changed';
  END IF;

  IF _actor_kind = 'client' AND _sticker.price_credits > 0 AND NOT _is_gift_purchase THEN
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
    is_gift_purchase,
    price_credits_snapshot
  )
  VALUES (
    _user_id,
    _actor_kind,
    _conversation_id,
    _sticker.id,
    _idempotency_key,
    _fingerprint,
    _is_gift_purchase,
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
    SELECT wallet_id, 0, 0, 0 FROM unnest(ARRAY[_client_id, _payout_user_id]) AS wallet(wallet_id)
    WHERE wallet_id IS NOT NULL ORDER BY wallet_id
    ON CONFLICT (user_id) DO NOTHING;

    PERFORM 1 FROM public.credit_wallets
    WHERE user_id IN (_client_id, _payout_user_id) ORDER BY user_id FOR UPDATE;

    UPDATE public.credit_wallets
    SET balance = balance - _sticker.price_credits,
        lifetime_spent = lifetime_spent + _sticker.price_credits
    WHERE user_id = _client_id AND balance >= _sticker.price_credits
    RETURNING balance INTO _client_balance_after;
    IF NOT FOUND THEN RAISE EXCEPTION 'insufficient_credits'; END IF;

    IF NOT _is_gift_purchase THEN
      UPDATE public.credit_wallets
      SET balance = balance + _sticker.price_credits,
          lifetime_earned = lifetime_earned + _sticker.price_credits
      WHERE user_id = _payout_user_id
      RETURNING balance INTO _payout_balance_after;
    END IF;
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
      CASE WHEN _is_gift_purchase THEN 'regular_gift_purchase' ELSE 'paid_sticker_send' END,
      _message.id,
      jsonb_build_object(
        'sticker_id', _sticker.id,
        'price_credits_snapshot', _sticker.price_credits,
        'payout_operator_id', _payout_operator_id,
        'source', 'send_client_sticker_message'
      )
    )
    RETURNING * INTO _charge;
  END IF;

  IF _payout_user_id IS NOT NULL THEN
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
    is_gift_purchase,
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
    _is_gift_purchase,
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

  IF _is_gift_purchase THEN
    INSERT INTO private.gift_reward_events (sticker_send_attempt_id, reward_pool_points)
    VALUES (_attempt.id, _sticker.price_credits::numeric * 0.10);
    PERFORM private.count_client_level_message(_message.id, 'gift', TRUE);
  END IF;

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

REVOKE ALL ON FUNCTION private.send_sticker_message(uuid, uuid, uuid, text, integer)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.send_sticker_message(
  _conversation_id uuid, _sticker_id uuid, _idempotency_key uuid, _actor_kind text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  RETURN private.send_sticker_message(_conversation_id, _sticker_id, _idempotency_key, _actor_kind, NULL);
END;
$$;

CREATE FUNCTION public.send_client_sticker_message(
  _conversation_id uuid, _sticker_id uuid, _idempotency_key uuid, _accepted_price_credits integer
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  RETURN private.send_sticker_message(_conversation_id, _sticker_id, _idempotency_key, 'client', _accepted_price_credits);
END;
$$;
REVOKE ALL ON FUNCTION public.send_client_sticker_message(uuid, uuid, uuid, integer)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.send_client_sticker_message(uuid, uuid, uuid, integer) TO authenticated;

CREATE OR REPLACE FUNCTION private.distribute_gift_reward_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _eligible_count integer;
  _eligible_operator_ids uuid[] := ARRAY[]::uuid[];
  _eligibility_evaluated_at timestamptz := clock_timestamp();
  _pool_micros bigint;
  _base_micros bigint;
  _remainder bigint;
  _ordinal integer := 0;
  _amount numeric(18, 6);
  _balance numeric(18, 6);
  _transaction_id uuid;
  _distributed_micros bigint := 0;
  _operator record;
  _heartbeat_stale_minutes integer := GREATEST(private.setting_int('operator_heartbeat_stale_minutes', 5), 1);
BEGIN
  SELECT COALESCE(array_agg(operator.id ORDER BY operator.id), ARRAY[]::uuid[])
  INTO _eligible_operator_ids
  FROM public.operators operator
  WHERE operator.is_active = TRUE
    AND operator.deleted_at IS NULL
    AND operator.presence_status = 'online'
    AND operator.last_seen_at >= _eligibility_evaluated_at - make_interval(mins => _heartbeat_stale_minutes)
    AND EXISTS (
      SELECT 1 FROM public.user_roles role
      WHERE role.user_id = operator.user_id AND role.role = 'operator'
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.user_roles role
      WHERE role.user_id = operator.user_id AND role.role = 'admin'
    );

  _eligible_count := cardinality(_eligible_operator_ids);

  IF _eligible_count = 0 THEN
    UPDATE private.gift_reward_events
    SET status = 'distributed', eligible_operator_count = 0,
        eligibility_evaluated_at = _eligibility_evaluated_at,
        distributed_points = 0, unallocated_points = NEW.reward_pool_points,
        processed_at = clock_timestamp()
    WHERE id = NEW.id;
    RETURN NEW;
  END IF;

  _pool_micros := round(NEW.reward_pool_points * 1000000)::bigint;
  _base_micros := _pool_micros / _eligible_count;
  _remainder := mod(_pool_micros, _eligible_count);

  FOR _operator IN
    SELECT eligible.operator_id AS id
    FROM unnest(_eligible_operator_ids) WITH ORDINALITY AS eligible(operator_id, ordinal)
    ORDER BY eligible.ordinal
  LOOP
    _ordinal := _ordinal + 1;
    _amount := (_base_micros + CASE WHEN _ordinal <= _remainder THEN 1 ELSE 0 END)::numeric / 1000000;
    IF _amount <= 0 THEN CONTINUE; END IF;
    _distributed_micros := _distributed_micros + round(_amount * 1000000)::bigint;

    INSERT INTO public.operator_point_wallets (operator_id)
    VALUES (_operator.id) ON CONFLICT (operator_id) DO NOTHING;
    PERFORM 1 FROM public.operator_point_wallets wallet
    WHERE wallet.operator_id = _operator.id FOR UPDATE;
    UPDATE public.operator_point_wallets
    SET balance = balance + _amount,
        lifetime_earned = lifetime_earned + _amount,
        updated_at = clock_timestamp()
    WHERE operator_id = _operator.id
    RETURNING balance INTO _balance;

    INSERT INTO public.operator_point_transactions (
      operator_id, amount, balance_after, event_type, gift_reward_event_id, reason, metadata
    ) VALUES (
      _operator.id, _amount, _balance, 'gift_pool', NEW.id, 'Gift reward pool allocation',
      jsonb_strip_nulls(jsonb_build_object('purchase_id', NEW.purchase_id,
        'sticker_send_attempt_id', NEW.sticker_send_attempt_id, 'rule_version', NEW.rule_version))
    ) RETURNING id INTO _transaction_id;

    INSERT INTO private.gift_reward_allocations (
      gift_reward_event_id, operator_id, amount, point_transaction_id
    ) VALUES (NEW.id, _operator.id, _amount, _transaction_id);
  END LOOP;

  UPDATE private.gift_reward_events
  SET status = 'distributed', eligible_operator_count = _eligible_count,
      eligibility_evaluated_at = _eligibility_evaluated_at,
      distributed_points = _distributed_micros::numeric / 1000000,
      unallocated_points = NEW.reward_pool_points - (_distributed_micros::numeric / 1000000),
      processed_at = clock_timestamp()
  WHERE id = NEW.id;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_admin_completion_exception_cases(
  _kind TEXT DEFAULT NULL,
  _before_occurred_at TIMESTAMPTZ DEFAULT NULL,
  _before_kind TEXT DEFAULT NULL,
  _before_id UUID DEFAULT NULL,
  _page_size INTEGER DEFAULT 101
)
RETURNS TABLE (
  kind TEXT,
  id UUID,
  occurred_at TIMESTAMPTZ,
  code TEXT,
  subject_id UUID
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL OR public.is_admin() IS NOT TRUE THEN
    RAISE EXCEPTION 'admin_required' USING ERRCODE = '42501';
  END IF;
  IF _kind IS NOT NULL AND _kind NOT IN (
    'allocation', 'gift_failed', 'gift_unallocated', 'media_cleanup',
    'account_deletion_blocked', 'account_deletion_failed',
    'conversation_deletion_blocked', 'conversation_deletion_failed'
  ) THEN
    RAISE EXCEPTION 'invalid_exception_kind';
  END IF;
  IF (num_nonnulls(_before_occurred_at, _before_kind, _before_id) NOT IN (0, 3)) THEN
    RAISE EXCEPTION 'invalid_exception_cursor';
  END IF;
  IF _page_size IS NULL OR _page_size < 1 OR _page_size > 101 THEN
    RAISE EXCEPTION 'invalid_page_size';
  END IF;

  RETURN QUERY
  WITH cases AS (
    SELECT 'allocation'::TEXT AS kind, issue.id, issue.created_at AS occurred_at,
      issue.issue_kind AS code, issue.conversation_id AS subject_id
    FROM private.handling_reconciliation_issues issue
    WHERE issue.status = 'unresolved'
    UNION ALL
    SELECT 'gift_failed'::TEXT, event.id, event.created_at,
      event.failure_code, COALESCE(purchase.conversation_id, attempt.conversation_id)
    FROM private.gift_reward_events event
    LEFT JOIN public.gift_attachment_purchases purchase ON purchase.id = event.purchase_id
    LEFT JOIN private.sticker_send_attempts attempt ON attempt.id = event.sticker_send_attempt_id
    WHERE event.status = 'failed'
    UNION ALL
    SELECT 'gift_unallocated'::TEXT, event.id, event.created_at,
      NULL::TEXT, COALESCE(purchase.conversation_id, attempt.conversation_id)
    FROM private.gift_reward_events event
    LEFT JOIN public.gift_attachment_purchases purchase ON purchase.id = event.purchase_id
    LEFT JOIN private.sticker_send_attempts attempt ON attempt.id = event.sticker_send_attempt_id
    WHERE event.status = 'distributed' AND event.unallocated_points > 0
    UNION ALL
    SELECT 'media_cleanup'::TEXT, upload.id, upload.created_at,
      upload.cleanup_error_code, upload.conversation_id
    FROM public.client_media_uploads upload
    WHERE upload.status = 'cleanup_failed'
    UNION ALL
    SELECT 'account_deletion_blocked'::TEXT, request.id, request.requested_at,
      request.failure_code, request.user_id
    FROM public.account_deletion_requests request
    WHERE request.status = 'blocked_retention'
    UNION ALL
    SELECT 'account_deletion_failed'::TEXT, request.id, request.requested_at,
      request.failure_code, request.user_id
    FROM public.account_deletion_requests request
    WHERE request.status = 'failed'
    UNION ALL
    SELECT 'conversation_deletion_blocked'::TEXT, request.id, request.requested_at,
      request.failure_code, request.conversation_id
    FROM public.conversation_deletion_requests request
    WHERE request.status = 'blocked_retention'
    UNION ALL
    SELECT 'conversation_deletion_failed'::TEXT, request.id, request.requested_at,
      request.failure_code, request.conversation_id
    FROM public.conversation_deletion_requests request
    WHERE request.status = 'failed'
  )
  SELECT cases.kind, cases.id, cases.occurred_at, cases.code, cases.subject_id
  FROM cases
  WHERE (_kind IS NULL OR cases.kind = _kind)
    AND (_before_occurred_at IS NULL OR
      (cases.occurred_at, cases.kind, cases.id) <
      (_before_occurred_at, _before_kind, _before_id))
  ORDER BY cases.occurred_at DESC, cases.kind DESC, cases.id DESC
  LIMIT _page_size;
END;
$$;

-- One request from another tab can acknowledge the same unconsumed entitlement.
-- Remember that request even after the entitlement is consumed. Historical purchases
-- retain their original keys and every previously paid-for opening remains available.
CREATE TABLE private.gift_attachment_purchase_aliases (
  client_id uuid NOT NULL,
  idempotency_key uuid NOT NULL,
  purchase_id uuid NOT NULL REFERENCES public.gift_attachment_purchases(id) ON DELETE RESTRICT,
  PRIMARY KEY (client_id, idempotency_key)
);
REVOKE ALL ON private.gift_attachment_purchase_aliases FROM PUBLIC, anon, authenticated, service_role;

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

  SELECT * INTO _purchase FROM public.gift_attachment_purchases purchase
  WHERE purchase.id = _purchase_id AND purchase.client_id = _client_id FOR UPDATE;
  IF NOT FOUND OR _purchase.attachment_id IS DISTINCT FROM _attachment_id THEN
    RAISE EXCEPTION 'gift_purchase_not_available';
  END IF;
  IF _purchase.status <> 'purchased' THEN RAISE EXCEPTION 'gift_purchase_already_consumed'; END IF;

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

DROP FUNCTION public.admin_adjust_operator_points(uuid, numeric, text);
CREATE FUNCTION public.admin_adjust_operator_points(
  _operator_id uuid,
  _amount numeric,
  _reason text,
  _idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _actor uuid := auth.uid();
  _amount_clean numeric(18, 6) := round(COALESCE(_amount, 0), 6);
  _reason_clean text := btrim(COALESCE(_reason, ''));
  _balance numeric(18, 6);
  _prior public.operator_point_transactions%ROWTYPE;
BEGIN
  IF _actor IS NULL OR NOT public.is_admin() THEN RAISE EXCEPTION 'admin_required'; END IF;
  PERFORM private.ensure_recovery_business_open();
  IF _idempotency_key IS NULL THEN RAISE EXCEPTION 'operator_point_adjustment_key_required'; END IF;
  IF _amount_clean = 0 THEN RAISE EXCEPTION 'operator_point_adjustment_required'; END IF;
  IF char_length(_reason_clean) < 3 OR char_length(_reason_clean) > 500 THEN
    RAISE EXCEPTION 'operator_point_adjustment_reason_required';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('admin-points:' || _idempotency_key, 0));
  SELECT * INTO _prior FROM public.operator_point_transactions WHERE id = _idempotency_key;
  IF FOUND THEN
    IF _prior.event_type IS DISTINCT FROM 'admin_adjustment'
      OR _prior.operator_id IS DISTINCT FROM _operator_id OR _prior.amount IS DISTINCT FROM _amount_clean
      OR _prior.reason IS DISTINCT FROM _reason_clean OR _prior.metadata->>'actor_user_id' IS DISTINCT FROM _actor::text
      OR _prior.metadata->'idempotent_request' IS DISTINCT FROM 'true'::jsonb THEN
      RAISE EXCEPTION 'operator_point_adjustment_idempotency_conflict';
    END IF;
    RETURN jsonb_build_object('operator_id', _prior.operator_id, 'amount', _prior.amount,
      'balance', _prior.balance_after, 'transaction_id', _prior.id);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.operators operator WHERE operator.id = _operator_id) THEN
    RAISE EXCEPTION 'operator_not_found';
  END IF;

  INSERT INTO public.operator_point_wallets (operator_id)
  VALUES (_operator_id) ON CONFLICT (operator_id) DO NOTHING;
  SELECT balance INTO _balance FROM public.operator_point_wallets
  WHERE operator_id = _operator_id FOR UPDATE;
  IF _balance + _amount_clean < 0 THEN RAISE EXCEPTION 'insufficient_operator_points'; END IF;

  UPDATE public.operator_point_wallets
  SET balance = balance + _amount_clean,
      lifetime_earned = lifetime_earned + GREATEST(_amount_clean, 0),
      lifetime_adjusted = lifetime_adjusted + _amount_clean,
      updated_at = clock_timestamp()
  WHERE operator_id = _operator_id RETURNING balance INTO _balance;

  INSERT INTO public.operator_point_transactions (
    id, operator_id, amount, balance_after, event_type, reason, metadata
  ) VALUES (
    _idempotency_key, _operator_id, _amount_clean, _balance, 'admin_adjustment', _reason_clean,
    jsonb_build_object('actor_user_id', _actor, 'rule_version', 'wp08-v1', 'idempotent_request', TRUE)
  );

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    _actor, 'operator_points.adjusted', 'operator', _operator_id::text,
    jsonb_build_object('amount', _amount_clean, 'balance_after', _balance,
      'reason', _reason_clean, 'point_transaction_id', _idempotency_key)
  );
  RETURN jsonb_build_object(
    'operator_id', _operator_id, 'amount', _amount_clean,
    'balance', _balance, 'transaction_id', _idempotency_key
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_adjust_operator_points(uuid, numeric, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_adjust_operator_points(uuid, numeric, text, uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';
