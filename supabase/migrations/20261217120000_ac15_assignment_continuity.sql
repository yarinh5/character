-- Forward correction for the 15-answer acceptance review.

-- 113000 ran the one-time evidence import. Its exclusions are durable. In
-- particular, creation opt-outs were scoped to the workers eligible THEN.
-- Replaying the audit count against today's roster invents new exclusions.
CREATE OR REPLACE FUNCTION private.apply_character_assignment_defaults(_operator_id uuid, _character_id uuid)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE _assigned integer;
BEGIN
  -- Order concurrent worker and character creations so the later scan sees both.
  PERFORM pg_advisory_xact_lock(hashtextextended('character-assignment-defaults', 0));
  IF _operator_id IS NULL AND _character_id IS NULL THEN
    -- Preserve legacy whole-roster replacements. New writes persist their
    -- exact omissions transactionally and require no inference on reruns.
    LOCK TABLE public.character_operator_assignments IN SHARE ROW EXCLUSIVE MODE;
    INSERT INTO private.character_assignment_exclusions (operator_id, character_id)
    SELECT op.id, c.id
    FROM public.audit_logs l
    JOIN public.operators op ON op.id::text = l.entity_id
    JOIN public.characters c ON c.created_at <= l.created_at
    WHERE l.action = 'operator.updated'
      AND l.metadata->>'assignments_replaced' = 'true'
      AND l.metadata->>'exclusions_recorded' IS DISTINCT FROM 'true'
      AND NOT EXISTS (SELECT FROM public.character_operator_assignments a
        WHERE a.operator_id = op.id AND a.character_id = c.id)
    ON CONFLICT DO NOTHING;
  END IF;
  INSERT INTO public.character_operator_assignments (operator_id, character_id)
  SELECT w.id, c.id FROM private.active_character_workers(_operator_id) AS w(id)
  CROSS JOIN public.characters c
  WHERE c.is_active AND (_character_id IS NULL OR c.id = _character_id)
    AND NOT EXISTS (SELECT FROM private.character_assignment_exclusions e
      WHERE e.operator_id = w.id AND e.character_id = c.id)
    AND NOT EXISTS (SELECT FROM public.character_operator_assignments a
      WHERE a.operator_id = w.id AND a.character_id = c.id)
  ORDER BY w.id, c.id
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS _assigned = ROW_COUNT;
  RETURN _assigned;
END;
$$;

