CREATE OR REPLACE FUNCTION private.require_restore_deletion_workflow_claim(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT,
  _request_id UUID, _replay_claim_token UUID
)
RETURNS TIMESTAMPTZ LANGUAGE plpgsql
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
  RETURN _replay.lease_expires_at;
END;
$$;
REVOKE ALL ON FUNCTION private.require_restore_deletion_workflow_claim(UUID, INTEGER, TEXT, UUID, UUID)
  FROM PUBLIC, anon, authenticated, service_role;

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
BEGIN
  PERFORM private.require_restore_deletion_workflow_claim(
    _event_id, _event_version, _request_kind, _request_id, _replay_claim_token
  );
  -- The ordinary worker still owns its policy, predecessor, feature flag and step lease.
  IF _request_kind = 'account' THEN
    RETURN QUERY SELECT step.* FROM public.claim_account_deletion_step_for_server(_request_id) step;
  ELSE
    RETURN QUERY SELECT step.* FROM public.claim_conversation_deletion_step_for_server(_request_id) step;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_current_restore_deletion_replay_for_server(
  _event_id UUID, _event_version INTEGER
)
RETURNS TABLE (
  event_id UUID, request_kind TEXT, request_id UUID, attempt_count INTEGER,
  claim_token UUID, lease_expires_at TIMESTAMPTZ
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'service_role_required' USING ERRCODE = '42501';
  END IF;
  PERFORM 1 FROM private.restore_recovery_events event
  WHERE event.id = _event_id AND event.version = _event_version
    AND event.status = 'deletions_pending' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'restore_recovery_event_stale'; END IF;
  IF EXISTS (
    SELECT 1 FROM private.restore_recovery_deletion_replay replay
    WHERE replay.event_id = _event_id AND replay.mutation_pending
  ) THEN RAISE EXCEPTION 'recovery_deletion_mutation_unconfirmed'; END IF;
  RETURN QUERY SELECT claim.* FROM public.claim_restore_deletion_replay_for_server(_event_id) claim;
END;
$$;

CREATE OR REPLACE FUNCTION public.assert_restore_deletion_workflow_lease_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT, _request_id UUID,
  _replay_claim_token UUID, _step_name TEXT, _step_claim_token UUID
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
DECLARE _deadline TIMESTAMPTZ; _replay_expires_at TIMESTAMPTZ;
BEGIN
  _replay_expires_at := private.require_restore_deletion_workflow_claim(
    _event_id, _event_version, _request_kind, _request_id, _replay_claim_token
  );
  -- Leave more time on both leases than an individual provider request can use.
  _deadline := clock_timestamp() + interval '20 seconds';
  IF _replay_expires_at <= _deadline THEN RAISE EXCEPTION 'recovery_deletion_claim_stale'; END IF;
  IF NOT private.setting_bool(
    CASE WHEN _request_kind = 'account' THEN 'account_deletion_irreversible_enabled'
      ELSE 'conversation_deletion_irreversible_enabled' END,
    FALSE
  ) THEN RAISE EXCEPTION 'recovery_deletion_workflow_disabled'; END IF;
  IF _request_kind = 'account' THEN
    PERFORM 1 FROM private.account_deletion_steps step
    WHERE step.request_id = _request_id AND step.step_name = _step_name
      AND step.status = 'processing' AND step.claim_token = _step_claim_token
      AND step.lease_expires_at > _deadline;
  ELSE
    PERFORM 1 FROM private.conversation_deletion_steps step
    WHERE step.request_id = _request_id AND step.step_name = _step_name
      AND step.status = 'processing' AND step.claim_token = _step_claim_token
      AND step.lease_expires_at > _deadline;
  END IF;
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_restore_deletion_workflow_replay_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT, _request_id UUID, _replay_claim_token UUID
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  PERFORM private.require_restore_deletion_workflow_claim(
    _event_id, _event_version, _request_kind, _request_id, _replay_claim_token
  );
  IF _request_kind = 'account' THEN
    PERFORM 1 FROM public.account_deletion_requests request
    JOIN private.account_deletion_steps step ON step.request_id = request.id
    WHERE request.id = _request_id AND request.status IN ('active_system_completed', 'completed')
      AND step.step_name = 'finalize' AND step.status = 'completed';
  ELSE
    PERFORM 1 FROM public.conversation_deletion_requests request
    JOIN private.conversation_deletion_steps step ON step.request_id = request.id
    WHERE request.id = _request_id AND request.status IN ('active_system_completed', 'completed')
      AND step.step_name = 'finalize' AND step.status = 'completed';
  END IF;
  IF NOT FOUND THEN RAISE EXCEPTION 'recovery_deletion_workflow_incomplete'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_deletion_replay replay
    JOIN private.deletion_completion_ledger ledger
      ON ledger.request_kind = replay.request_kind AND ledger.request_id = replay.request_id
    WHERE replay.event_id = _event_id AND replay.request_kind = _request_kind
      AND replay.request_id = _request_id
      AND ledger.policy_version = replay.policy_version
      AND ledger.active_system_completed_at >= replay.authoritative_completed_at
      AND ledger.evidence_hash = replay.authoritative_evidence_hash
  ) THEN RAISE EXCEPTION 'recovery_deletion_completion_unverified'; END IF;
  PERFORM public.complete_restore_deletion_replay_for_server(
    _event_id, _request_kind, _request_id, _replay_claim_token
  );
