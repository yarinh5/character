-- Ordinary assignments remain the only grants. A missing pair by itself is
-- ambiguous on upgrade: preserve evidence of earlier choices before filling gaps.
CREATE TABLE private.character_assignment_exclusions (
  operator_id uuid NOT NULL REFERENCES public.operators(id) ON DELETE CASCADE,
  character_id uuid NOT NULL REFERENCES public.characters(id) ON DELETE CASCADE,
  PRIMARY KEY (operator_id, character_id)
);
REVOKE ALL ON private.character_assignment_exclusions FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.remember_character_assignment_choice()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- Parent cascades must not recreate a reference to the disappearing row.
    INSERT INTO private.character_assignment_exclusions (operator_id, character_id)
    SELECT OLD.operator_id, OLD.character_id
    WHERE EXISTS (SELECT FROM public.operators WHERE id = OLD.operator_id)
      AND EXISTS (SELECT FROM public.characters WHERE id = OLD.character_id)
    ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM private.character_assignment_exclusions
    WHERE operator_id = NEW.operator_id AND character_id = NEW.character_id;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION private.remember_character_assignment_choice() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER remember_character_assignment_choice
AFTER INSERT OR DELETE ON public.character_operator_assignments
FOR EACH ROW EXECUTE FUNCTION private.remember_character_assignment_choice();

CREATE FUNCTION private.active_character_workers(_operator_id uuid)
RETURNS SETOF uuid LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  SELECT op.id
  FROM public.operators op
  JOIN public.profiles p ON p.user_id = op.user_id
  JOIN public.user_roles r ON r.user_id = op.user_id AND r.role = 'operator'
  JOIN auth.users u ON u.id = op.user_id
  WHERE (_operator_id IS NULL OR op.id = _operator_id)
    AND op.is_active AND op.deleted_at IS NULL
    AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
    AND u.deleted_at IS NULL AND (u.banned_until IS NULL OR u.banned_until <= now())
    AND NOT private.account_deletion_blocks_business_activity(op.user_id)
  ORDER BY op.id FOR SHARE OF p, op, r;
