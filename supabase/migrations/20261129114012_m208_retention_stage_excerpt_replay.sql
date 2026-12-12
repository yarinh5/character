-- A matching historical receipt can predate excerpt redaction. Such a scope
-- must run the authorized replay before import can certify deletion coverage.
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
      AND NOT EXISTS (
        SELECT 1 FROM private.completed_deletion_excerpt_repairs repair
        WHERE repair.kind = _request_kind AND repair.request_id = _request_id
      )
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
