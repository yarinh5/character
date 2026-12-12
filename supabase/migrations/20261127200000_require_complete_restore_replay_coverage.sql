CREATE OR REPLACE FUNCTION private.require_complete_restore_replay_manifest(_event_id UUID)
RETURNS private.restore_recovery_authority_manifests
LANGUAGE plpgsql
SET search_path = private, pg_temp
AS $$
DECLARE _manifest private.restore_recovery_authority_manifests%ROWTYPE;
BEGIN
  -- Serialize replay checks with manifest import, which invalidates replay authorization.
  PERFORM 1 FROM private.restore_recovery_events WHERE id = _event_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'restore_recovery_event_stale'; END IF;
  SELECT * INTO _manifest FROM private.restore_recovery_authority_manifests
  WHERE event_id = _event_id ORDER BY sequence DESC LIMIT 1;
  IF NOT FOUND OR NOT _manifest.deletion_coverage_complete THEN
    RAISE EXCEPTION 'recovery_replay_coverage_incomplete';
  END IF;
  RETURN _manifest;
END;
$$;
REVOKE ALL ON FUNCTION private.require_complete_restore_replay_manifest(UUID)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.authorize_restore_deletion_replay_for_server(
  _event_id UUID, _expected_version INTEGER, _authorization_evidence_hash TEXT
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF _authorization_evidence_hash IS NULL OR _authorization_evidence_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'recovery_replay_authorization_invalid';
  END IF;
  PERFORM 1 FROM private.restore_recovery_events event
  WHERE event.id = _event_id AND event.version = _expected_version
    AND event.status = 'deletions_pending' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'restore_recovery_event_stale'; END IF;
  PERFORM private.require_complete_restore_replay_manifest(_event_id);
  UPDATE private.restore_recovery_control SET
    recovery_deletion_replay_enabled = TRUE, updated_at = clock_timestamp()
  WHERE singleton AND current_event_id = _event_id AND access_state = 'blocked';
  IF NOT FOUND THEN RAISE EXCEPTION 'restore_recovery_control_stale'; END IF;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (NULL, 'recovery.restore.replay_authorized', 'restore_recovery_event', _event_id::TEXT,
    jsonb_build_object('version', _expected_version, 'authorization_evidence_hash', _authorization_evidence_hash));
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_restore_deletion_replay_for_server(_event_id UUID)
RETURNS TABLE (
  event_id UUID, request_kind TEXT, request_id UUID, attempt_count INTEGER,
  claim_token UUID, lease_expires_at TIMESTAMPTZ
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  PERFORM private.require_complete_restore_replay_manifest(_event_id);
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_control control
    WHERE control.singleton AND control.access_state = 'blocked'
      AND control.current_event_id = _event_id
      AND control.recovery_deletion_replay_enabled
  ) THEN RAISE EXCEPTION 'recovery_deletion_replay_disabled'; END IF;
  RETURN QUERY
  WITH candidate AS (
    SELECT replay.event_id, replay.request_kind, replay.request_id
    FROM private.restore_recovery_deletion_replay replay
    WHERE replay.event_id = _event_id AND replay.attempt_count < 5
      AND (replay.status IN ('pending', 'failed')
        OR (replay.status = 'processing' AND replay.lease_expires_at <= clock_timestamp()))
      AND NOT replay.hold
    ORDER BY replay.updated_at, replay.request_kind, replay.request_id
    LIMIT 1 FOR UPDATE SKIP LOCKED
  )
  UPDATE private.restore_recovery_deletion_replay replay SET
    status = 'processing', attempt_count = replay.attempt_count + 1,
    claim_token = gen_random_uuid(), lease_expires_at = clock_timestamp() + interval '5 minutes',
    failure_code = NULL, updated_at = clock_timestamp()
  FROM candidate
  WHERE replay.event_id = candidate.event_id AND replay.request_kind = candidate.request_kind
    AND replay.request_id = candidate.request_id
  RETURNING replay.event_id, replay.request_kind, replay.request_id,
    replay.attempt_count, replay.claim_token, replay.lease_expires_at;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_restore_deletion_replay_for_server(
  _event_id UUID, _request_kind TEXT, _request_id UUID, _claim_token UUID
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
DECLARE
  _manifest private.restore_recovery_authority_manifests%ROWTYPE;
  _expected_hash TEXT; _local_hash TEXT;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  _manifest := private.require_complete_restore_replay_manifest(_event_id);
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_control control
    WHERE control.singleton AND control.access_state = 'blocked'
      AND control.current_event_id = _event_id
      AND control.recovery_deletion_replay_enabled
  ) THEN RAISE EXCEPTION 'recovery_deletion_replay_disabled'; END IF;
  SELECT replay.authoritative_evidence_hash, ledger.evidence_hash
  INTO _expected_hash, _local_hash
  FROM private.restore_recovery_deletion_replay replay
  LEFT JOIN private.deletion_completion_ledger ledger
    ON ledger.request_kind = replay.request_kind AND ledger.request_id = replay.request_id
  WHERE replay.event_id = _event_id AND replay.request_kind = _request_kind
    AND replay.request_id = _request_id AND replay.status = 'processing'
    AND replay.claim_token = _claim_token AND replay.lease_expires_at > clock_timestamp()
  FOR UPDATE OF replay;
  IF _expected_hash IS NULL THEN RAISE EXCEPTION 'recovery_deletion_claim_stale'; END IF;
  IF _local_hash IS NULL OR _local_hash <> _expected_hash THEN
    RAISE EXCEPTION 'recovery_deletion_completion_unverified';
  END IF;
  UPDATE private.restore_recovery_deletion_replay SET
    status = 'replayed', completed_at = clock_timestamp(), claim_token = NULL,
    lease_expires_at = NULL, failure_code = NULL, updated_at = clock_timestamp()
  WHERE event_id = _event_id AND request_kind = _request_kind AND request_id = _request_id
    AND claim_token = _claim_token;
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_deletion_replay replay
    WHERE replay.event_id = _event_id AND replay.status NOT IN ('replayed', 'already_applied')
  ) THEN
    UPDATE private.restore_recovery_requirements SET status = 'verified', reason_code = NULL,
      evidence_source = _manifest.manifest_id, evidence_hash = _manifest.manifest_hash,
      evidence_recorded_at = clock_timestamp(), updated_at = clock_timestamp()
    WHERE event_id = _event_id AND requirement_name = 'deletion_replay';
    UPDATE private.restore_recovery_control SET recovery_deletion_replay_enabled = FALSE,
      updated_at = clock_timestamp()
    WHERE singleton AND current_event_id = _event_id;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_restore_recovery_release_for_server(
  _event_id UUID, _event_version INTEGER, _external_lock_id TEXT,
  _release_evidence_hash TEXT
)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _event private.restore_recovery_events%ROWTYPE;
  _manifest private.restore_recovery_authority_manifests%ROWTYPE;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO STRICT _event FROM private.restore_recovery_events WHERE id = _event_id FOR UPDATE;
  IF _event.version <> _event_version OR _event.status <> 'approved_pending_external_release'
    OR _event.external_lock_id <> _external_lock_id
    OR _event.approval_event_id <> _event.id OR _event.approval_version <> _event.version
    OR _release_evidence_hash !~ '^[0-9a-f]{64}$'
  THEN RAISE EXCEPTION 'restore_recovery_release_not_authorized'; END IF;
  _manifest := private.require_complete_restore_replay_manifest(_event_id);
  -- An approval written before the coverage fence must not bypass it at release.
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
