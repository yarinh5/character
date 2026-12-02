CREATE FUNCTION public.admin_save_operator_configuration(
  _user_id uuid,
  _operation text,
  _full_name text,
  _is_active boolean,
  _availability_status public.availability_status,
  _character_ids uuid[] DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  _actor uuid := auth.uid();
  _operator public.operators%ROWTYPE;
  _roles public.app_role[];
  _action text;
BEGIN
  IF _actor IS NULL OR public.is_admin() IS NOT TRUE THEN RAISE EXCEPTION 'admin_required'; END IF;
  PERFORM private.ensure_recovery_business_open();
  PERFORM private.acquire_handling_writer_barrier();
  IF _operation IS NULL OR _operation NOT IN ('create', 'promote', 'update')
    OR _full_name IS NULL OR char_length(btrim(_full_name)) NOT BETWEEN 1 AND 120
    OR _is_active IS NULL OR _availability_status IS NULL THEN
    RAISE EXCEPTION 'invalid_operator_configuration';
  END IF;
  IF cardinality(_character_ids) > 50 OR array_position(_character_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_operator_assignments';
  END IF;
  PERFORM 1 FROM public.profiles
  WHERE user_id = _user_id AND deleted_at IS NULL AND pii_archived_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'active_target_profile_required'; END IF;
  -- Assignment/role revocation triggers lock the affected chats. Acquire those
  -- rows before the operator row, matching the claim and transfer lock order.
  PERFORM 1 FROM public.conversations c
  JOIN public.character_operator_assignments a ON a.character_id = c.character_id
  JOIN public.operators op ON op.id = a.operator_id
  WHERE op.user_id = _user_id AND (
    _operation <> 'update' OR op.is_active IS DISTINCT FROM _is_active
    OR (_character_ids IS NOT NULL AND NOT (a.character_id = ANY(_character_ids))))
  ORDER BY c.id FOR UPDATE OF c;
  SELECT array_agg(role) INTO _roles FROM public.user_roles WHERE user_id = _user_id;
  IF _operation IN ('create', 'promote') THEN
    IF _roles IS DISTINCT FROM ARRAY['client'::public.app_role] THEN
      RAISE EXCEPTION 'client_role_required';
    END IF;
    PERFORM public.admin_set_user_role(_user_id, 'operator');
    UPDATE public.profiles SET display_name = btrim(_full_name) WHERE user_id = _user_id;
  END IF;

  SELECT * INTO STRICT _operator FROM public.operators WHERE user_id = _user_id FOR UPDATE;
  IF _operator.deleted_at IS NOT NULL THEN RAISE EXCEPTION 'archived_operator_update_forbidden'; END IF;
  IF _operation = 'update' AND NOT COALESCE(_roles && ARRAY['operator','admin']::public.app_role[], false) THEN
    RAISE EXCEPTION 'operator_role_required';
  END IF;
  IF NOT _is_active AND (_actor = _user_id OR 'admin'::public.app_role = ANY(_roles)) THEN
    RAISE EXCEPTION 'cannot_disable_admin_operator';
  END IF;
  UPDATE public.operators
  SET full_name = btrim(_full_name), is_active = _is_active,
      availability_status = CASE WHEN _is_active THEN _availability_status ELSE 'offline' END
  WHERE id = _operator.id;
  IF _character_ids IS NOT NULL THEN
    DELETE FROM public.character_operator_assignments
    WHERE operator_id = _operator.id AND NOT (character_id = ANY(_character_ids));
    INSERT INTO public.character_operator_assignments (operator_id, character_id)
    SELECT _operator.id, wanted.id FROM (SELECT DISTINCT unnest(_character_ids) AS id) AS wanted
    ON CONFLICT (character_id, operator_id) DO NOTHING;
  END IF;
  _action := CASE _operation WHEN 'create' THEN 'operator.created'
    WHEN 'promote' THEN 'user.promoted_to_operator' ELSE 'operator.updated' END;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, _action, CASE WHEN _operation = 'promote' THEN 'user' ELSE 'operator' END,
    CASE WHEN _operation = 'promote' THEN _user_id::text ELSE _operator.id::text END,
    jsonb_build_object('user_id', _user_id, 'operator_id', _operator.id,
      'is_active', _is_active, 'availability_status', CASE WHEN _is_active THEN _availability_status ELSE 'offline' END,
      'assignments_replaced', _character_ids IS NOT NULL,
      'character_count', (SELECT count(*) FROM public.character_operator_assignments WHERE operator_id = _operator.id)));
  RETURN _operator.id;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_save_operator_configuration(uuid,text,text,boolean,public.availability_status,uuid[])
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_save_operator_configuration(uuid,text,text,boolean,public.availability_status,uuid[])
  TO authenticated;

-- Existing integrations still receive the previous behavior and retain their original grants.
COMMENT ON FUNCTION public.adjust_operator_credits(uuid,integer,text) IS
  'Deprecated legacy Client Credit wallet adjustment for an operator. New callers must use the keyed admin_adjust_operator_points RPC for Operator Points. Before revoking execution, inventory and migrate external callers and reconcile the operator_credits.adjusted audit history; the two ledgers have different units.';

NOTIFY pgrst, 'reload schema';
