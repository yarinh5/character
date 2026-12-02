-- An unowned pending request retains its priority after its business-message window expires.
-- This optional first-response deadline starts only on acceptance of such a request.
ALTER TABLE public.conversations ADD COLUMN late_claim_expires_at timestamptz;

CREATE FUNCTION private.late_claim_deadline(
  _business_deadline timestamptz, _previous_deadline timestamptz, _accepted_at timestamptz
)
RETURNS timestamptz
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog
AS $$
  SELECT CASE WHEN COALESCE(_previous_deadline, _business_deadline) <= _accepted_at
              THEN _accepted_at + interval '180 seconds'
              ELSE _previous_deadline END;
$$;
REVOKE ALL ON FUNCTION private.late_claim_deadline(timestamptz, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

-- Only the Admin reassignment writer records this action with a reason and exact cycle.
CREATE FUNCTION private.has_documented_handling_transfer(_conversation_id uuid, _operator_id uuid, _cycle_id uuid)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = pg_catalog
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.audit_logs AS audit
    WHERE audit.action = 'conversation.reassigned' AND audit.entity_type = 'conversation'
      AND audit.entity_id = _conversation_id::text AND audit.actor_user_id IS NOT NULL
      AND audit.metadata->>'operator_id' = _operator_id::text
      AND audit.metadata->>'cycle_id' = _cycle_id::text
      AND char_length(btrim(audit.metadata->>'reason')) BETWEEN 3 AND 500
  );