END;
$$;

REVOKE ALL ON FUNCTION
  public.claim_current_restore_deletion_replay_for_server(UUID, INTEGER),
  public.assert_restore_deletion_workflow_lease_for_server(UUID, INTEGER, TEXT, UUID, UUID, TEXT, UUID),
  public.complete_restore_deletion_workflow_replay_for_server(UUID, INTEGER, TEXT, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.claim_current_restore_deletion_replay_for_server(UUID, INTEGER),
  public.assert_restore_deletion_workflow_lease_for_server(UUID, INTEGER, TEXT, UUID, UUID, TEXT, UUID),
  public.complete_restore_deletion_workflow_replay_for_server(UUID, INTEGER, TEXT, UUID, UUID)
  TO service_role;

CREATE OR REPLACE FUNCTION private.prevent_restore_generation_change_during_replay()
RETURNS TRIGGER LANGUAGE plpgsql
SET search_path = private, pg_temp
AS $$
BEGIN
  IF (NEW.version, NEW.status) IS DISTINCT FROM (OLD.version, OLD.status) AND EXISTS (
    SELECT 1 FROM private.restore_recovery_deletion_replay replay
    WHERE replay.event_id = OLD.id
      AND (replay.mutation_pending OR
        (replay.status = 'processing' AND replay.lease_expires_at > clock_timestamp()))
  ) THEN RAISE EXCEPTION 'recovery_deletion_claim_in_flight'; END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.prevent_restore_generation_change_during_replay()
  FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER prevent_restore_generation_change_during_replay
BEFORE UPDATE OF version, status ON private.restore_recovery_events
FOR EACH ROW EXECUTE FUNCTION private.prevent_restore_generation_change_during_replay();

ALTER TABLE private.restore_recovery_deletion_replay
  ADD COLUMN mutation_pending BOOLEAN NOT NULL DEFAULT FALSE;

CREATE OR REPLACE FUNCTION private.keep_restore_replay_claim_on_uncertain_mutation()
RETURNS TRIGGER LANGUAGE plpgsql
SET search_path = private, pg_temp
AS $$
BEGIN
  IF OLD.mutation_pending AND (NEW.status, NEW.claim_token, NEW.manifest_id, NEW.hold,
      NEW.authoritative_evidence_hash, NEW.authoritative_completed_at, NEW.policy_version)
    IS DISTINCT FROM (OLD.status, OLD.claim_token, OLD.manifest_id, OLD.hold,
      OLD.authoritative_evidence_hash, OLD.authoritative_completed_at, OLD.policy_version)
  THEN RAISE EXCEPTION 'recovery_deletion_mutation_unconfirmed'; END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.keep_restore_replay_claim_on_uncertain_mutation()
  FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER keep_restore_replay_claim_on_uncertain_mutation
BEFORE UPDATE ON private.restore_recovery_deletion_replay
FOR EACH ROW EXECUTE FUNCTION private.keep_restore_replay_claim_on_uncertain_mutation();

CREATE OR REPLACE FUNCTION private.prevent_deletion_reclaim_on_uncertain_restore_mutation()
RETURNS TRIGGER LANGUAGE plpgsql
SET search_path = private, pg_temp
AS $$
BEGIN
  IF NEW.attempt_count > OLD.attempt_count AND EXISTS (
    SELECT 1 FROM private.restore_recovery_deletion_replay replay
    WHERE replay.request_kind = TG_ARGV[0] AND replay.request_id = OLD.request_id
      AND replay.mutation_pending
  ) THEN RAISE EXCEPTION 'recovery_deletion_mutation_unconfirmed'; END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.prevent_deletion_reclaim_on_uncertain_restore_mutation()
  FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER block_account_reclaim_on_uncertain_restore
BEFORE UPDATE OF attempt_count ON private.account_deletion_steps
FOR EACH ROW EXECUTE FUNCTION private.prevent_deletion_reclaim_on_uncertain_restore_mutation('account');
CREATE TRIGGER block_conversation_reclaim_on_uncertain_restore
BEFORE UPDATE OF attempt_count ON private.conversation_deletion_steps
FOR EACH ROW EXECUTE FUNCTION private.prevent_deletion_reclaim_on_uncertain_restore_mutation('conversation');

CREATE OR REPLACE FUNCTION public.begin_restore_deletion_mutation_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT, _request_id UUID,
  _replay_claim_token UUID, _step_name TEXT, _step_claim_token UUID
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  PERFORM public.assert_restore_deletion_workflow_lease_for_server(
    _event_id, _event_version, _request_kind, _request_id, _replay_claim_token,
    _step_name, _step_claim_token
  );
  UPDATE private.restore_recovery_deletion_replay replay SET mutation_pending = TRUE
  WHERE replay.event_id = _event_id AND replay.request_kind = _request_kind
    AND replay.request_id = _request_id AND NOT replay.mutation_pending;
  IF NOT FOUND THEN RAISE EXCEPTION 'recovery_deletion_mutation_unconfirmed'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.confirm_restore_deletion_mutation_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT, _request_id UUID, _replay_claim_token UUID
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  PERFORM private.require_restore_deletion_workflow_claim(
    _event_id, _event_version, _request_kind, _request_id, _replay_claim_token
  );
  UPDATE private.restore_recovery_deletion_replay replay SET mutation_pending = FALSE
  WHERE replay.event_id = _event_id AND replay.request_kind = _request_kind
    AND replay.request_id = _request_id AND replay.mutation_pending;
  IF NOT FOUND THEN RAISE EXCEPTION 'recovery_deletion_mutation_unconfirmed'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.finalize_deletion_workflow_for_server(
  _request_kind TEXT, _request_id UUID, _claim_token UUID
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
DECLARE _evidence JSONB;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'service_role_required' USING ERRCODE = '42501';
  END IF;
  _evidence := public.record_deletion_completion_for_server(_request_kind, _request_id, _claim_token);
  IF _request_kind = 'account' THEN
    PERFORM public.complete_account_deletion_step_for_server(_request_id, 'finalize', _claim_token, _evidence);
  ELSE
    PERFORM public.complete_conversation_deletion_step_for_server(_request_id, 'finalize', _claim_token, _evidence);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.execute_restore_deletion_workflow_db_step_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT, _request_id UUID,
  _replay_claim_token UUID, _step_name TEXT, _step_claim_token UUID
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  PERFORM public.assert_restore_deletion_workflow_lease_for_server(
    _event_id, _event_version, _request_kind, _request_id, _replay_claim_token,
    _step_name, _step_claim_token
  );
  IF NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_deletion_replay replay
    WHERE replay.event_id = _event_id AND replay.request_kind = _request_kind
      AND replay.request_id = _request_id AND replay.mutation_pending
  ) THEN RAISE EXCEPTION 'recovery_deletion_mutation_not_started'; END IF;
  IF _step_name = 'finalize' THEN
    PERFORM public.finalize_deletion_workflow_for_server(_request_kind, _request_id, _step_claim_token);
    RETURN jsonb_build_object('operation', 'deletion_finalized');
  ELSIF _step_name = 'retention_minimization' AND _request_kind = 'account' THEN
    RETURN public.execute_account_retention_minimization_for_server(_request_id, _step_claim_token);
  ELSIF _step_name = 'database_content' AND _request_kind = 'account' THEN
    RETURN public.execute_account_deletion_database_step_for_server(_request_id, _step_claim_token);
  ELSIF _step_name = 'database_content' AND _request_kind = 'conversation' THEN
    RETURN public.execute_conversation_deletion_database_step_for_server(_request_id, _step_claim_token);
  END IF;
  RAISE EXCEPTION 'invalid_deletion_step';
END;
$$;

-- An older, provisional receipt must not become evidence for a completed replay.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM private.deletion_completion_ledger ledger
    WHERE (ledger.request_kind = 'account' AND NOT EXISTS (
      SELECT 1 FROM private.account_deletion_steps step WHERE step.request_id = ledger.request_id
        AND step.step_name = 'finalize' AND step.status = 'completed'
    )) OR (ledger.request_kind = 'conversation' AND NOT EXISTS (
      SELECT 1 FROM private.conversation_deletion_steps step WHERE step.request_id = ledger.request_id
        AND step.step_name = 'finalize' AND step.status = 'completed'
    ))
  ) THEN RAISE EXCEPTION 'provisional_deletion_receipt_requires_reconciliation'; END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.record_deletion_completion_for_server(TEXT, UUID, UUID)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.complete_restore_deletion_replay_for_server(UUID, TEXT, UUID, UUID)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION
  public.begin_restore_deletion_mutation_for_server(UUID, INTEGER, TEXT, UUID, UUID, TEXT, UUID),
  public.confirm_restore_deletion_mutation_for_server(UUID, INTEGER, TEXT, UUID, UUID),
  public.execute_restore_deletion_workflow_db_step_for_server(UUID, INTEGER, TEXT, UUID, UUID, TEXT, UUID),
  public.finalize_deletion_workflow_for_server(TEXT, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.begin_restore_deletion_mutation_for_server(UUID, INTEGER, TEXT, UUID, UUID, TEXT, UUID),
  public.confirm_restore_deletion_mutation_for_server(UUID, INTEGER, TEXT, UUID, UUID),
  public.execute_restore_deletion_workflow_db_step_for_server(UUID, INTEGER, TEXT, UUID, UUID, TEXT, UUID),
  public.finalize_deletion_workflow_for_server(TEXT, UUID, UUID)
  TO service_role;
