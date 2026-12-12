CREATE OR REPLACE FUNCTION public.claim_restore_deletion_workflow_step_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT,
  _request_id UUID, _replay_claim_token UUID
)
RETURNS TABLE (
  request_id UUID, step_name TEXT, attempt_count INTEGER,
  claim_token UUID, lease_expires_at TIMESTAMPTZ
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
DECLARE
  _replay private.restore_recovery_deletion_replay%ROWTYPE;
  _subject_id UUID;
  _policy_version TEXT;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'service_role_required' USING ERRCODE = '42501';
  END IF;
  PERFORM private.require_complete_restore_replay_manifest(_event_id);
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_events event
    WHERE event.id = _event_id AND event.version = _event_version
      AND event.status = 'deletions_pending'
  ) THEN RAISE EXCEPTION 'restore_recovery_event_stale'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_control control
    WHERE control.singleton AND control.current_event_id = _event_id
      AND control.access_state = 'blocked' AND control.recovery_deletion_replay_enabled
  ) THEN RAISE EXCEPTION 'recovery_deletion_replay_disabled'; END IF;
  SELECT * INTO _replay FROM private.restore_recovery_deletion_replay replay
  WHERE replay.event_id = _event_id AND replay.request_kind = _request_kind
    AND replay.request_id = _request_id AND replay.status = 'processing'
    AND NOT replay.hold AND replay.claim_token = _replay_claim_token
    AND replay.lease_expires_at > clock_timestamp()
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'recovery_deletion_claim_stale'; END IF;

  IF _request_kind = 'account' THEN
    SELECT request.user_id, request.retention_policy_version
    INTO _subject_id, _policy_version FROM public.account_deletion_requests request
    WHERE request.id = _request_id AND request.status <> 'cancelled' FOR UPDATE;
  ELSE
    SELECT request.conversation_id, request.retention_policy_version
    INTO _subject_id, _policy_version FROM public.conversation_deletion_requests request
    WHERE request.id = _request_id AND request.status <> 'cancelled' FOR UPDATE;
  END IF;
  IF _subject_id IS NULL OR _policy_version IS DISTINCT FROM _replay.policy_version THEN
    RAISE EXCEPTION 'recovery_deletion_request_unverified';
  END IF;
  IF EXISTS (
    SELECT 1 FROM private.deletion_holds hold
    WHERE hold.subject_kind = _request_kind AND hold.subject_id = _subject_id
      AND hold.released_at IS NULL
  ) THEN RAISE EXCEPTION 'recovery_deletion_local_hold'; END IF;
  IF _replay.lease_expires_at <= clock_timestamp() THEN
    RAISE EXCEPTION 'recovery_deletion_claim_stale';
  END IF;

  -- The ordinary worker still owns its policy, predecessor, feature flag and step lease.
  IF _request_kind = 'account' THEN
    RETURN QUERY SELECT step.* FROM public.claim_account_deletion_step_for_server(_request_id) step;
  ELSE
    RETURN QUERY SELECT step.* FROM public.claim_conversation_deletion_step_for_server(_request_id) step;
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.claim_restore_deletion_workflow_step_for_server(UUID, INTEGER, TEXT, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_restore_deletion_workflow_step_for_server(UUID, INTEGER, TEXT, UUID, UUID)
  TO service_role;