$$;
REVOKE ALL ON FUNCTION private.has_documented_handling_transfer(uuid, uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.prepare_message_handling_shadow()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _conversation public.conversations%ROWTYPE;
  _classification RECORD;
  _mode TEXT;
  _event_at TIMESTAMPTZ := COALESCE(NEW.created_at, clock_timestamp());
BEGIN
  PERFORM private.acquire_handling_writer_barrier();

  SELECT *
  INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = NEW.conversation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation_not_found';
  END IF;

  IF _conversation.handling_state_initialized IS NOT TRUE THEN
    PERFORM private.initialize_conversation_handling_shadow_locked(NEW.conversation_id);

    SELECT *
    INTO _conversation
    FROM public.conversations conversation
    WHERE conversation.id = NEW.conversation_id;
  END IF;

  SELECT runtime.mode
  INTO _mode
  FROM private.handling_contract_runtime runtime
  WHERE runtime.singleton = TRUE;

  SELECT *
  INTO _classification
  FROM private.classify_message_handling_effect(
    NEW.conversation_id,
    NEW.sender_type,
    NEW.operator_id,
    _event_at
  );

  IF _mode = 'canonical'
     AND _classification.handling_effect = 'unclassified' THEN
    RAISE EXCEPTION 'handling_classification_required';
  END IF;

  NEW.handling_sequence := _conversation.handling_next_sequence;
  NEW.handling_cycle_id := _classification.handling_cycle_id;
  NEW.handling_effect := _classification.handling_effect;
  NEW.handling_metadata_version := 1;
  NEW.handling_classification_reason := _classification.classification_reason;
  NEW.handling_classified_at := clock_timestamp();

  UPDATE public.conversations
  SET handling_next_sequence = _conversation.handling_next_sequence + 1,
      last_handling_message_sequence = _conversation.handling_next_sequence,
      needs_handling = CASE
        WHEN _classification.handling_effect = 'client_request' THEN TRUE
        WHEN _classification.handling_effect = 'staff_response' THEN FALSE
        ELSE needs_handling
      END,
      pending_since = CASE
        WHEN _classification.handling_effect = 'client_request'
          THEN CASE
            WHEN needs_handling IS TRUE THEN pending_since
            ELSE _event_at
          END
        WHEN _classification.handling_effect = 'staff_response' THEN NULL
        ELSE pending_since
      END,
      last_business_message_at = CASE
        WHEN _classification.handling_effect IN ('client_request', 'staff_response')
          THEN _event_at
        ELSE last_business_message_at
      END,
      late_claim_expires_at = CASE
        WHEN _classification.handling_effect IN ('client_request', 'staff_response') THEN NULL
        ELSE late_claim_expires_at
      END,
      inactivity_expires_at = CASE
        WHEN _classification.handling_effect IN ('client_request', 'staff_response')
          THEN _event_at + interval '180 seconds'
        ELSE inactivity_expires_at
      END,
      handling_state_updated_at = clock_timestamp()
  WHERE id = NEW.conversation_id;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION private.finish_handling_cycle(
  _conversation_id uuid,
  _expected_operator_id uuid,
  _reason text,
  _event_at timestamptz DEFAULT clock_timestamp(),
  _expected_cycle_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _conversation public.conversations%ROWTYPE;
  _cycle public.conversation_handling_cycles%ROWTYPE;
  _work_item public.conversation_work_items%ROWTYPE;
  _operator public.operators%ROWTYPE;
  _heartbeat_stale_minutes integer := GREATEST(private.setting_int('operator_heartbeat_stale_minutes', 5), 1);
  _inactivity_expired boolean := false;
  _operator_expired boolean := false;
  _requeued boolean := false;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();

  IF _reason NOT IN ('released', 'reassigned', 'timeout', 'closed') THEN
    RAISE EXCEPTION 'invalid_handling_end_reason';
  END IF;

  IF _reason = 'timeout' THEN
    IF _expected_operator_id IS NULL OR _expected_cycle_id IS NULL THEN
      RAISE EXCEPTION 'stale_handling_expectation_required';
    END IF;
  END IF;

  SELECT * INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = _conversation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation_not_found';
  END IF;

  SELECT * INTO _cycle
  FROM public.conversation_handling_cycles cycle
  WHERE cycle.conversation_id = _conversation_id
    AND cycle.ended_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'released', false,
      'conversation_id', _conversation_id,
      'reason', _reason,
      'requeued', false
    );
  END IF;

  IF _expected_cycle_id IS NOT NULL
     AND _cycle.id IS DISTINCT FROM _expected_cycle_id THEN
    RETURN jsonb_build_object(
      'released', false,
      'conversation_id', _conversation_id,
      'reason', _reason,
      'requeued', false,
      'stale_candidate', true
    );
  END IF;

  IF _expected_operator_id IS NOT NULL
     AND _cycle.operator_id IS DISTINCT FROM _expected_operator_id THEN
    RAISE EXCEPTION 'conversation_not_responsible_operator';
  END IF;

  SELECT * INTO _work_item
  FROM public.conversation_work_items work_item
  WHERE work_item.id = _cycle.work_item_id
  FOR UPDATE;

  SELECT * INTO _operator
  FROM public.operators operator
  WHERE operator.id = _cycle.operator_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'released', false,
      'conversation_id', _conversation_id,
      'reason', _reason,
      'requeued', false,
      'stale_candidate', true
    );
  END IF;

  IF _reason = 'timeout' THEN
    _inactivity_expired := _conversation.inactivity_expires_at IS NOT NULL
      AND COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) <= _event_at;
    _operator_expired := _operator.is_active IS NOT TRUE
      OR _operator.deleted_at IS NOT NULL
      OR _operator.last_seen_at IS NULL
      OR _operator.last_seen_at < _event_at - make_interval(mins => _heartbeat_stale_minutes);

    IF NOT _inactivity_expired AND NOT _operator_expired THEN
      RETURN jsonb_build_object(
        'released', false,
        'conversation_id', _conversation_id,
        'cycle_id', _cycle.id,
        'reason', _reason,
        'requeued', false,
        'stale_candidate', true
      );
    END IF;
  END IF;

  UPDATE public.conversation_handling_cycles
  SET ended_at = _event_at,
      end_reason = _reason
  WHERE id = _cycle.id;

  UPDATE public.conversation_locks
  SET released_at = _event_at,
      released_by_user_id = CASE WHEN auth.uid() IS NOT NULL THEN auth.uid() ELSE released_by_user_id END,
      release_reason = CASE
        WHEN _reason = 'timeout' THEN 'heartbeat_timeout'
        ELSE _reason
      END
  WHERE conversation_id = _conversation_id
    AND locked_by_operator_id = _cycle.operator_id
    AND released_at IS NULL;

  UPDATE public.conversations
  SET assigned_operator_id = NULL,
      updated_at = clock_timestamp()
  WHERE id = _conversation_id
    AND assigned_operator_id = _cycle.operator_id;

  IF _reason = 'timeout' AND _operator_expired THEN
    UPDATE public.operators
    SET presence_status = 'offline'
    WHERE id = _operator.id;
  END IF;

  IF _work_item.id IS NOT NULL THEN
    IF _conversation.status = 'closed'::public.conversation_status THEN
      UPDATE public.conversation_work_items
      SET status = 'closed',
          responsible_operator_id = NULL,
          assigned_at = NULL,
          updated_at = clock_timestamp()
      WHERE id = _work_item.id;
    ELSIF _conversation.needs_handling IS TRUE THEN
      UPDATE public.conversation_work_items
      SET status = 'new',
          responsible_operator_id = NULL,
          assigned_at = NULL,
          last_activity_at = COALESCE(_conversation.pending_since, last_activity_at),
          updated_at = clock_timestamp()
      WHERE id = _work_item.id;
      _requeued := true;
    ELSE
      UPDATE public.conversation_work_items
      SET status = 'closed',
          responsible_operator_id = NULL,
          assigned_at = NULL,
          updated_at = clock_timestamp()
      WHERE id = _work_item.id;
    END IF;
  ELSIF _conversation.status <> 'closed'::public.conversation_status
        AND _conversation.needs_handling IS TRUE THEN
    INSERT INTO public.conversation_work_items (
      conversation_id, client_id, character_id, status,
      last_client_message_id, last_activity_at
    )
    SELECT
      _conversation.id,
      _conversation.client_id,
      _conversation.character_id,
      'new',
      message.id,
      COALESCE(_conversation.pending_since, message.created_at)
    FROM public.messages message
    WHERE message.conversation_id = _conversation.id
      AND message.sender_type = 'client'::public.sender_type
    ORDER BY message.handling_sequence DESC NULLS LAST, message.created_at DESC, message.id DESC
    LIMIT 1
    ON CONFLICT (conversation_id)
      WHERE status IN ('new', 'assigned', 'in_progress')
      DO UPDATE SET
        status = 'new',
        responsible_operator_id = NULL,
        assigned_at = NULL,
        last_client_message_id = EXCLUDED.last_client_message_id,
        last_activity_at = EXCLUDED.last_activity_at,
        updated_at = clock_timestamp();
    _requeued := true;
  END IF;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    auth.uid(),
    'conversation.handling_ended',
    'conversation',
    _conversation_id::text,
    jsonb_build_object(
      'cycle_id', _cycle.id,
      'operator_id', _cycle.operator_id,
      'reason', _reason,
      'timeout_cause', CASE
        WHEN _reason <> 'timeout' THEN NULL
        WHEN _inactivity_expired AND _operator_expired THEN 'inactivity_and_heartbeat'
        WHEN _inactivity_expired THEN 'inactivity'
        ELSE 'heartbeat'
      END,
      'needs_handling', _conversation.needs_handling,
      'requeued', _requeued
    )
  );

  RETURN jsonb_build_object(
    'released', true,
    'conversation_id', _conversation_id,
    'cycle_id', _cycle.id,
    'reason', _reason,
    'requeued', _requeued,
    'status', CASE WHEN _requeued THEN 'new' ELSE 'closed' END
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.return_stale_work_items_to_new(
  _fresh_operator_id uuid
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _heartbeat_stale_minutes integer := GREATEST(private.setting_int('operator_heartbeat_stale_minutes', 5), 1);
  _scan_at timestamptz := clock_timestamp();
  _candidate_conversation_ids uuid[] := ARRAY[]::uuid[];
  _candidate record;
  _result jsonb;
  _released_count integer := 0;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();

  -- Row locks live until transaction end. Lock every conversation selected by
  -- this scan before finish_handling_cycle can lock any operator row, so a
  -- later candidate cannot invert Admin's conversation -> operator order.
  FOR _candidate IN
    SELECT conversation.id AS conversation_id
    FROM public.conversation_handling_cycles cycle
    JOIN public.conversations conversation ON conversation.id = cycle.conversation_id
    JOIN public.operators operator ON operator.id = cycle.operator_id
    WHERE cycle.ended_at IS NULL
      AND conversation.status <> 'closed'::public.conversation_status
      AND (
        COALESCE(conversation.late_claim_expires_at, conversation.inactivity_expires_at) <= _scan_at
        OR (
          cycle.operator_id IS DISTINCT FROM _fresh_operator_id
          AND (
            operator.is_active IS NOT TRUE
            OR operator.deleted_at IS NOT NULL
            OR operator.last_seen_at IS NULL
            OR operator.last_seen_at < _scan_at - make_interval(mins => _heartbeat_stale_minutes)
          )
        )
      )
    ORDER BY conversation.id
    FOR UPDATE OF conversation
  LOOP
    _candidate_conversation_ids := array_append(
      _candidate_conversation_ids,
      _candidate.conversation_id
    );
  END LOOP;

  FOR _candidate IN
    SELECT
      cycle.conversation_id,
      cycle.id AS cycle_id,
      cycle.operator_id,
      conversation.inactivity_expires_at,
      operator.last_seen_at,
      operator.is_active,
      operator.deleted_at
    FROM public.conversation_handling_cycles cycle
    JOIN public.conversations conversation ON conversation.id = cycle.conversation_id
    JOIN public.operators operator ON operator.id = cycle.operator_id
    WHERE conversation.id = ANY (_candidate_conversation_ids)
      AND cycle.ended_at IS NULL
      AND conversation.status <> 'closed'::public.conversation_status
      AND (
        COALESCE(conversation.late_claim_expires_at, conversation.inactivity_expires_at) <= _scan_at
        OR (
          cycle.operator_id IS DISTINCT FROM _fresh_operator_id
          AND (
            operator.is_active IS NOT TRUE
            OR operator.deleted_at IS NOT NULL
            OR operator.last_seen_at IS NULL
            OR operator.last_seen_at < _scan_at - make_interval(mins => _heartbeat_stale_minutes)
          )
        )
      )
    ORDER BY conversation.id
  LOOP
    _result := private.finish_handling_cycle(
      _candidate.conversation_id,
      _candidate.operator_id,
      'timeout',
      clock_timestamp(),
      _candidate.cycle_id
    );

    IF COALESCE((_result->>'released')::boolean, false) THEN
      _released_count := _released_count + 1;
    END IF;

  END LOOP;

  RETURN _released_count;
END;
$$;

CREATE OR REPLACE FUNCTION private.allocate_new_conversations(
  _max_assignments integer DEFAULT 50,
  _fresh_operator_id uuid DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _heartbeat_stale_minutes integer := GREATEST(private.setting_int('operator_heartbeat_stale_minutes', 5), 1);
  _work_item public.conversation_work_items%ROWTYPE;
  _conversation public.conversations%ROWTYPE;
  _operator_id uuid;
  _cycle_id uuid;
  _allocated integer := 0;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();

  IF _max_assignments IS NULL OR _max_assignments < 1 OR _max_assignments > 500 THEN
    RAISE EXCEPTION 'invalid_allocation_limit';
  END IF;

  FOR _work_item IN
    SELECT work_item.*
    FROM public.conversation_work_items work_item
    JOIN public.conversations conversation ON conversation.id = work_item.conversation_id
    JOIN public.profiles profile ON profile.user_id = work_item.client_id
    JOIN public.characters character ON character.id = work_item.character_id
    WHERE work_item.status = 'new'
      AND conversation.status <> 'closed'::public.conversation_status
      AND conversation.assigned_operator_id IS NULL
      AND conversation.needs_handling IS TRUE
      AND conversation.pending_since IS NOT NULL
      AND conversation.inactivity_expires_at IS NOT NULL
      AND profile.status = 'active'
      AND profile.deleted_at IS NULL
      AND profile.pii_archived_at IS NULL
      AND character.is_active IS TRUE
      AND NOT EXISTS (
        SELECT 1 FROM public.conversation_handling_cycles cycle
        WHERE cycle.conversation_id = work_item.conversation_id AND cycle.ended_at IS NULL
      )
    ORDER BY conversation.pending_since ASC, work_item.id ASC
    FOR UPDATE OF conversation SKIP LOCKED
    LIMIT _max_assignments
  LOOP
    SELECT * INTO _conversation
    FROM public.conversations conversation
    WHERE conversation.id = _work_item.conversation_id
    FOR UPDATE;

    SELECT * INTO _work_item
    FROM public.conversation_work_items work_item
    WHERE work_item.id = _work_item.id
    FOR UPDATE;

    IF _work_item.status <> 'new'
       OR _conversation.needs_handling IS NOT TRUE
       OR _conversation.assigned_operator_id IS NOT NULL
       OR _conversation.status = 'closed'::public.conversation_status THEN
      CONTINUE;
    END IF;

    _operator_id := NULL;
    SELECT operator.id INTO _operator_id
    FROM public.operators operator
    JOIN public.character_operator_assignments assignment
      ON assignment.operator_id = operator.id
     AND assignment.character_id = _work_item.character_id
    WHERE operator.is_active IS TRUE
      AND operator.deleted_at IS NULL
      AND operator.availability_status = 'available'::public.availability_status
      AND (
        operator.id = _fresh_operator_id
        OR (
          operator.presence_status = 'online'
          AND operator.last_seen_at >= clock_timestamp() - make_interval(mins => _heartbeat_stale_minutes)
        )
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.operator_client_blocks block
        WHERE block.operator_id = operator.id AND block.client_id = _work_item.client_id
      )
      AND (
        SELECT count(*) FROM public.conversation_handling_cycles active_cycle
        WHERE active_cycle.operator_id = operator.id AND active_cycle.ended_at IS NULL
      ) < 5
    ORDER BY
      (
        SELECT count(*) FROM public.conversation_handling_cycles active_cycle
        WHERE active_cycle.operator_id = operator.id AND active_cycle.ended_at IS NULL
      ) ASC,
      (
        SELECT max(previous_cycle.started_at) FROM public.conversation_handling_cycles previous_cycle
        WHERE previous_cycle.operator_id = operator.id
      ) ASC NULLS FIRST,
      operator.id ASC
    FOR UPDATE OF operator SKIP LOCKED
    LIMIT 1;

    IF _operator_id IS NULL THEN
      CONTINUE;
    END IF;

    -- The ranking count can predate another allocator's commit. Count again
    -- in a new statement while holding the operator row lock.
    IF (
      SELECT count(*) FROM public.conversation_handling_cycles active_cycle
      WHERE active_cycle.operator_id = _operator_id AND active_cycle.ended_at IS NULL
    ) >= 5 THEN
      CONTINUE;
    END IF;

    UPDATE public.conversations
    SET assigned_operator_id = _operator_id,
        late_claim_expires_at = private.late_claim_deadline(
          inactivity_expires_at, late_claim_expires_at, clock_timestamp()
        ),
        updated_at = clock_timestamp()
    WHERE id = _work_item.conversation_id
      AND assigned_operator_id IS NULL;

    IF NOT FOUND THEN
      CONTINUE;
    END IF;

    UPDATE public.conversation_work_items
    SET status = 'assigned',
        responsible_operator_id = _operator_id,
        assigned_at = clock_timestamp(),
        updated_at = clock_timestamp()
    WHERE id = _work_item.id
      AND status = 'new';

    IF NOT FOUND THEN
      RAISE EXCEPTION 'conversation_claim_state_inconsistent';
    END IF;

    INSERT INTO public.conversation_handling_cycles (
      conversation_id, work_item_id, operator_id, started_at
    ) VALUES (
      _work_item.conversation_id, _work_item.id, _operator_id, clock_timestamp()
    ) RETURNING id INTO _cycle_id;

    INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (
      NULL,
      'conversation.auto_assigned',
      'conversation',
      _work_item.conversation_id::text,
      jsonb_build_object(
        'operator_id', _operator_id,
        'cycle_id', _cycle_id,
        'capacity_limit', 5,
        'pending_since', _conversation.pending_since
      )
    );

    _allocated := _allocated + 1;
  END LOOP;

  RETURN _allocated;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_new_conversation(_work_item_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _guard record;
  _conversation_id uuid;
  _work_item public.conversation_work_items%ROWTYPE;
  _conversation public.conversations%ROWTYPE;
  _cycle public.conversation_handling_cycles%ROWTYPE;
  _operator public.operators%ROWTYPE;
  _active_count integer;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();

  SELECT work_item.conversation_id INTO _conversation_id
  FROM public.conversation_work_items work_item
  WHERE work_item.id = _work_item_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'work_item_not_found'; END IF;

  SELECT * INTO _guard
  FROM private.assert_operator_can_claim_conversation(_conversation_id);

  SELECT * INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = _conversation_id
  FOR UPDATE;

  SELECT * INTO _work_item
  FROM public.conversation_work_items work_item
  WHERE work_item.id = _work_item_id
    AND work_item.conversation_id = _conversation.id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'work_item_not_found'; END IF;

  IF _work_item.status IN ('assigned', 'in_progress')
     AND _work_item.responsible_operator_id = _guard.operator_id
     AND _conversation.assigned_operator_id = _guard.operator_id THEN
    SELECT * INTO _cycle
    FROM public.conversation_handling_cycles cycle
    WHERE cycle.work_item_id = _work_item.id
      AND cycle.operator_id = _guard.operator_id
      AND cycle.ended_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'conversation_claim_state_inconsistent'; END IF;
    RETURN jsonb_build_object(
      'claimed', true,
      'already_claimed', true,
      'work_item_id', _work_item.id,
      'conversation_id', _work_item.conversation_id,
      'status', _work_item.status,
      'cycle_id', _cycle.id
    );
  END IF;

  IF _work_item.status <> 'new'
     OR _conversation.assigned_operator_id IS NOT NULL
     OR _conversation.needs_handling IS NOT TRUE
     OR _conversation.pending_since IS NULL THEN
    RAISE EXCEPTION 'conversation_already_claimed';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.operator_client_blocks block
    WHERE block.operator_id = _guard.operator_id AND block.client_id = _work_item.client_id
  ) THEN RAISE EXCEPTION 'client_blocked_by_operator'; END IF;

  SELECT * INTO _operator
  FROM public.operators operator
  WHERE operator.id = _guard.operator_id
  FOR UPDATE;

  IF _operator.presence_status <> 'online'
     OR _operator.availability_status <> 'available'::public.availability_status
     OR _operator.last_seen_at IS NULL
     OR _operator.last_seen_at < clock_timestamp() - make_interval(mins => GREATEST(private.setting_int('operator_heartbeat_stale_minutes', 5), 1)) THEN
    RAISE EXCEPTION 'operator_not_connected';
  END IF;

  SELECT count(*)::integer INTO _active_count
  FROM public.conversation_handling_cycles cycle
  WHERE cycle.operator_id = _guard.operator_id AND cycle.ended_at IS NULL;
  IF _active_count >= 5 THEN RAISE EXCEPTION 'operator_capacity_reached'; END IF;

  IF _conversation.inactivity_expires_at IS NULL THEN
    RAISE EXCEPTION 'conversation_claim_state_expired';
  END IF;

  UPDATE public.conversations
  SET assigned_operator_id = _guard.operator_id,
      late_claim_expires_at = private.late_claim_deadline(
        inactivity_expires_at, late_claim_expires_at, clock_timestamp()
      ),
      updated_at = clock_timestamp()
  WHERE id = _conversation.id AND assigned_operator_id IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_already_claimed'; END IF;

  UPDATE public.conversation_work_items
  SET status = 'assigned', responsible_operator_id = _guard.operator_id,
      assigned_at = clock_timestamp(), updated_at = clock_timestamp()
  WHERE id = _work_item.id AND status = 'new'
  RETURNING * INTO _work_item;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_already_claimed'; END IF;

  INSERT INTO public.conversation_handling_cycles (conversation_id, work_item_id, operator_id)
  VALUES (_work_item.conversation_id, _work_item.id, _guard.operator_id)
  RETURNING * INTO _cycle;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    _guard.user_id,
    'conversation.claimed',
    'conversation',
    _work_item.conversation_id::text,
    jsonb_build_object('operator_id', _guard.operator_id, 'cycle_id', _cycle.id)
  );

  RETURN jsonb_build_object(
    'claimed', true,
    'already_claimed', false,
    'work_item_id', _work_item.id,
    'conversation_id', _work_item.conversation_id,
    'status', _work_item.status,
    'cycle_id', _cycle.id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_reassign_conversation(
  _conversation_id uuid,
  _operator_id uuid,
  _reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _admin_id uuid := auth.uid();
  _reason_clean text := NULLIF(btrim(_reason), '');
  _conversation public.conversations%ROWTYPE;
  _previous_cycle public.conversation_handling_cycles%ROWTYPE;
  _work_item public.conversation_work_items%ROWTYPE;
  _new_cycle public.conversation_handling_cycles%ROWTYPE;
  _active_count integer;
  _previous_cycle_found boolean;
  _work_item_found boolean;
  _target_is_admin boolean;
  _was_waiting boolean;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _admin_id IS NULL OR public.is_admin() IS NOT TRUE THEN RAISE EXCEPTION 'admin_required'; END IF;
  IF _reason_clean IS NULL OR char_length(_reason_clean) < 3 OR char_length(_reason_clean) > 500 THEN
    RAISE EXCEPTION 'admin_transfer_reason_required';
  END IF;

  SELECT * INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = _conversation_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_found'; END IF;
  IF _conversation.status = 'closed'::public.conversation_status THEN RAISE EXCEPTION 'conversation_closed'; END IF;

  SELECT * INTO _previous_cycle
  FROM public.conversation_handling_cycles cycle
  WHERE cycle.conversation_id = _conversation_id AND cycle.ended_at IS NULL
  FOR UPDATE;
  _previous_cycle_found := FOUND;

  IF _previous_cycle_found THEN
    SELECT * INTO _work_item
    FROM public.conversation_work_items work_item
    WHERE work_item.id = _previous_cycle.work_item_id
    FOR UPDATE;
  ELSE
    SELECT * INTO _work_item
    FROM public.conversation_work_items work_item
    WHERE work_item.conversation_id = _conversation_id
      AND work_item.status IN ('new', 'assigned', 'in_progress')
    FOR UPDATE;
  END IF;
  _work_item_found := FOUND;
  _was_waiting := _work_item_found AND _work_item.status = 'new';

  -- An expired, still-owned cycle must be released before it can be taken again.
  IF _conversation.inactivity_expires_at IS NULL OR (
    COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) <= clock_timestamp()
    AND (_previous_cycle_found OR _conversation.assigned_operator_id IS NOT NULL
      OR _conversation.needs_handling IS NOT TRUE OR _conversation.pending_since IS NULL
      OR NOT _work_item_found OR _work_item.status <> 'new')
  ) THEN RAISE EXCEPTION 'handling_cycle_expired'; END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.user_roles role WHERE role.user_id = operator.user_id AND role.role = 'admin'
  ) INTO _target_is_admin
  FROM public.operators operator
  WHERE operator.id = _operator_id
    AND operator.is_active IS TRUE
    AND operator.deleted_at IS NULL
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'operator_not_active'; END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.character_operator_assignments assignment
    WHERE assignment.operator_id = _operator_id
      AND assignment.character_id = _conversation.character_id
  ) THEN RAISE EXCEPTION 'operator_not_assigned_to_character'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.operator_client_blocks block
    WHERE block.operator_id = _operator_id AND block.client_id = _conversation.client_id
  ) THEN RAISE EXCEPTION 'client_blocked_by_operator'; END IF;

  SELECT count(*)::integer INTO _active_count
  FROM public.conversation_handling_cycles cycle
  WHERE cycle.operator_id = _operator_id
    AND cycle.ended_at IS NULL
    AND cycle.conversation_id <> _conversation_id;
  IF _active_count >= 5 THEN RAISE EXCEPTION 'operator_capacity_reached'; END IF;

  IF _previous_cycle_found AND _previous_cycle.operator_id = _operator_id
    AND (NOT _target_is_admin OR private.has_documented_handling_transfer(
      _conversation_id, _operator_id, _previous_cycle.id
    )) THEN
    RETURN jsonb_build_object(
      'conversation_id', _conversation_id,
      'operator_id', _operator_id,
      'cycle_id', _previous_cycle.id,
      'already_assigned', true
    );
  END IF;

  IF _previous_cycle_found THEN
    UPDATE public.conversation_handling_cycles
    SET ended_at = clock_timestamp(), end_reason = 'reassigned'
    WHERE id = _previous_cycle.id;

    UPDATE public.conversation_locks
    SET released_at = clock_timestamp(),
        released_by_user_id = _admin_id,
        release_reason = 'reassigned'
    WHERE conversation_id = _conversation_id AND released_at IS NULL;
  END IF;

  IF NOT _work_item_found THEN
    INSERT INTO public.conversation_work_items (
      conversation_id, client_id, character_id, status,
      responsible_operator_id, assigned_at, last_activity_at
    ) VALUES (
      _conversation_id, _conversation.client_id, _conversation.character_id,
      'assigned', _operator_id, clock_timestamp(),
      COALESCE(_conversation.last_business_message_at, clock_timestamp())
    ) RETURNING * INTO _work_item;
  ELSE
    UPDATE public.conversation_work_items
    SET status = 'assigned', responsible_operator_id = _operator_id,
        assigned_at = clock_timestamp(), updated_at = clock_timestamp()
    WHERE id = _work_item.id
    RETURNING * INTO _work_item;
  END IF;

  UPDATE public.conversations
  SET assigned_operator_id = _operator_id,
      late_claim_expires_at = CASE
        WHEN NOT _previous_cycle_found AND _conversation.assigned_operator_id IS NULL
          AND _conversation.needs_handling IS TRUE AND _conversation.pending_since IS NOT NULL
          AND _was_waiting THEN private.late_claim_deadline(
            inactivity_expires_at, late_claim_expires_at, clock_timestamp()
          )
        ELSE late_claim_expires_at END,
      status = 'open'::public.conversation_status,
      updated_at = clock_timestamp()
  WHERE id = _conversation_id;

  INSERT INTO public.conversation_handling_cycles (conversation_id, work_item_id, operator_id)
  VALUES (_conversation_id, _work_item.id, _operator_id)
  RETURNING * INTO _new_cycle;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    _admin_id,
    'conversation.reassigned',
    'conversation',
    _conversation_id::text,
    jsonb_build_object(
      'previous_operator_id', _conversation.assigned_operator_id,
      'operator_id', _operator_id,
      'previous_cycle_id', _previous_cycle.id,
      'cycle_id', _new_cycle.id,
      'reason', _reason_clean
    )
  );

  RETURN jsonb_build_object(
    'conversation_id', _conversation_id,
    'operator_id', _operator_id,
    'cycle_id', _new_cycle.id,
    'already_assigned', false
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.assert_operator_can_send_base(
  _conversation_id UUID
)
RETURNS TABLE (
  operator_id UUID,
  user_id UUID,
  concurrency_mode TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _user_id UUID := auth.uid();
  _operator_id UUID;
  _conversation public.conversations%ROWTYPE;
  _concurrency_mode TEXT;
  _is_admin boolean := public.is_admin();
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _user_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;

  SELECT * INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = _conversation_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_found'; END IF;

  _concurrency_mode := COALESCE(private.setting_text('concurrency_mode', 'open'), 'open');
  SELECT operator.id INTO _operator_id
  FROM public.operators operator
  WHERE operator.user_id = _user_id
    AND operator.is_active = true
    AND operator.deleted_at IS NULL
    AND (_is_admin OR EXISTS (
      SELECT 1 FROM public.user_roles ur
      WHERE ur.user_id = _user_id AND ur.role = 'operator'
    ))
  ORDER BY operator.id
  LIMIT 1;
  IF _operator_id IS NULL THEN RAISE EXCEPTION 'operator_record_required'; END IF;
  IF _conversation.status = 'closed'::public.conversation_status THEN
    RAISE EXCEPTION 'conversation_closed';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.character_operator_assignments assignment
    WHERE assignment.character_id = _conversation.character_id
      AND assignment.operator_id = _operator_id
  ) THEN
    RAISE EXCEPTION 'operator_not_assigned_to_character';
  END IF;

  IF _is_admin AND NOT EXISTS (
    SELECT 1 FROM public.conversation_handling_cycles AS cycle
    WHERE cycle.conversation_id = _conversation_id AND cycle.operator_id = _operator_id
      AND cycle.ended_at IS NULL AND _conversation.assigned_operator_id = _operator_id
      AND private.has_documented_handling_transfer(_conversation_id, _operator_id, cycle.id)
  ) THEN RAISE EXCEPTION 'admin_takeover_required'; END IF;

  RETURN QUERY SELECT _operator_id, _user_id, _concurrency_mode;
END;
$$;

CREATE OR REPLACE FUNCTION private.acquire_operator_send_authority(
  _conversation_id uuid,
  _expected_cycle_id uuid
)
RETURNS TABLE(
  operator_id uuid,
  user_id uuid,
  handling_cycle_id uuid,
  work_item_id uuid,
  authority_source text,
  claimed_now boolean,
  concurrency_mode text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _guard record;
  _conversation public.conversations%ROWTYPE;
  _cycle public.conversation_handling_cycles%ROWTYPE;
  _work_item public.conversation_work_items%ROWTYPE;
  _operator public.operators%ROWTYPE;
  _active_cycle_count integer;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF public.is_admin() IS TRUE AND _expected_cycle_id IS NULL THEN
    RAISE EXCEPTION 'admin_takeover_required';
  END IF;

  SELECT * INTO _guard
  FROM private.assert_operator_can_send_base(_conversation_id);

  SELECT * INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = _conversation_id
  FOR UPDATE;

  IF EXISTS (
    SELECT 1 FROM public.operator_client_blocks block
    WHERE block.operator_id = _guard.operator_id AND block.client_id = _conversation.client_id
  ) THEN RAISE EXCEPTION 'client_blocked_by_operator'; END IF;

  SELECT * INTO _cycle
  FROM public.conversation_handling_cycles cycle
  WHERE cycle.conversation_id = _conversation_id AND cycle.ended_at IS NULL
  FOR UPDATE;

  IF FOUND THEN
    IF _expected_cycle_id IS NULL OR _expected_cycle_id IS DISTINCT FROM _cycle.id THEN
      RAISE EXCEPTION 'handling_cycle_token_invalid';
    END IF;
    IF _cycle.operator_id IS DISTINCT FROM _guard.operator_id THEN
      RAISE EXCEPTION 'conversation_not_responsible_operator';
    END IF;
    IF _conversation.inactivity_expires_at IS NULL
       OR COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) <= clock_timestamp() THEN
      RAISE EXCEPTION 'handling_cycle_expired';
    END IF;

    SELECT * INTO _work_item FROM public.conversation_work_items work_item
    WHERE work_item.id = _cycle.work_item_id FOR UPDATE;
    IF NOT FOUND
      OR _work_item.conversation_id IS DISTINCT FROM _conversation_id
      OR _work_item.responsible_operator_id IS DISTINCT FROM _guard.operator_id
      OR _work_item.status NOT IN ('assigned', 'in_progress')
      OR _conversation.assigned_operator_id IS DISTINCT FROM _guard.operator_id
    THEN RAISE EXCEPTION 'conversation_claim_state_inconsistent'; END IF;

    SELECT * INTO _operator
    FROM public.operators operator
    WHERE operator.id = _guard.operator_id
    FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'operator_record_required'; END IF;

    RETURN QUERY SELECT _guard.operator_id, _guard.user_id, _cycle.id, _work_item.id,
      'cycle_token'::text, false, _guard.concurrency_mode;
    RETURN;
  END IF;

  IF _expected_cycle_id IS NOT NULL THEN RAISE EXCEPTION 'handling_cycle_token_invalid'; END IF;
  IF _conversation.needs_handling IS NOT TRUE OR _conversation.pending_since IS NULL THEN
    RAISE EXCEPTION 'conversation_not_available_for_claim';
  END IF;
  IF _conversation.inactivity_expires_at IS NULL THEN
    RAISE EXCEPTION 'conversation_claim_state_expired';
  END IF;

  SELECT * INTO _work_item FROM public.conversation_work_items work_item
  WHERE work_item.conversation_id = _conversation_id
    AND work_item.status = 'new'
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_available_for_claim'; END IF;

  SELECT * INTO _operator
  FROM public.operators operator
  WHERE operator.id = _guard.operator_id
  FOR UPDATE;

  IF _operator.presence_status <> 'online'
     OR _operator.availability_status <> 'available'::public.availability_status
     OR _operator.last_seen_at IS NULL
     OR _operator.last_seen_at < clock_timestamp() - make_interval(mins => GREATEST(private.setting_int('operator_heartbeat_stale_minutes', 5), 1)) THEN
    RAISE EXCEPTION 'operator_not_connected';
  END IF;

  SELECT count(*)::integer INTO _active_cycle_count
  FROM public.conversation_handling_cycles cycle
  WHERE cycle.operator_id = _guard.operator_id AND cycle.ended_at IS NULL;
  IF _active_cycle_count >= 5 THEN RAISE EXCEPTION 'operator_capacity_reached'; END IF;

  UPDATE public.conversation_work_items
  SET status = 'assigned', responsible_operator_id = _guard.operator_id,
      assigned_at = clock_timestamp(), updated_at = clock_timestamp()
  WHERE id = _work_item.id
  RETURNING * INTO _work_item;

  UPDATE public.conversations
  SET assigned_operator_id = _guard.operator_id,
      late_claim_expires_at = private.late_claim_deadline(
        inactivity_expires_at, late_claim_expires_at, clock_timestamp()
      ),
      updated_at = clock_timestamp()
  WHERE id = _conversation_id AND assigned_operator_id IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_already_claimed'; END IF;

  INSERT INTO public.conversation_handling_cycles (conversation_id, work_item_id, operator_id)
  VALUES (_conversation_id, _work_item.id, _guard.operator_id)
  RETURNING * INTO _cycle;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    _guard.user_id,
    'conversation.claimed_on_send',
    'conversation',
    _conversation_id::text,
    jsonb_build_object('operator_id', _guard.operator_id, 'cycle_id', _cycle.id)
  );

  RETURN QUERY SELECT _guard.operator_id, _guard.user_id, _cycle.id, _work_item.id,
    'atomic_claim_and_send'::text, true, _guard.concurrency_mode;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_operator_conversation_responsibility(_conversation_id uuid)
