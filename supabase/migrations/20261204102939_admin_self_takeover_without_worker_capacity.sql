-- The worker queue capacity applies to assignments, not an Admin taking responsibility explicitly.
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
  _self_takeover boolean := _operator_id IS NULL;
  _takeover_deadline timestamptz;
  _operator_name text;
  _previous_operator_id uuid;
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
  IF _self_takeover THEN
    _reason_clean := 'Admin self-takeover';
  ELSIF _reason_clean IS NULL OR char_length(_reason_clean) < 3 OR char_length(_reason_clean) > 500 THEN
    RAISE EXCEPTION 'admin_transfer_reason_required';
  END IF;

  SELECT * INTO _conversation
  FROM public.conversations conversation
  WHERE conversation.id = _conversation_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_found'; END IF;
  _previous_operator_id := _conversation.assigned_operator_id;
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

  IF _self_takeover THEN
    PERFORM private.ensure_recovery_business_open();
    IF private.conversation_deletion_blocks_access(_conversation_id) THEN
      RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
    END IF;
    IF COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) IS NULL
      OR COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) <= clock_timestamp()
    THEN
      _takeover_deadline := clock_timestamp() + interval '180 seconds';
    END IF;

    -- Cycles need an actor FK. No Operator role or character assignment is added.
    INSERT INTO public.operators (user_id, full_name, is_active, presence_status)
    SELECT _admin_id, COALESCE(NULLIF(btrim(profile.display_name), ''), 'Admin'), false, 'offline'
    FROM public.profiles profile
    WHERE profile.user_id = _admin_id AND profile.status = 'active'
      AND profile.deleted_at IS NULL AND profile.pii_archived_at IS NULL
    ON CONFLICT (user_id) DO NOTHING;
    SELECT operator.id INTO _operator_id
    FROM public.operators operator
    JOIN public.profiles profile ON profile.user_id = operator.user_id
    WHERE operator.user_id = _admin_id AND profile.status = 'active'
      AND profile.deleted_at IS NULL AND profile.pii_archived_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'admin_required'; END IF;
  ELSIF _conversation.inactivity_expires_at IS NULL OR (
    COALESCE(_conversation.late_claim_expires_at, _conversation.inactivity_expires_at) <= clock_timestamp()
    AND (_previous_cycle_found OR _conversation.assigned_operator_id IS NOT NULL
      OR _conversation.needs_handling IS NOT TRUE OR _conversation.pending_since IS NULL
      OR NOT _work_item_found OR _work_item.status <> 'new')
  ) THEN RAISE EXCEPTION 'handling_cycle_expired'; END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.user_roles role WHERE role.user_id = operator.user_id AND role.role = 'admin'
  ), COALESCE(NULLIF(btrim(operator.full_name), ''), 'Admin') INTO _target_is_admin, _operator_name
  FROM public.operators operator
  WHERE operator.id = _operator_id
    AND (_self_takeover OR (operator.is_active IS TRUE AND operator.deleted_at IS NULL))
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'operator_not_active'; END IF;

  IF NOT _self_takeover AND NOT EXISTS (
    SELECT 1 FROM public.character_operator_assignments assignment
    WHERE assignment.operator_id = _operator_id
      AND assignment.character_id = _conversation.character_id
  ) THEN RAISE EXCEPTION 'operator_not_assigned_to_character'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.operator_client_blocks block
    WHERE block.operator_id = _operator_id AND block.client_id = _conversation.client_id
  ) THEN RAISE EXCEPTION 'client_blocked_by_operator'; END IF;

  IF NOT _self_takeover THEN
    SELECT count(*)::integer INTO _active_count
    FROM public.conversation_handling_cycles cycle
    WHERE cycle.operator_id = _operator_id
      AND cycle.ended_at IS NULL
      AND cycle.conversation_id <> _conversation_id;
    IF _active_count >= 5 THEN RAISE EXCEPTION 'operator_capacity_reached'; END IF;
  END IF;

  IF _previous_cycle_found AND _previous_cycle.operator_id = _operator_id
    AND _takeover_deadline IS NULL
    AND (NOT _target_is_admin OR private.has_documented_handling_transfer(
      _conversation_id, _operator_id, _previous_cycle.id
    )) THEN
    RETURN jsonb_build_object(
      'conversation_id', _conversation_id,
      'operator_id', _operator_id,
      'cycle_id', _previous_cycle.id,
      'already_assigned', true
    ) || CASE WHEN _self_takeover THEN jsonb_build_object(
      'operator_name', _operator_name,
      'inactivity_expires_at', _conversation.inactivity_expires_at,
      'late_claim_expires_at', _conversation.late_claim_expires_at
    ) ELSE '{}'::jsonb END;
  END IF;

  IF _previous_cycle_found THEN
    UPDATE public.conversation_handling_cycles
    SET ended_at = clock_timestamp(), end_reason = 'reassigned'
    WHERE id = _previous_cycle.id;
  END IF;

  IF _previous_cycle_found OR _self_takeover THEN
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
        WHEN _takeover_deadline IS NOT NULL THEN _takeover_deadline
        WHEN NOT _previous_cycle_found AND _conversation.assigned_operator_id IS NULL
          AND _conversation.needs_handling IS TRUE AND _conversation.pending_since IS NOT NULL
          AND _was_waiting THEN private.late_claim_deadline(
            inactivity_expires_at, late_claim_expires_at, clock_timestamp()
          )
        ELSE late_claim_expires_at END,
      status = 'open'::public.conversation_status,
      updated_at = clock_timestamp()
  WHERE id = _conversation_id
  RETURNING * INTO _conversation;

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
      'previous_operator_id', _previous_operator_id,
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
  ) || CASE WHEN _self_takeover THEN jsonb_build_object(
    'operator_name', _operator_name,
    'inactivity_expires_at', _conversation.inactivity_expires_at,
    'late_claim_expires_at', _conversation.late_claim_expires_at
  ) ELSE '{}'::jsonb END;
END;
$$;
