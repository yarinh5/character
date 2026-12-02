CREATE OR REPLACE FUNCTION public.complete_restore_recovery_release_for_server(
  _event_id UUID, _event_version INTEGER, _external_lock_id TEXT, _release_evidence_hash TEXT
)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _event private.restore_recovery_events%ROWTYPE;
  _manifest private.restore_recovery_authority_manifests%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO STRICT _event FROM private.restore_recovery_events WHERE id = _event_id FOR UPDATE;
  IF _event.version IS DISTINCT FROM _event_version
    OR _event.status IS DISTINCT FROM 'approved_pending_external_release'
    OR _event.external_lock_id IS DISTINCT FROM _external_lock_id
    OR _event.approval_event_id IS DISTINCT FROM _event.id
    OR _event.approval_version IS DISTINCT FROM _event.version
    OR _release_evidence_hash IS NULL OR _release_evidence_hash !~ '^[0-9a-f]{64}$'
  THEN RAISE EXCEPTION 'restore_recovery_release_not_authorized'; END IF;
  _manifest := private.require_complete_restore_replay_manifest(_event_id);
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_requirements requirement
    WHERE requirement.event_id = _event_id AND requirement.requirement_name = 'deletion_replay'
      AND requirement.status = 'verified' AND requirement.event_version = _event_version
      AND requirement.evidence_source = _manifest.manifest_id
      AND requirement.evidence_hash = _manifest.manifest_hash
  ) OR EXISTS (
    SELECT 1 FROM private.restore_recovery_requirements requirement
    WHERE requirement.event_id = _event_id AND requirement.status <> 'verified'
  ) THEN RAISE EXCEPTION 'restore_recovery_requirements_incomplete'; END IF;
  UPDATE private.restore_recovery_events SET status = 'reopened',
    external_release_evidence_hash = _release_evidence_hash,
    reopened_at = clock_timestamp(), updated_at = clock_timestamp()
  WHERE id = _event_id;
  UPDATE private.restore_recovery_control SET access_state = 'open', current_event_id = NULL,
    recovery_deletion_replay_enabled = FALSE, updated_at = clock_timestamp()
  WHERE singleton AND current_event_id = _event_id AND access_state = 'blocked';
  IF NOT FOUND THEN RAISE EXCEPTION 'restore_recovery_control_stale'; END IF;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_event.approved_by, 'recovery.restore.reopened', 'restore_recovery_event', _event_id::TEXT,
    jsonb_build_object('version', _event.version, 'external_authority_id', _event.external_authority_id));
  RETURN 'reopened';
END;
$$;

DROP FUNCTION public.get_restore_recovery_access_state();
CREATE FUNCTION public.get_restore_recovery_access_state()
RETURNS TABLE (blocked BOOLEAN)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
  SELECT NOT private.recovery_business_open();
$$;
REVOKE ALL ON FUNCTION public.get_restore_recovery_access_state() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_restore_recovery_access_state() TO anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.cleanup_expired_conversation_locks() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_expired_conversation_locks() TO service_role;

CREATE FUNCTION public.expire_conversation_lock(_conversation_id UUID)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NOT private.can_user_read_conversation(_conversation_id, auth.uid())
    OR NOT (public.is_admin() OR (public.is_operator() AND public.is_conversation_operator(_conversation_id)))
  THEN RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501'; END IF;
  UPDATE public.conversation_locks
  SET released_at = clock_timestamp(), released_by_user_id = NULL, release_reason = 'timeout'
  WHERE conversation_id = _conversation_id AND released_at IS NULL AND expires_at <= clock_timestamp();
  RETURN FOUND;
END;
$$;
REVOKE ALL ON FUNCTION public.expire_conversation_lock(UUID) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.expire_conversation_lock(UUID) TO authenticated;