RETURNS TABLE(state text, cycle_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _operator_id uuid;
  _conversation public.conversations%ROWTYPE;
  _cycle public.conversation_handling_cycles%ROWTYPE;
BEGIN
  IF _user_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT operator.id INTO _operator_id
  FROM public.operators operator
  WHERE operator.user_id = _user_id AND operator.is_active = true
  LIMIT 1;
  IF _operator_id IS NULL THEN RAISE EXCEPTION 'operator_record_required'; END IF;

  SELECT * INTO _conversation FROM public.conversations conversation WHERE conversation.id = _conversation_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_found'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.character_operator_assignments assignment
    WHERE assignment.character_id = _conversation.character_id AND assignment.operator_id = _operator_id
  ) THEN RAISE EXCEPTION 'operator_not_assigned_to_character'; END IF;
  IF _conversation.status = 'closed'::public.conversation_status THEN
    RETURN QUERY SELECT 'closed'::text, NULL::uuid;
    RETURN;
  END IF;

  SELECT * INTO _cycle FROM public.conversation_handling_cycles cycle
  WHERE cycle.conversation_id = _conversation_id AND cycle.ended_at IS NULL
  ORDER BY cycle.started_at DESC LIMIT 1;
  IF _cycle.id IS NULL THEN
    RETURN QUERY SELECT 'available'::text, NULL::uuid;
  ELSIF _cycle.operator_id = _operator_id AND (public.is_admin() IS NOT TRUE OR (
    _conversation.assigned_operator_id = _operator_id
    AND COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) > clock_timestamp()
    AND private.has_documented_handling_transfer(_conversation_id, _operator_id, _cycle.id)
    AND NOT EXISTS (
      SELECT 1 FROM public.operator_client_blocks block
      WHERE block.operator_id = _operator_id AND block.client_id = _conversation.client_id
    )
  )) THEN
    RETURN QUERY SELECT 'mine'::text, _cycle.id;
  ELSE
    RETURN QUERY SELECT 'other'::text, NULL::uuid;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION private.create_operator_message_with_scoring(_conversation_id uuid, _operator_id uuid, _user_id uuid, _content text, _score_metadata jsonb)
 RETURNS TABLE(message_id uuid, message jsonb, score_awarded integer, streak_position integer, consecutive_message_limit integer, monthly_points integer, scoring_enabled boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  _content_clean TEXT := btrim(COALESCE(_content, ''));
  _scoring_enabled BOOLEAN;
  _limit INTEGER;
  _period_month DATE := date_trunc('month', clock_timestamp())::DATE;
  _streak_position INTEGER := 0;
  _score_awarded INTEGER := 0;
  _monthly_points INTEGER := 0;
  _message public.messages%ROWTYPE;
  _cycle_started_at TIMESTAMPTZ;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF char_length(_content_clean) = 0 OR char_length(_content_clean) > 2000 THEN
    RAISE EXCEPTION 'invalid_message_content';
  END IF;

  -- The send route already holds the conversation lock and validates the cycle.
  -- A wall-clock step backwards must not predate that established authority.
  SELECT cycle.started_at INTO _cycle_started_at
  FROM public.conversation_handling_cycles AS cycle
  WHERE cycle.conversation_id = _conversation_id
    AND cycle.operator_id = _operator_id
    AND cycle.ended_at IS NULL;

  INSERT INTO public.messages (conversation_id, sender_type, sender_id, operator_id, content, created_at)
  VALUES (
    _conversation_id,
    'operator'::public.sender_type,
    _user_id,
    _operator_id,
    _content_clean,
    GREATEST(clock_timestamp(), _cycle_started_at)
  )
  RETURNING * INTO _message;

  _scoring_enabled := private.setting_bool('scoring_enabled', true) AND NOT EXISTS (
    SELECT 1 FROM public.user_roles role WHERE role.user_id = _user_id AND role.role = 'admin'
  );
  _limit := GREATEST(private.setting_int('consecutive_message_limit', 3), 0);

  IF _scoring_enabled AND _limit > 0 THEN
    _streak_position := private.operator_reply_streak_position(_message.conversation_id, _message.handling_sequence);

    IF _streak_position BETWEEN 1 AND _limit THEN
      _score_awarded := 1;

      INSERT INTO public.operator_score_events (
        operator_id,
        user_id,
        conversation_id,
        message_id,
        points,
        period_month,
        streak_position,
        limit_applied,
        reason,
        metadata
      )
      VALUES (
        _operator_id,
        _user_id,
        _conversation_id,
        _message.id,
        _score_awarded,
        _period_month,
        _streak_position,
        _limit,
        'operator_message',
        COALESCE(_score_metadata, '{}'::JSONB)
      );
    END IF;

    INSERT INTO public.operator_monthly_scores (operator_id, period_month, points, message_count)
    VALUES (_operator_id, _period_month, _score_awarded, 1)
    ON CONFLICT (operator_id, period_month)
    DO UPDATE SET
      points = public.operator_monthly_scores.points + EXCLUDED.points,
      message_count = public.operator_monthly_scores.message_count + EXCLUDED.message_count,
      updated_at = clock_timestamp()
    RETURNING points INTO _monthly_points;
  END IF;

  RETURN QUERY
  SELECT
    _message.id,
    to_jsonb(_message),
    _score_awarded,
    _streak_position,
    _limit,
    _monthly_points,
    _scoring_enabled;
END;
$function$;

CREATE OR REPLACE FUNCTION private.assert_operator_can_manage_conversation_media(
  _conversation_id UUID,
  _manage_conversation_lock BOOLEAN
)
RETURNS TABLE (
  operator_id UUID,
  user_id UUID,
  character_id UUID
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _user_id UUID := auth.uid();
  _operator_id UUID;
  _conversation public.conversations%ROWTYPE;
  _active_lock public.conversation_locks%ROWTYPE;
  _concurrency_mode TEXT := COALESCE(private.setting_text('concurrency_mode', 'open'), 'open');
  _timeout_minutes INTEGER := GREATEST(private.setting_int('lock_timeout_minutes', 10), 1);
  _acquire_result JSONB;
BEGIN
  IF _user_id IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  IF _manage_conversation_lock THEN
    PERFORM public.cleanup_expired_conversation_locks();
  END IF;

  SELECT o.id
  INTO _operator_id
  FROM public.operators o
  WHERE o.user_id = _user_id
    AND o.is_active = true
  LIMIT 1;

  IF _operator_id IS NULL THEN
    RAISE EXCEPTION 'operator_record_required';
  END IF;

  SELECT *
  INTO _conversation
  FROM public.conversations c
  WHERE c.id = _conversation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation_not_found';
  END IF;

  -- A Client request or staff reply changes display status without ending the cycle.
  IF _conversation.status <> 'open'::public.conversation_status AND (
    _conversation.status NOT IN ('waiting', 'answered')
    OR _conversation.assigned_operator_id IS DISTINCT FROM _operator_id
    OR _conversation.inactivity_expires_at IS NULL
    OR COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) <= clock_timestamp()
    OR NOT EXISTS (
      SELECT 1
      FROM public.conversation_handling_cycles cycle
      JOIN public.conversation_work_items work ON work.id = cycle.work_item_id
      JOIN public.operators owner ON owner.id = cycle.operator_id
      WHERE cycle.conversation_id = _conversation.id
        AND cycle.operator_id = _operator_id AND cycle.ended_at IS NULL
        AND work.conversation_id = _conversation.id
        AND work.responsible_operator_id = _operator_id AND work.status IN ('assigned', 'in_progress')
        AND owner.user_id = _user_id AND owner.is_active IS TRUE AND owner.deleted_at IS NULL
    )
  ) THEN
    RAISE EXCEPTION 'conversation_closed';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.character_operator_assignments coa
    WHERE coa.character_id = _conversation.character_id
      AND coa.operator_id = _operator_id
  ) THEN
    RAISE EXCEPTION 'operator_not_assigned_to_character';
  END IF;

  IF _concurrency_mode = 'lock' THEN
    SELECT *
    INTO _active_lock
    FROM public.conversation_locks l
    WHERE l.conversation_id = _conversation_id
      AND l.released_at IS NULL
      AND l.expires_at > clock_timestamp()
    FOR UPDATE;

    IF FOUND AND _active_lock.locked_by_operator_id <> _operator_id THEN
      RAISE EXCEPTION 'conversation_locked_by_other_operator';
    END IF;

    IF _manage_conversation_lock THEN
      IF NOT FOUND THEN
        _acquire_result := public.acquire_conversation_lock(_conversation_id);
        IF COALESCE((_acquire_result->>'acquired')::BOOLEAN, false) IS NOT TRUE THEN
          RAISE EXCEPTION 'conversation_locked_by_other_operator';
        END IF;
      ELSE
        UPDATE public.conversation_locks
        SET
          last_activity_at = clock_timestamp(),
          expires_at = clock_timestamp() + make_interval(mins => _timeout_minutes)
        WHERE conversation_id = _conversation_id;
      END IF;
    END IF;
  ELSIF _concurrency_mode = 'warning' AND _manage_conversation_lock THEN
    _acquire_result := public.acquire_conversation_lock(_conversation_id);
  END IF;

  RETURN QUERY SELECT _operator_id, _user_id, _conversation.character_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.resolve_character_media_preview_path_for_server(
  _actor_user_id UUID, _target_kind TEXT, _target_id UUID
)
RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private, pg_temp
AS $$
DECLARE
  _conversation_id UUID;
  _path TEXT;
