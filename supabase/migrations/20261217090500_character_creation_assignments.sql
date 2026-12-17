-- The admin form supplies a one-time decision. No trigger or ongoing entitlement.
CREATE FUNCTION public.admin_create_character(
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
    -- Takeover-only Admin actors have an operator row but no operator role.
    -- Assignment is independent of online presence, availability and current chat load.
    INSERT INTO public.character_operator_assignments (character_id, operator_id)
    SELECT _character_id, op.id
    FROM public.operators op
    JOIN public.profiles p ON p.user_id = op.user_id
    JOIN public.user_roles r ON r.user_id = op.user_id AND r.role = 'operator'
    JOIN auth.users u ON u.id = op.user_id
    WHERE op.is_active AND op.deleted_at IS NULL
      AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
      AND u.deleted_at IS NULL AND (u.banned_until IS NULL OR u.banned_until <= now())
      AND NOT private.account_deletion_blocks_business_activity(op.user_id)
    ORDER BY op.id
    FOR SHARE OF p, op, r;
    GET DIAGNOSTICS _assigned_count = ROW_COUNT;
  END IF;

  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, 'character.created', 'character', _character_id::text,
    jsonb_build_object('assign_active_operators', _assign_active_operators,
                       'assigned_count', _assigned_count));
  RETURN QUERY SELECT _character_id;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_create_character(jsonb, boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_create_character(jsonb, boolean) TO authenticated;
