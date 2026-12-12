-- Apply with recovery writers drained. Do not rewrite contradictory evidence from
-- a recovery that is still active; resolve it with its authority before rollout.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM private.restore_recovery_deletion_replay replay
    JOIN private.restore_recovery_control control
      ON control.singleton AND control.current_event_id = replay.event_id
    LEFT JOIN private.deletion_completion_ledger ledger
      ON ledger.request_kind = replay.request_kind AND ledger.request_id = replay.request_id
    WHERE replay.status IN ('replayed', 'already_applied')
      AND (replay.hold OR ledger.evidence_hash IS DISTINCT FROM replay.authoritative_evidence_hash)
  ) THEN RAISE EXCEPTION 'contradictory_active_restore_replay_receipt'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.stage_restore_deletion_replay_for_server(
  _event_id UUID, _event_version INTEGER, _manifest_id TEXT,
  _request_kind TEXT, _request_id UUID, _policy_version TEXT,
  _completed_at TIMESTAMPTZ, _evidence_hash TEXT, _hold BOOLEAN
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _status TEXT;
  _local private.deletion_completion_ledger%ROWTYPE;
  _previous private.restore_recovery_deletion_replay%ROWTYPE;
  _latest_manifest_id TEXT;
  _request_exists BOOLEAN;
  _same_receipt BOOLEAN;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  PERFORM 1 FROM private.restore_recovery_events event
  WHERE event.id = _event_id AND event.version = _event_version
    AND event.status NOT IN ('reopened', 'approved_pending_external_release') FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'restore_recovery_event_stale'; END IF;
  SELECT manifest_id INTO _latest_manifest_id FROM private.restore_recovery_authority_manifests
  WHERE event_id = _event_id ORDER BY sequence DESC LIMIT 1;
  IF NOT FOUND OR _latest_manifest_id IS DISTINCT FROM _manifest_id THEN
    RAISE EXCEPTION 'restore_replay_manifest_stale';
  END IF;
  IF _request_kind NOT IN ('account', 'conversation') THEN RAISE EXCEPTION 'invalid_deletion_request_kind'; END IF;

  SELECT * INTO _previous FROM private.restore_recovery_deletion_replay replay
  WHERE replay.event_id = _event_id AND replay.request_kind = _request_kind
    AND replay.request_id = _request_id FOR UPDATE;
  _same_receipt := FOUND AND
    ROW(_previous.policy_version, _previous.authoritative_completed_at,
        _previous.authoritative_evidence_hash, _previous.hold)
    IS NOT DISTINCT FROM ROW(_policy_version, _completed_at, _evidence_hash, _hold);
  IF _previous.status = 'processing' AND _previous.lease_expires_at > clock_timestamp() THEN
    IF _same_receipt AND _previous.manifest_id = _manifest_id THEN RETURN; END IF;
    RAISE EXCEPTION 'recovery_deletion_claim_in_flight';
  END IF;

  IF _hold THEN
    _status := 'held';
  ELSE
    SELECT * INTO _local FROM private.deletion_completion_ledger ledger
    WHERE ledger.request_kind = _request_kind AND ledger.request_id = _request_id;
    IF FOUND AND _local.evidence_hash = _evidence_hash
      AND _local.active_system_completed_at >= _completed_at
    THEN
      _status := CASE WHEN _same_receipt AND _previous.status = 'replayed'
        THEN 'replayed' ELSE 'already_applied' END;
    ELSE
      SELECT CASE WHEN _request_kind = 'account'
        THEN EXISTS (SELECT 1 FROM public.account_deletion_requests request WHERE request.id = _request_id)
        ELSE EXISTS (SELECT 1 FROM public.conversation_deletion_requests request WHERE request.id = _request_id)
      END INTO _request_exists;
      _status := CASE WHEN _request_exists THEN 'pending' ELSE 'missing_source_reference' END;
    END IF;
  END IF;

  INSERT INTO private.restore_recovery_deletion_replay(
    event_id, manifest_id, request_kind, request_id, policy_version,
    authoritative_completed_at, authoritative_evidence_hash, hold, status, completed_at
  ) VALUES (_event_id, _manifest_id, _request_kind, _request_id, _policy_version,
    _completed_at, _evidence_hash, _hold, _status,
    CASE WHEN _status IN ('already_applied', 'replayed') THEN
      CASE WHEN _same_receipt THEN coalesce(_previous.completed_at, clock_timestamp())
        ELSE clock_timestamp() END
    END)
  ON CONFLICT (event_id, request_kind, request_id) DO UPDATE SET
    manifest_id = EXCLUDED.manifest_id, policy_version = EXCLUDED.policy_version,
    authoritative_completed_at = EXCLUDED.authoritative_completed_at,
    authoritative_evidence_hash = EXCLUDED.authoritative_evidence_hash,
    hold = EXCLUDED.hold, status = EXCLUDED.status, completed_at = EXCLUDED.completed_at,
    claim_token = NULL, lease_expires_at = NULL, failure_code = NULL,
    updated_at = clock_timestamp();
END;
$$;