BEGIN
  IF _target_kind = 'reserved_preview' THEN
    SELECT CASE reservation.intended_access_mode
      WHEN 'standard' THEN asset.preview_path
      WHEN 'locked' THEN asset.locked_teaser_path
    END INTO _path
    FROM public.character_media_reservations reservation
    JOIN public.character_media_assets asset ON asset.id = reservation.media_asset_id
    JOIN public.conversations conversation ON conversation.id = reservation.conversation_id
    JOIN public.conversation_handling_cycles cycle
      ON cycle.id = reservation.handling_cycle_id
      AND cycle.conversation_id = reservation.conversation_id
      AND cycle.operator_id = reservation.operator_id
    JOIN public.conversation_work_items work_item
      ON work_item.id = cycle.work_item_id
      AND work_item.conversation_id = reservation.conversation_id
      AND work_item.responsible_operator_id = reservation.operator_id
      AND work_item.status IN ('assigned', 'in_progress')
    JOIN public.operators operator ON operator.id = reservation.operator_id
    WHERE reservation.id = _target_id
      AND reservation.reserved_by_user_id = _actor_user_id
      AND operator.user_id = _actor_user_id
      AND operator.is_active AND operator.deleted_at IS NULL
      AND reservation.state = 'active' AND reservation.expires_at > clock_timestamp()
      AND cycle.ended_at IS NULL
      AND conversation.status <> 'closed' AND reservation.client_id = conversation.client_id
      AND conversation.assigned_operator_id = reservation.operator_id
      AND COALESCE(conversation.late_claim_expires_at, conversation.inactivity_expires_at) > clock_timestamp()
      AND private.can_user_read_conversation(conversation.id, _actor_user_id)
      AND NOT private.conversation_deletion_blocks_access(conversation.id)
      AND asset.bucket_id = 'character-media' AND asset.ingest_status = 'ready'
      AND asset.status IN ('available', 'restored', 'reserved')
      AND (asset.is_global OR EXISTS (
        SELECT 1 FROM public.character_media_asset_characters assignment
        WHERE assignment.media_asset_id = asset.id AND assignment.character_id = conversation.character_id
      ))
      AND ((reservation.intended_access_mode = 'standard' AND asset.preview_generated_at IS NOT NULL)
        OR (reservation.intended_access_mode = 'locked'
          AND private.setting_bool('locked_images_enabled', false)
          AND asset.locked_derivative_status = 'ready'));
    RETURN _path;
  END IF;

  IF _target_kind = 'message_attachment' THEN
    SELECT m.conversation_id INTO _conversation_id
    FROM public.message_attachments a JOIN public.messages m ON m.id = a.message_id
    WHERE a.id = _target_id;
  END IF;
  IF _conversation_id IS NOT NULL
     AND private.can_user_read_conversation(_conversation_id, _actor_user_id) IS NOT TRUE THEN
    RETURN NULL;
  END IF;
  RETURN public.resolve_character_media_preview_path_before_wp01_5(
    _actor_user_id, _target_kind, _target_id
  );
END;
$$;