$$;
REVOKE ALL ON FUNCTION private.active_character_workers(uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.apply_character_assignment_defaults(_operator_id uuid, _character_id uuid)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE _assigned integer;
BEGIN
  -- Order concurrent worker and character creations so the later scan sees both.
  PERFORM pg_advisory_xact_lock(hashtextextended('character-assignment-defaults', 0));
  IF _operator_id IS NULL AND _character_id IS NULL THEN
    -- The old replacement audit recorded a count, not the removed ids. Only infer
    -- omissions for characters that already existed at the time of that decision.
    LOCK TABLE public.character_operator_assignments IN SHARE ROW EXCLUSIVE MODE;
    WITH prior_choices AS (
      SELECT op.id AS operator_id, c.id AS character_id
      FROM public.audit_logs l
      JOIN public.operators op ON op.id::text = l.entity_id
      JOIN public.characters c ON c.created_at <= l.created_at
      WHERE l.action = 'operator.updated' AND l.metadata->>'assignments_replaced' = 'true'
      UNION ALL
      SELECT op.id, c.id
      FROM public.audit_logs l
      JOIN public.characters c ON c.id::text = l.entity_id
      JOIN public.operators op ON op.created_at <= l.created_at
      WHERE l.action = 'character.created' AND l.metadata->>'assign_active_operators' = 'false'
      UNION ALL
      SELECT op.id, c.id
      FROM public.notifications n
      JOIN public.operators op ON op.id::text = n.metadata->>'operator_id' AND op.user_id = n.user_id
      JOIN public.characters c ON c.id::text = n.metadata->>'character_id'
      WHERE n.type = 'character_assignment'
      UNION ALL
      SELECT h.operator_id, c.character_id
      FROM public.conversation_handling_cycles h JOIN public.conversations c ON c.id = h.conversation_id
      JOIN public.operators op ON op.id = h.operator_id
      JOIN public.characters ch ON ch.id = c.character_id
      UNION ALL
      SELECT op.id, c.id FROM public.invites i
      JOIN public.operators op ON op.user_id = i.accepted_by
      JOIN public.characters c ON c.id = ANY(i.character_ids)
      WHERE i.status = 'accepted'
      UNION ALL
      SELECT op.id, c.id FROM private.admin_operator_provisioning_operations provision
      JOIN public.audit_logs l ON l.action = 'operator.auth_provisioned'
        AND l.metadata->>'operation_id' = provision.id::text
      JOIN public.operators op ON op.id::text = l.metadata->>'operator_id'
      JOIN public.characters c ON c.id = ANY(provision.character_ids)
      WHERE provision.status = 'completed'
    )
    INSERT INTO private.character_assignment_exclusions (operator_id, character_id)
    SELECT p.operator_id, p.character_id FROM prior_choices p
    WHERE NOT EXISTS (SELECT FROM public.character_operator_assignments a
      WHERE a.operator_id = p.operator_id AND a.character_id = p.character_id)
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
REVOKE ALL ON FUNCTION private.apply_character_assignment_defaults(uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- One upgrade pass, not an INSERT trigger on raw operator, role or character rows.
SELECT private.apply_character_assignment_defaults(NULL, NULL);

CREATE FUNCTION private.activate_character_assignments()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM private.ensure_recovery_business_open();
  PERFORM private.acquire_handling_writer_barrier();
  PERFORM private.apply_character_assignment_defaults(NULL, NEW.id);
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION private.activate_character_assignments() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER activate_character_assignments AFTER UPDATE OF is_active ON public.characters
FOR EACH ROW WHEN (NEW.is_active AND NOT OLD.is_active)
EXECUTE FUNCTION private.activate_character_assignments();

-- A replacement can exclude a pair even when the worker was inactive and
-- there was no grant to delete. An invite must not shadow an existing grant.
CREATE FUNCTION private.remember_worker_selection(_operator_id uuid, _selected uuid[])
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF EXISTS (SELECT FROM unnest(_selected) AS s(id)
    WHERE NOT EXISTS (SELECT FROM public.characters c WHERE c.id = s.id)) THEN
    RAISE foreign_key_violation USING MESSAGE = 'Invalid character assignment: foreign key constraint';
  END IF;
  INSERT INTO private.character_assignment_exclusions (operator_id, character_id)
  SELECT _operator_id, c.id FROM public.characters c
  WHERE c.is_active AND NOT (c.id = ANY(_selected))
    AND NOT EXISTS (SELECT FROM public.character_operator_assignments a
      WHERE a.operator_id = _operator_id AND a.character_id = c.id)
  ON CONFLICT DO NOTHING;
END;
$$;
REVOKE ALL ON FUNCTION private.remember_worker_selection(uuid, uuid[])
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.admin_create_character(
  _character jsonb,
  _assign_active_operators boolean
)
RETURNS TABLE (id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  _actor uuid := auth.uid();
  _draft public.characters%ROWTYPE;
  _character_id uuid;
  _assigned_count integer := 0;
BEGIN
  IF _actor IS NULL OR public.is_admin() IS NOT TRUE THEN
    RAISE EXCEPTION 'admin_required' USING ERRCODE = '42501';
  END IF;
  PERFORM private.ensure_recovery_business_open();
  PERFORM private.acquire_handling_writer_barrier();
  IF private.account_deletion_blocks_business_activity(_actor) OR NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.user_id = _actor AND p.status = 'active'
      AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
  ) THEN
    RAISE EXCEPTION 'admin_required' USING ERRCODE = '42501';
  END IF;

  IF _assign_active_operators IS NULL OR jsonb_typeof(_character) IS DISTINCT FROM 'object'
    OR _character ? 'id' OR jsonb_typeof(_character->'name') IS DISTINCT FROM 'string'
    OR btrim(_character->>'name') = '' THEN
    RAISE EXCEPTION 'invalid_character_creation';
  END IF;
  SELECT * INTO _draft FROM jsonb_populate_record(NULL::public.characters, _character);
  IF _draft.fictional_age < 0 THEN RAISE EXCEPTION 'invalid_character_creation'; END IF;

  -- Only creation form fields can be written. The database always chooses the new id.
  INSERT INTO public.characters AS created (
    name, fictional_age, category, short_description, full_description, interests,
    discovery_city_id, avatar_url, availability_status, is_active, is_visible
  ) VALUES (
    btrim(_draft.name), _draft.fictional_age, _draft.category, _draft.short_description,
    _draft.full_description, coalesce(_draft.interests, ARRAY[]::text[]),
    _draft.discovery_city_id, _draft.avatar_url, coalesce(_draft.availability_status, 'available'),
    coalesce(_draft.is_active, true), coalesce(_draft.is_visible, true)
  ) RETURNING created.id INTO _character_id;

  IF _assign_active_operators THEN
    _assigned_count := private.apply_character_assignment_defaults(NULL, _character_id);
  ELSE
    PERFORM pg_advisory_xact_lock(hashtextextended('character-assignment-defaults', 0));
    INSERT INTO private.character_assignment_exclusions (operator_id, character_id)
    SELECT w.id, _character_id FROM private.active_character_workers(NULL) AS w(id);
  END IF;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, 'character.created', 'character', _character_id::text,
    jsonb_build_object('assign_active_operators', _assign_active_operators,
                       'assigned_count', _assigned_count));
  RETURN QUERY SELECT _character_id;
END;
$$;

-- Configuration must set the final active flag before any default grant.
-- Reuse the guarded transition internally without running the standalone
-- role-change default in the middle of that transaction.
ALTER FUNCTION public.admin_set_user_role(uuid, public.app_role) SET SCHEMA private;
REVOKE ALL ON FUNCTION private.admin_set_user_role(uuid, public.app_role)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.admin_set_user_role(_user_id uuid, _new_role public.app_role)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE _operator_id uuid;
BEGIN
  IF _new_role = 'operator' AND public.is_admin() THEN
    PERFORM private.ensure_recovery_business_open();
    PERFORM private.acquire_handling_writer_barrier();
    PERFORM pg_advisory_xact_lock(hashtextextended('character-assignment-defaults', 0));
  END IF;
  PERFORM private.admin_set_user_role(_user_id, _new_role);
  IF _new_role = 'operator' THEN
    SELECT id INTO STRICT _operator_id FROM public.operators WHERE user_id = _user_id;
    PERFORM private.apply_character_assignment_defaults(_operator_id, NULL);
  END IF;
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.admin_set_user_role(uuid, public.app_role)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_set_user_role(uuid, public.app_role) TO authenticated;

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
  IF cardinality(_character_ids) > 50 OR array_position(_character_ids, NULL::uuid) IS NOT NULL THEN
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
      'character_count', (SELECT count(*) FROM public.character_operator_assignments WHERE operator_id = _operator.id)));
  RETURN _operator.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.accept_operator_invite(_token_hash text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
  _actor uuid := auth.uid();
  _invite public.invites%ROWTYPE;
  _operator uuid;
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
  DELETE FROM public.user_roles WHERE user_id = _actor AND role = 'client';
  INSERT INTO public.user_roles(user_id, role) VALUES (_actor, 'operator') ON CONFLICT DO NOTHING;
  INSERT INTO public.operators(user_id,full_name) VALUES (_actor, _invite.full_name)
    ON CONFLICT (user_id) DO NOTHING;
  SELECT id INTO STRICT _operator FROM public.operators
    WHERE user_id = _actor AND is_active AND deleted_at IS NULL FOR UPDATE;
  IF cardinality(_invite.character_ids) > 0 THEN
    PERFORM private.remember_worker_selection(_operator, _invite.character_ids);
  END IF;
  PERFORM private.apply_character_assignment_defaults(_operator, NULL);
  UPDATE public.invites SET status = 'accepted', accepted_at = clock_timestamp(), accepted_by = _actor
    WHERE id = _invite.id;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id)
    VALUES (_actor, 'invite.accepted', 'invite', _invite.id);
