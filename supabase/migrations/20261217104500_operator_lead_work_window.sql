-- WP04's writer also changes audit metadata when the status itself is unchanged.
-- Require the active worker window for every write, preserving the admin path.
CREATE OR REPLACE FUNCTION public.update_character_lead_status(
  _lead_id UUID,
  _status TEXT
)
RETURNS TABLE (
  id UUID,
  status TEXT,
  interest_active BOOLEAN,
  updated_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _actor UUID := auth.uid();
  _lead public.client_character_leads%ROWTYPE;
  _operator_id UUID;
BEGIN
  IF _actor IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  IF _status NOT IN ('new', 'in_progress', 'closed') THEN
    RAISE EXCEPTION 'invalid_lead_status';
  END IF;

  SELECT * INTO _lead
  FROM public.client_character_leads lead
  WHERE lead.id = _lead_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'lead_not_found';
  END IF;

  IF public.is_admin() IS NOT TRUE THEN
    SELECT operator.id INTO _operator_id
    FROM public.operators operator
    WHERE operator.user_id = _actor
      AND operator.is_active = TRUE;

    IF public.is_operator() IS NOT TRUE OR _operator_id IS NULL OR NOT EXISTS (
      SELECT 1
      FROM public.character_operator_assignments assignment
      WHERE assignment.operator_id = _operator_id
        AND assignment.character_id = _lead.character_id
    ) THEN
      RAISE EXCEPTION 'lead_update_denied' USING ERRCODE = '42501';
    END IF;
    PERFORM private.assert_operator_work_window();
  END IF;

  IF _status <> 'closed' AND _lead.interest_active IS FALSE THEN
    RAISE EXCEPTION 'lead_interest_inactive';
  END IF;

  UPDATE public.client_character_leads lead
  SET status = _status,
      closed_at = CASE WHEN _status = 'closed' THEN clock_timestamp() ELSE NULL END,
      updated_at = clock_timestamp(),
      updated_by = _actor
  WHERE lead.id = _lead_id
  RETURNING lead.id, lead.status, lead.interest_active, lead.updated_at
  INTO id, status, interest_active, updated_at;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (
    _actor,
    'character_lead.status_changed',
    'client_character_lead',
    _lead_id::TEXT,
    jsonb_build_object('from', _lead.status, 'to', _status)
  );

  RETURN NEXT;
END;
$$;
