CREATE TABLE private.restore_credit_minimization_scope (
  backend_pid INTEGER NOT NULL,
  transaction_id XID8 NOT NULL,
  user_id UUID NOT NULL,
  PRIMARY KEY (backend_pid, transaction_id)
);
ALTER TABLE private.restore_credit_minimization_scope ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.restore_credit_minimization_scope
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.block_business_mutation_during_recovery()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
BEGIN
  IF TG_RELID = 'public.credit_transactions'::regclass
     AND TG_OP = 'UPDATE' AND auth.role() = 'service_role' THEN
    IF EXISTS (
      SELECT 1 FROM private.restore_credit_minimization_scope scope
      WHERE scope.backend_pid = pg_backend_pid()
        AND scope.transaction_id = pg_current_xact_id_if_assigned()
        AND scope.user_id = OLD.user_id
    )
      AND OLD.type <> 'package_purchase'
      AND (to_jsonb(NEW) - ARRAY['reason', 'metadata']) = (to_jsonb(OLD) - ARRAY['reason', 'metadata'])
      AND NEW.reason IS NOT DISTINCT FROM (CASE WHEN OLD.reason IS NULL THEN NULL ELSE '[minimized]' END)
      AND NEW.metadata = COALESCE(OLD.metadata, '{}'::JSONB)
        - ARRAY['email', 'name', 'display_name', 'phone', 'content', 'message', 'note']
    THEN
      RETURN NEW;
    END IF;
  END IF;

  PERFORM private.ensure_recovery_business_open();
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.execute_restore_deletion_workflow_db_step_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT, _request_id UUID,
  _replay_claim_token UUID, _step_name TEXT, _step_claim_token UUID
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER
SET search_path = private, pg_temp
AS $$
DECLARE
  _transaction_id XID8;
  _result JSONB;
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
    -- Both leases have been checked. Only this invocation may scrub this subject's metadata.
    _transaction_id := pg_current_xact_id();
    INSERT INTO private.restore_credit_minimization_scope (backend_pid, transaction_id, user_id)
    SELECT pg_backend_pid(), _transaction_id, request.user_id
    FROM public.account_deletion_requests request
    WHERE request.id = _request_id AND request.irreversible_started_at IS NOT NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'deletion_request_not_irreversible'; END IF;

    _result := public.execute_account_retention_minimization_for_server(_request_id, _step_claim_token);
    DELETE FROM private.restore_credit_minimization_scope
    WHERE backend_pid = pg_backend_pid() AND transaction_id = _transaction_id;
    RETURN _result;
  ELSIF _step_name = 'database_content' AND _request_kind = 'account' THEN
    RETURN public.execute_account_deletion_database_step_for_server(_request_id, _step_claim_token);
  ELSIF _step_name = 'database_content' AND _request_kind = 'conversation' THEN
    RETURN public.execute_conversation_deletion_database_step_for_server(_request_id, _step_claim_token);
  END IF;
  RAISE EXCEPTION 'invalid_deletion_step';
END;
$$;