END;
$$;

-- A roster may exceed the configuration RPC's 50-id limit. Edit only the
-- pairs the admin touched, without replaying stale status, name or other grants.
CREATE FUNCTION public.admin_change_operator_character_assignments(
  _operator_id uuid, _add uuid[], _remove uuid[]
)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  _actor uuid := auth.uid();
  _user_id uuid;
  _added integer;
  _removed integer;
BEGIN
  IF _actor IS NULL OR public.is_admin() IS NOT TRUE
    OR private.account_deletion_blocks_business_activity(_actor)
    OR NOT EXISTS (SELECT FROM public.profiles p WHERE p.user_id = _actor
      AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL) THEN
    RAISE EXCEPTION 'admin_required' USING ERRCODE = '42501';
  END IF;
  PERFORM private.ensure_recovery_business_open();
  PERFORM private.acquire_handling_writer_barrier();
  IF _add IS NULL OR _remove IS NULL OR cardinality(_add) + cardinality(_remove) NOT BETWEEN 1 AND 50
    OR array_position(_add, NULL::uuid) IS NOT NULL OR array_position(_remove, NULL::uuid) IS NOT NULL
    OR _add && _remove THEN
    RAISE EXCEPTION 'invalid_operator_assignments';
  END IF;
  SELECT p.user_id INTO _user_id FROM public.profiles p
  JOIN public.operators op ON op.user_id = p.user_id
  WHERE op.id = _operator_id AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
  FOR UPDATE OF p;
  IF NOT FOUND THEN RAISE EXCEPTION 'active_target_profile_required'; END IF;
  PERFORM 1 FROM public.conversations c
  WHERE c.character_id = ANY(_remove)
    AND EXISTS (SELECT FROM public.character_operator_assignments a
      WHERE a.character_id = c.character_id AND a.operator_id = _operator_id)
  ORDER BY c.id FOR UPDATE;
  PERFORM 1 FROM public.operators op
  JOIN public.user_roles r ON r.user_id = op.user_id AND r.role = 'operator'
  WHERE op.id = _operator_id AND op.user_id = _user_id AND op.deleted_at IS NULL FOR UPDATE OF op;
  IF NOT FOUND THEN RAISE EXCEPTION 'operator_role_required'; END IF;
  IF cardinality(_add) > 0 THEN
    IF NOT EXISTS (SELECT FROM private.active_character_workers(_operator_id)) THEN
      RAISE EXCEPTION 'active_operator_required';
    END IF;
    PERFORM 1 FROM public.characters c WHERE c.id = ANY(_add) AND c.is_active
      ORDER BY c.id FOR SHARE;
    IF EXISTS (SELECT FROM unnest(_add) AS s(id)
      WHERE NOT EXISTS (SELECT FROM public.characters c WHERE c.id = s.id AND c.is_active)) THEN
      RAISE EXCEPTION 'active_character_required';
    END IF;
  END IF;
  DELETE FROM public.character_operator_assignments a
    WHERE a.operator_id = _operator_id AND a.character_id = ANY(_remove);
  GET DIAGNOSTICS _removed = ROW_COUNT;
  INSERT INTO private.character_assignment_exclusions (operator_id, character_id)
    SELECT _operator_id, id FROM unnest(_remove) AS s(id) ON CONFLICT DO NOTHING;
  INSERT INTO public.character_operator_assignments (operator_id, character_id)
    SELECT _operator_id, id FROM unnest(_add) AS s(id) ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS _added = ROW_COUNT;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, 'operator.updated', 'operator', _operator_id::text,
    jsonb_build_object('operator_id', _operator_id, 'user_id', _user_id,
      'assignments_replaced', false, 'added', _add, 'removed', _remove));
  RETURN _added + _removed;
END;
$$;
REVOKE ALL ON FUNCTION public.admin_change_operator_character_assignments(uuid, uuid[], uuid[])
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_change_operator_character_assignments(uuid, uuid[], uuid[])
  TO authenticated;
