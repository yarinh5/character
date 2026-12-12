-- Inbound rewards are independent of scored replies and Gift pools.
ALTER TABLE public.operator_point_transactions
  ADD COLUMN source_client_message_id uuid UNIQUE,
  DROP CONSTRAINT operator_point_transactions_event_type_check,
  ADD CONSTRAINT operator_point_transactions_event_type_check CHECK (
    event_type IN ('response_reward', 'gift_pool', 'admin_adjustment', 'correction', 'client_message_reward')
  ),
  ADD CONSTRAINT operator_point_transactions_client_message_reward_check CHECK (
    (event_type = 'client_message_reward') = (source_client_message_id IS NOT NULL)
  );

CREATE TABLE private.pending_client_message_points (
  message_id uuid PRIMARY KEY,
  operator_id uuid NOT NULL,
  writer_xid xid8 NOT NULL DEFAULT pg_current_xact_id()
);
CREATE INDEX pending_client_message_points_writer_idx
  ON private.pending_client_message_points (writer_xid, operator_id);
ALTER TABLE private.pending_client_message_points ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.pending_client_message_points FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.is_client_message_point_operator(_operator_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.operators operator
    WHERE operator.id = _operator_id AND operator.is_active AND operator.deleted_at IS NULL
      AND EXISTS (
        SELECT 1 FROM public.user_roles r WHERE r.user_id = operator.user_id AND r.role = 'operator'
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.user_roles r WHERE r.user_id = operator.user_id AND r.role = 'admin'
      )
  );
$$;
REVOKE ALL ON FUNCTION private.is_client_message_point_operator(uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.queue_held_client_message_point()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO private.pending_client_message_points (message_id, operator_id)
  SELECT NEW.id, cycle.operator_id
  FROM public.conversation_handling_cycles cycle
  JOIN public.conversations conversation ON conversation.id = cycle.conversation_id
  WHERE cycle.conversation_id = NEW.conversation_id AND cycle.ended_at IS NULL
    AND conversation.assigned_operator_id = cycle.operator_id
    AND private.is_client_message_point_operator(cycle.operator_id)
  ON CONFLICT (message_id) DO NOTHING;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.queue_held_client_message_point() FROM PUBLIC, anon, authenticated, service_role;

-- Run after work-item routing, which can release a stale cycle for this message.
CREATE TRIGGER zz_queue_held_client_message_point
  AFTER INSERT ON public.messages
  FOR EACH ROW WHEN (NEW.sender_type = 'client' AND NEW.handling_effect = 'client_request')
  EXECUTE FUNCTION private.queue_held_client_message_point();

CREATE FUNCTION private.queue_waiting_client_message_points()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT private.is_client_message_point_operator(NEW.operator_id) THEN RETURN NEW; END IF;

  INSERT INTO private.pending_client_message_points (message_id, operator_id)
  SELECT message.id, NEW.operator_id
  FROM public.conversations conversation
  JOIN public.messages message ON message.conversation_id = conversation.id
  WHERE conversation.id = NEW.conversation_id AND conversation.needs_handling IS TRUE
    AND conversation.assigned_operator_id = NEW.operator_id
    AND message.sender_type = 'client' AND message.handling_effect = 'client_request'
    AND message.handling_sequence > COALESCE((
      SELECT max(reply.handling_sequence) FROM public.messages reply
      WHERE reply.conversation_id = NEW.conversation_id AND reply.handling_effect = 'staff_response'
    ), 0)
    AND NOT EXISTS (
      SELECT 1 FROM public.operator_point_transactions credited WHERE credited.source_client_message_id = message.id
    )
  ON CONFLICT (message_id) DO NOTHING;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.queue_waiting_client_message_points() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER queue_waiting_client_message_points
  AFTER INSERT ON public.conversation_handling_cycles
  FOR EACH ROW WHEN (NEW.ended_at IS NULL)
  EXECUTE FUNCTION private.queue_waiting_client_message_points();

CREATE FUNCTION private.lock_operator_point_wallets(_operators uuid[])
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  _operator_id uuid;
BEGIN
  FOR _operator_id IN SELECT DISTINCT id FROM unnest(_operators) AS operators(id) ORDER BY id
  LOOP
    INSERT INTO public.operator_point_wallets (operator_id)
    VALUES (_operator_id) ON CONFLICT (operator_id) DO NOTHING;
    PERFORM 1 FROM public.operator_point_wallets wallet WHERE wallet.operator_id = _operator_id FOR UPDATE;
  END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION private.lock_operator_point_wallets(uuid[]) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.settle_client_message_points()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  _writer xid8 := pg_current_xact_id();
  _operator_ids uuid[];
  _operator_id uuid;
  _messages uuid[];
  _count integer;
  _balance numeric(18, 6);
BEGIN
  SELECT array_agg(DISTINCT pending.operator_id ORDER BY pending.operator_id) INTO _operator_ids
  FROM private.pending_client_message_points pending WHERE pending.writer_xid = _writer;
  IF _operator_ids IS NULL THEN RETURN NULL; END IF;
  PERFORM private.lock_operator_point_wallets(_operator_ids);

  FOREACH _operator_id IN ARRAY _operator_ids
  LOOP
    SELECT array_agg(pending.message_id ORDER BY pending.message_id) INTO _messages
    FROM private.pending_client_message_points pending
    WHERE pending.writer_xid = _writer AND pending.operator_id = _operator_id
      AND NOT EXISTS (
        SELECT 1 FROM public.operator_point_transactions credited
        WHERE credited.source_client_message_id = pending.message_id
      );
    _count := COALESCE(cardinality(_messages), 0);
    IF _count = 0 THEN CONTINUE; END IF;

    UPDATE public.operator_point_wallets
    SET balance = balance + _count, lifetime_earned = lifetime_earned + _count, updated_at = clock_timestamp()
    WHERE operator_id = _operator_id RETURNING balance INTO _balance;

    INSERT INTO public.operator_point_transactions
      (operator_id, amount, balance_after, event_type, source_client_message_id, reason)
    SELECT _operator_id, 1, _balance - _count + entry.ordinal, 'client_message_reward', entry.id,
           'Client message handled'
    FROM unnest(_messages) WITH ORDINALITY AS entry(id, ordinal)
    ORDER BY entry.ordinal;
  END LOOP;

  DELETE FROM private.pending_client_message_points pending WHERE pending.writer_xid = _writer;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION private.settle_client_message_points() FROM PUBLIC, anon, authenticated, service_role;

-- Batch all awards (including automatic multi-operator allocation) before locking wallets.
CREATE CONSTRAINT TRIGGER settle_client_message_points
  AFTER INSERT ON private.pending_client_message_points
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.settle_client_message_points();

CREATE OR REPLACE FUNCTION private.distribute_gift_reward_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _eligible_count integer;
  _inbound_operator_ids uuid[];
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

  -- Lock the pending message recipient together with the Gift recipients, in UUID order.
  SELECT array_agg(DISTINCT pending.operator_id) INTO _inbound_operator_ids
  FROM private.pending_client_message_points pending
  WHERE pending.writer_xid = pg_current_xact_id();
  IF _inbound_operator_ids IS NOT NULL THEN
    PERFORM private.lock_operator_point_wallets(_eligible_operator_ids || _inbound_operator_ids);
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