-- The status + role transaction deliberately precedes Auth unban. Recheck
-- eligibility *after* that write, without replaying a role or a status change.
CREATE FUNCTION public.admin_complete_operator_activation(_user_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  _actor uuid := auth.uid();
  _operator_id uuid;
BEGIN
  IF _actor IS NULL OR public.is_admin() IS NOT TRUE
    OR private.account_deletion_blocks_business_activity(_actor)
    OR NOT EXISTS (SELECT FROM public.profiles p WHERE p.user_id = _actor
      AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL) THEN
    RAISE EXCEPTION 'admin_required' USING ERRCODE = '42501';
  END IF;
  PERFORM private.ensure_recovery_business_open();
  PERFORM private.acquire_handling_writer_barrier();
  PERFORM pg_advisory_xact_lock(hashtextextended('character-assignment-defaults', 0));
  SELECT op.id INTO _operator_id FROM public.operators op WHERE op.user_id = _user_id;
  IF _operator_id IS NULL OR _user_id = _actor
    OR NOT EXISTS (SELECT FROM private.active_character_workers(_operator_id)) THEN
    RAISE EXCEPTION 'active_operator_required';
  END IF;
  PERFORM private.apply_character_assignment_defaults(_operator_id, NULL);
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.admin_complete_operator_activation(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_complete_operator_activation(uuid) TO authenticated;

-- Snapshot explicit opt-outs on the invitation itself. For older callers that
-- submit only a nonempty inclusion list, freeze the active set at issue time.
ALTER TABLE public.invites ADD COLUMN excluded_character_ids uuid[];
CREATE FUNCTION private.capture_invite_exclusions()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.excluded_character_ids IS NULL THEN
    NEW.excluded_character_ids := ARRAY(
      SELECT c.id FROM public.characters c
      WHERE cardinality(NEW.character_ids) > 0 AND c.is_active
        AND NOT (c.id = ANY(NEW.character_ids)) ORDER BY c.id);
  END IF;
  IF NEW.excluded_character_ids && NEW.character_ids
    OR array_position(NEW.excluded_character_ids, NULL::uuid) IS NOT NULL
    OR array_position(NEW.character_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_operator_assignments';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.capture_invite_exclusions()
  FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER capture_invite_exclusions BEFORE INSERT ON public.invites
FOR EACH ROW EXECUTE FUNCTION private.capture_invite_exclusions();

CREATE OR REPLACE FUNCTION public.accept_operator_invite(_token_hash text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
  _actor uuid := auth.uid();
  _invite public.invites%ROWTYPE;
  _operator uuid;
  _excluded uuid[];
BEGIN
  SELECT * INTO _invite FROM public.invites WHERE token_hash = _token_hash FOR UPDATE;
  IF NOT FOUND OR _actor IS NULL OR NOT EXISTS (
    SELECT FROM auth.users u JOIN public.profiles p ON p.user_id = u.id
    WHERE u.id = _actor AND lower(u.email) = lower(_invite.email)
      AND u.email_confirmed_at IS NOT NULL AND u.deleted_at IS NULL
      AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
  ) OR EXISTS (SELECT FROM public.user_roles r WHERE r.user_id = _actor AND r.role = 'admin') THEN
    RAISE EXCEPTION 'invite_account_ineligible';
  END IF;
  IF _invite.status = 'accepted' AND _invite.accepted_by = _actor THEN RETURN; END IF;
  IF _invite.status <> 'pending' OR _invite.expires_at <= clock_timestamp() THEN
    RAISE EXCEPTION 'invite_not_pending';
  END IF;
  PERFORM private.ensure_recovery_business_open();
  PERFORM private.acquire_handling_writer_barrier();
  PERFORM pg_advisory_xact_lock(hashtextextended('character-assignment-defaults', 0));
  -- Already-issued invitations lack a snapshot. A positive list cannot
  -- exclude characters that did not yet exist. Never infer an exclusion
  -- from an empty default invitation.
  _excluded := coalesce(_invite.excluded_character_ids, ARRAY(
    SELECT c.id FROM public.characters c WHERE c.created_at <= _invite.created_at
      AND cardinality(_invite.character_ids) > 0 AND NOT (c.id = ANY(_invite.character_ids))));
  IF _excluded && _invite.character_ids OR array_position(_excluded, NULL::uuid) IS NOT NULL
    OR array_position(_invite.character_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_operator_assignments';
  END IF;
  IF EXISTS (SELECT FROM unnest(_invite.character_ids) s(id)
    WHERE NOT EXISTS (SELECT FROM public.characters c WHERE c.id = s.id)) THEN
    RAISE foreign_key_violation USING MESSAGE = 'Invalid character assignment: foreign key constraint';
  END IF;
  DELETE FROM public.user_roles WHERE user_id = _actor AND role = 'client';
  INSERT INTO public.user_roles(user_id, role) VALUES (_actor, 'operator') ON CONFLICT DO NOTHING;
  INSERT INTO public.operators(user_id,full_name) VALUES (_actor, _invite.full_name)
    ON CONFLICT (user_id) DO NOTHING;
  PERFORM 1 FROM public.conversations c
  JOIN public.character_operator_assignments a ON a.character_id = c.character_id
  JOIN public.operators op ON op.id = a.operator_id
  WHERE op.user_id = _actor AND c.character_id = ANY(_excluded)
  ORDER BY c.id FOR UPDATE OF c;
  SELECT id INTO STRICT _operator FROM public.operators
    WHERE user_id = _actor AND is_active AND deleted_at IS NULL FOR UPDATE;
  -- An explicit opt-out must not be shadowed by an existing assignment.
  -- A legacy inferred omission is not authority to revoke an existing grant.
  IF _invite.excluded_character_ids IS NOT NULL THEN
    DELETE FROM public.character_operator_assignments a
    WHERE a.operator_id = _operator AND a.character_id = ANY(_excluded);
  END IF;
  INSERT INTO private.character_assignment_exclusions (operator_id, character_id)
  SELECT _operator, c.id FROM public.characters c
  WHERE c.id = ANY(_excluded)
    AND NOT EXISTS (SELECT FROM public.character_operator_assignments a
      WHERE a.operator_id = _operator AND a.character_id = c.id)
  ON CONFLICT DO NOTHING;
  PERFORM private.apply_character_assignment_defaults(_operator, NULL);
  UPDATE public.invites SET status = 'accepted', accepted_at = clock_timestamp(), accepted_by = _actor
    WHERE id = _invite.id;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id)
    VALUES (_actor, 'invite.accepted', 'invite', _invite.id);
END;
$$;

-- A complete onboarding roster can exceed the 50-change edit limit. Bound
-- larger submissions by real distinct characters instead, before provisioning.
CREATE FUNCTION private.valid_large_character_roster(_ids uuid[])
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT cardinality(_ids) = (SELECT count(*) FROM public.characters c WHERE c.id = ANY(_ids));
$$;
REVOKE ALL ON FUNCTION private.valid_large_character_roster(uuid[])
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.begin_operator_provisioning_for_server(
  _operation_id uuid,_actor uuid,_email text,_full_name text,_is_active boolean,_character_ids uuid[]
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,private AS $$
DECLARE _existing private.admin_operator_provisioning_operations%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id=_actor AND role='admin') THEN
    RAISE EXCEPTION 'admin_required'; END IF;
  IF _operation_id IS NULL OR _email IS NULL OR _full_name IS NULL OR _is_active IS NULL
    OR _character_ids IS NULL OR array_position(_character_ids, NULL::uuid) IS NOT NULL
    OR (cardinality(_character_ids)>50 AND NOT private.valid_large_character_roster(_character_ids)) THEN
    RAISE EXCEPTION 'invalid_provisioning_request'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('operator-provision:'||lower(_email),0));
  SELECT * INTO _existing FROM private.admin_operator_provisioning_operations
    WHERE id=_operation_id FOR UPDATE;
  IF FOUND THEN
    IF _existing.actor_user_id IS DISTINCT FROM _actor OR _existing.email IS DISTINCT FROM lower(_email)
      OR _existing.full_name IS DISTINCT FROM _full_name OR _existing.is_active IS DISTINCT FROM _is_active
      OR _existing.character_ids IS DISTINCT FROM _character_ids THEN
      RAISE EXCEPTION 'operator_provisioning_payload_conflict'; END IF;
    RETURN true;
  END IF;
  IF EXISTS (SELECT 1 FROM private.admin_operator_provisioning_operations
    WHERE email=lower(_email) AND status='pending') THEN
    RAISE EXCEPTION 'operator_provisioning_reconciliation_required'; END IF;
  INSERT INTO private.admin_operator_provisioning_operations
    (id,actor_user_id,email,full_name,is_active,character_ids)
    VALUES (_operation_id,_actor,lower(_email),_full_name,_is_active,_character_ids);
  INSERT INTO public.audit_logs(actor_user_id,action,entity_type,entity_id,metadata)
    VALUES (_actor,'operator.auth_provisioned.requested','user',NULL,
      jsonb_build_object('operation_id',_operation_id,'email',lower(_email)));
  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_save_operator_configuration(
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
  IF array_position(_character_ids, NULL::uuid) IS NOT NULL OR
    (cardinality(_character_ids) > 50 AND
      (_operation = 'update' OR NOT private.valid_large_character_roster(_character_ids))) THEN
    RAISE EXCEPTION 'invalid_operator_assignments';
  END IF;
  IF _is_active OR _operation <> 'update' THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('character-assignment-defaults', 0));
  END IF;
  PERFORM 1 FROM public.profiles
  WHERE user_id = _user_id AND deleted_at IS NULL AND pii_archived_at IS NULL
    AND (_operation = 'update' OR status = 'active') FOR UPDATE;
  IF _operation IN ('create', 'promote') AND EXISTS (
    SELECT 1 FROM public.account_deletion_requests request
    WHERE request.user_id = _user_id AND request.confirmed_at IS NOT NULL
      AND request.cancelled_at IS NULL
  ) THEN RAISE EXCEPTION 'confirmed_deletion_cannot_be_promoted'; END IF;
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
    PERFORM private.admin_set_user_role(_user_id, 'operator');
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
  IF _operation IN ('create', 'promote') THEN
    -- Only onboarding supplies [] as the default; update [] means clear.
    IF cardinality(_character_ids) > 0 THEN
      DELETE FROM public.character_operator_assignments
      WHERE operator_id = _operator.id AND NOT (character_id = ANY(_character_ids));
      PERFORM private.remember_worker_selection(_operator.id, _character_ids);
    END IF;
    PERFORM private.apply_character_assignment_defaults(_operator.id, NULL);
  ELSIF _character_ids IS NOT NULL THEN
    DELETE FROM public.character_operator_assignments
    WHERE operator_id = _operator.id AND NOT (character_id = ANY(_character_ids));
    IF EXISTS (SELECT FROM public.characters c WHERE c.id = ANY(_character_ids) AND NOT c.is_active
      AND NOT EXISTS (SELECT FROM public.character_operator_assignments a
        WHERE a.operator_id = _operator.id AND a.character_id = c.id)) THEN
      RAISE EXCEPTION 'active_character_required';
    END IF;
    INSERT INTO public.character_operator_assignments (operator_id, character_id)
    SELECT _operator.id, wanted.id FROM (SELECT DISTINCT unnest(_character_ids) AS id) AS wanted
    ON CONFLICT (character_id, operator_id) DO NOTHING;
    IF FOUND AND NOT EXISTS (SELECT FROM private.active_character_workers(_operator.id)) THEN
      RAISE EXCEPTION 'active_operator_required';
    END IF;
    PERFORM private.remember_worker_selection(_operator.id, _character_ids);
  ELSIF _is_active AND NOT _operator.is_active THEN
    PERFORM private.apply_character_assignment_defaults(_operator.id, NULL);
  END IF;
  _action := CASE _operation WHEN 'create' THEN 'operator.created'
    WHEN 'promote' THEN 'user.promoted_to_operator' ELSE 'operator.updated' END;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, _action, CASE WHEN _operation = 'promote' THEN 'user' ELSE 'operator' END,
    CASE WHEN _operation = 'promote' THEN _user_id::text ELSE _operator.id::text END,
    jsonb_build_object('user_id', _user_id, 'operator_id', _operator.id,
      'is_active', _is_active, 'availability_status', CASE WHEN _is_active THEN _availability_status ELSE 'offline' END,
      'assignments_replaced', _character_ids IS NOT NULL,
      'exclusions_recorded', true,
      'character_count', (SELECT count(*) FROM public.character_operator_assignments WHERE operator_id = _operator.id)));
  RETURN _operator.id;
END;
$$;

NOTIFY pgrst, 'reload schema';
