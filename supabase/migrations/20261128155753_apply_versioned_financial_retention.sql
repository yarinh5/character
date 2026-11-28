-- Evaluate only an explicitly approved, supported decision pinned to the account request.
-- This migration does not publish a policy, classify transactions, or authorize a purge.

CREATE OR REPLACE FUNCTION public.execute_account_retention_minimization_for_server(
  _request_id UUID,
  _claim_token UUID
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.account_deletion_requests%ROWTYPE;
  _now TIMESTAMPTZ := clock_timestamp();
  _hold_id UUID;
  _count INTEGER := 0;
  _open_safety INTEGER := 0;
  _anchor TIMESTAMPTZ;
  _financial_due_at TIMESTAMPTZ;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;

  PERFORM 1
  FROM private.account_deletion_steps step
  WHERE step.request_id = _request_id
    AND step.step_name = 'retention_minimization'
    AND step.status = 'processing'
    AND step.claim_token = _claim_token
    AND step.lease_expires_at > _now
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;

  SELECT * INTO _request
  FROM public.account_deletion_requests request
  WHERE request.id = _request_id
    AND request.irreversible_started_at IS NOT NULL
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_request_not_irreversible'; END IF;

  -- Personal content was minimized by the fenced predecessor steps.
  SELECT hold.id INTO _hold_id
  FROM private.deletion_holds hold
  WHERE hold.subject_kind = 'account' AND hold.subject_id = _request.user_id
    AND hold.record_type IN ('*', 'personal_content') AND hold.released_at IS NULL
  ORDER BY (hold.record_type = '*') DESC, hold.created_at LIMIT 1;
  INSERT INTO private.deletion_retention_results (
    request_id, record_type, policy_version, decision_status, outcome,
    anchor_at, due_at, hold_id, reason_code, evidence, claim_token
  ) VALUES (
    _request_id, 'personal_content', _request.retention_policy_version, 'approved',
    CASE WHEN _hold_id IS NULL THEN 'minimized' ELSE 'held' END,
    _request.confirmed_at, _request.content_deletion_due_at, _hold_id,
    CASE WHEN _hold_id IS NULL THEN 'predecessor_steps_verified' ELSE 'active_targeted_hold' END,
    jsonb_build_object('handled_by', ARRAY['database_content', 'storage']), _claim_token
  )
  ON CONFLICT (request_id, record_type) DO UPDATE SET
    outcome = EXCLUDED.outcome, anchor_at = EXCLUDED.anchor_at, due_at = EXCLUDED.due_at,
    hold_id = EXCLUDED.hold_id, reason_code = EXCLUDED.reason_code,
    evidence = EXCLUDED.evidence, evaluated_at = _now, claim_token = EXCLUDED.claim_token;

  -- Internal credit and level records keep amounts, balances, rights and identifiers.
  _hold_id := NULL;
  SELECT hold.id INTO _hold_id FROM private.deletion_holds hold
  WHERE hold.subject_kind = 'account' AND hold.subject_id = _request.user_id
    AND hold.record_type IN ('*', 'internal_credits_points') AND hold.released_at IS NULL
  ORDER BY (hold.record_type = '*') DESC, hold.created_at LIMIT 1;
  _count := 0;
  IF _hold_id IS NULL THEN
    UPDATE public.credit_transactions credit_tx
    SET reason = CASE WHEN credit_tx.reason IS NULL THEN NULL ELSE '[minimized]' END,
        metadata = COALESCE(credit_tx.metadata, '{}'::JSONB)
          - ARRAY['email', 'name', 'display_name', 'phone', 'content', 'message', 'note']
    WHERE credit_tx.user_id = _request.user_id
      AND credit_tx.type <> 'package_purchase'
      AND (
        credit_tx.reason IS DISTINCT FROM CASE WHEN credit_tx.reason IS NULL THEN NULL ELSE '[minimized]' END
        OR credit_tx.metadata ?| ARRAY['email', 'name', 'display_name', 'phone', 'content', 'message', 'note']
      );
    GET DIAGNOSTICS _count = ROW_COUNT;
  END IF;
  INSERT INTO private.deletion_retention_results (
    request_id, record_type, policy_version, decision_status, outcome,
    anchor_at, due_at, hold_id, reason_code, evidence, claim_token
  ) VALUES (
    _request_id, 'internal_credits_points', _request.retention_policy_version, 'approved',
    CASE WHEN _hold_id IS NOT NULL THEN 'held' ELSE 'pending_anchor' END,
    NULL, NULL, _hold_id,
    CASE WHEN _hold_id IS NOT NULL THEN 'active_targeted_hold' ELSE 'active_system_completion_anchor_pending' END,
    jsonb_build_object(
      'metadata_rows_minimized', _count,
      'ledger_amounts_preserved', true,
      'wallet_balances_preserved', true,
      'package_purchase_records_untouched', true
    ), _claim_token
  )
  ON CONFLICT (request_id, record_type) DO UPDATE SET
    outcome = EXCLUDED.outcome, anchor_at = EXCLUDED.anchor_at, due_at = EXCLUDED.due_at,
    hold_id = EXCLUDED.hold_id, reason_code = EXCLUDED.reason_code,
    evidence = EXCLUDED.evidence, evaluated_at = _now, claim_token = EXCLUDED.claim_token;

  -- Safety rows without an authoritative closure anchor remain protected.
  _hold_id := NULL; _count := 0; _open_safety := 0; _anchor := NULL;
  SELECT hold.id INTO _hold_id FROM private.deletion_holds hold
  WHERE hold.subject_kind = 'account' AND hold.subject_id = _request.user_id
    AND hold.record_type IN ('*', 'safety_reports') AND hold.released_at IS NULL
  ORDER BY (hold.record_type = '*') DESC, hold.created_at LIMIT 1;
  IF _hold_id IS NULL THEN
    UPDATE public.reports report
    SET details = NULL
    WHERE report.reporter_id = _request.user_id
      AND report.status IN ('resolved', 'dismissed')
      AND report.details IS NOT NULL;
    GET DIAGNOSTICS _count = ROW_COUNT;
    SELECT count(*) INTO _open_safety FROM public.reports report
      WHERE report.reporter_id = _request.user_id AND report.status IN ('open', 'reviewed');
    _open_safety := _open_safety + (
      SELECT count(*) FROM public.operator_client_reports report
      WHERE report.client_id = _request.user_id
    );
    SELECT max(report.updated_at) INTO _anchor FROM public.reports report
      WHERE report.reporter_id = _request.user_id AND report.status IN ('resolved', 'dismissed');
  END IF;
  INSERT INTO private.deletion_retention_results (
    request_id, record_type, policy_version, decision_status, outcome,
    anchor_at, due_at, hold_id, reason_code, evidence, claim_token
  ) VALUES (
    _request_id, 'safety_reports', _request.retention_policy_version, 'approved',
    CASE
      WHEN _hold_id IS NOT NULL THEN 'held'
      WHEN _open_safety > 0 THEN 'pending_anchor'
      WHEN _anchor IS NULL THEN 'no_records'
      ELSE 'retained_until'
    END,
    CASE WHEN _open_safety = 0 THEN _anchor ELSE NULL END,
    CASE WHEN _open_safety = 0 AND _anchor IS NOT NULL THEN _anchor + interval '24 months' ELSE NULL END,
    _hold_id,
    CASE
      WHEN _hold_id IS NOT NULL THEN 'active_targeted_hold'
      WHEN _open_safety > 0 THEN 'incident_closure_anchor_missing'
      WHEN _anchor IS NULL THEN 'no_matching_records'
      ELSE 'approved_retention_window'
    END,
    jsonb_build_object('details_minimized', _count, 'records_without_closure_anchor', _open_safety),
    _claim_token
  )
  ON CONFLICT (request_id, record_type) DO UPDATE SET
    outcome = EXCLUDED.outcome, anchor_at = EXCLUDED.anchor_at, due_at = EXCLUDED.due_at,
    hold_id = EXCLUDED.hold_id, reason_code = EXCLUDED.reason_code,
    evidence = EXCLUDED.evidence, evaluated_at = _now, claim_token = EXCLUDED.claim_token;

  -- Active blocks retain their relationship while free text is removed.
  _hold_id := NULL; _count := 0;
  SELECT hold.id INTO _hold_id FROM private.deletion_holds hold
  WHERE hold.subject_kind = 'account' AND hold.subject_id = _request.user_id
    AND hold.record_type IN ('*', 'blocks') AND hold.released_at IS NULL
  ORDER BY (hold.record_type = '*') DESC, hold.created_at LIMIT 1;
  IF _hold_id IS NULL THEN
    UPDATE public.operator_client_blocks client_block SET reason = NULL
    WHERE client_block.client_id = _request.user_id AND client_block.reason IS NOT NULL;
    GET DIAGNOSTICS _count = ROW_COUNT;
  END IF;
  INSERT INTO private.deletion_retention_results (
    request_id, record_type, policy_version, decision_status, outcome,
    anchor_at, due_at, hold_id, reason_code, evidence, claim_token
  ) VALUES (
    _request_id, 'blocks', _request.retention_policy_version, 'approved',
    CASE WHEN _hold_id IS NOT NULL THEN 'held' ELSE 'pending_anchor' END,
    NULL, NULL, _hold_id,
    CASE WHEN _hold_id IS NOT NULL THEN 'active_targeted_hold' ELSE 'active_system_completion_anchor_pending' END,
    jsonb_build_object('free_text_rows_minimized', _count, 'block_relations_preserved', true),
    _claim_token
  )
  ON CONFLICT (request_id, record_type) DO UPDATE SET
    outcome = EXCLUDED.outcome, anchor_at = EXCLUDED.anchor_at, due_at = EXCLUDED.due_at,
    hold_id = EXCLUDED.hold_id, reason_code = EXCLUDED.reason_code,
    evidence = EXCLUDED.evidence, evaluated_at = _now, claim_token = EXCLUDED.claim_token;

  -- Audit action/time and limited identifiers remain; direct metadata is removed.
  _hold_id := NULL; _count := 0; _anchor := NULL;
  SELECT hold.id INTO _hold_id FROM private.deletion_holds hold
  WHERE hold.subject_kind = 'account' AND hold.subject_id = _request.user_id
    AND hold.record_type IN ('*', 'admin_audit') AND hold.released_at IS NULL
  ORDER BY (hold.record_type = '*') DESC, hold.created_at LIMIT 1;
  IF _hold_id IS NULL THEN
    UPDATE public.audit_logs audit
    SET metadata = COALESCE(audit.metadata, '{}'::JSONB)
      - ARRAY['email', 'name', 'display_name', 'phone', 'content', 'message', 'note', 'details']
    WHERE (audit.actor_user_id = _request.user_id OR audit.entity_id = _request.user_id::TEXT)
      AND audit.metadata ?| ARRAY['email', 'name', 'display_name', 'phone', 'content', 'message', 'note', 'details'];
    GET DIAGNOSTICS _count = ROW_COUNT;
    SELECT max(audit.created_at) INTO _anchor FROM public.audit_logs audit
    WHERE audit.actor_user_id = _request.user_id OR audit.entity_id = _request.user_id::TEXT;
  END IF;
  INSERT INTO private.deletion_retention_results (
    request_id, record_type, policy_version, decision_status, outcome,
    anchor_at, due_at, hold_id, reason_code, evidence, claim_token
  ) VALUES (
    _request_id, 'admin_audit', _request.retention_policy_version, 'approved',
    CASE
      WHEN _hold_id IS NOT NULL THEN 'held'
      WHEN _anchor IS NULL THEN 'no_records'
      ELSE 'retained_until'
    END,
    _anchor, CASE WHEN _anchor IS NULL THEN NULL ELSE _anchor + interval '24 months' END,
    _hold_id,
    CASE
      WHEN _hold_id IS NOT NULL THEN 'active_targeted_hold'
      WHEN _anchor IS NULL THEN 'no_matching_records'
      ELSE 'approved_retention_window'
    END,
    jsonb_build_object('metadata_rows_minimized', _count, 'audit_action_and_time_preserved', true),
    _claim_token
  )
  ON CONFLICT (request_id, record_type) DO UPDATE SET
    outcome = EXCLUDED.outcome, anchor_at = EXCLUDED.anchor_at, due_at = EXCLUDED.due_at,
    hold_id = EXCLUDED.hold_id, reason_code = EXCLUDED.reason_code,
    evidence = EXCLUDED.evidence, evaluated_at = _now, claim_token = EXCLUDED.claim_token;

  -- A complete preservation decision is not permission to purge financial rows.
  SELECT _request.confirmed_at + policy.retention_interval INTO _financial_due_at
  FROM private.deletion_retention_policy policy
  WHERE policy.policy_version = _request.retention_policy_version
    AND policy.subject_kind = 'account' AND policy.record_type = 'financial_records'
    AND policy.decision_status = 'approved' AND policy.anchor_kind = 'confirmed_at'
    AND policy.retention_interval > interval '0 seconds'
    AND isfinite(_request.confirmed_at)
    AND _request.confirmed_at + policy.retention_interval > _now;

  _hold_id := NULL;
  SELECT hold.id INTO _hold_id FROM private.deletion_holds hold
  WHERE hold.subject_kind = 'account' AND hold.subject_id = _request.user_id
    AND hold.record_type IN ('*', 'financial_records') AND hold.released_at IS NULL
  ORDER BY (hold.record_type = '*') DESC, hold.created_at LIMIT 1;
  INSERT INTO private.deletion_retention_results (
    request_id, record_type, policy_version, decision_status, outcome,
    anchor_at, due_at, hold_id, reason_code, evidence, claim_token
  ) VALUES (
    _request_id, 'financial_records', _request.retention_policy_version,
    CASE WHEN _financial_due_at IS NULL THEN 'pending_legal' ELSE 'approved' END,
    CASE
      WHEN _hold_id IS NOT NULL THEN 'held'
      WHEN _financial_due_at IS NULL THEN 'pending_legal'
      ELSE 'retained_until'
    END,
    CASE WHEN _hold_id IS NULL AND _financial_due_at IS NOT NULL THEN _request.confirmed_at END,
    CASE WHEN _hold_id IS NULL THEN _financial_due_at END,
    _hold_id,
    CASE
      WHEN _hold_id IS NOT NULL THEN 'active_targeted_hold'
      WHEN _financial_due_at IS NULL THEN 'financial_classification_pending'
      ELSE 'approved_retention_window'
    END,
    jsonb_build_object('records_mutated', false, 'ledger_preserved', true), _claim_token
  )
  ON CONFLICT (request_id, record_type) DO UPDATE SET
    decision_status = EXCLUDED.decision_status, outcome = EXCLUDED.outcome,
    anchor_at = EXCLUDED.anchor_at, due_at = EXCLUDED.due_at,
    hold_id = EXCLUDED.hold_id, reason_code = EXCLUDED.reason_code,
    evidence = EXCLUDED.evidence, evaluated_at = _now, claim_token = EXCLUDED.claim_token;

  INSERT INTO private.deletion_retention_results (
    request_id, record_type, policy_version, decision_status, outcome,
    reason_code, evidence, claim_token
  ) VALUES (
    _request_id, 'backups', _request.retention_policy_version, 'provider_unverified',
    'provider_unverified', 'backup_expiry_not_verified',
    jsonb_build_object('active_system_completion_is_not_backup_expiry', true), _claim_token
  )
  ON CONFLICT (request_id, record_type) DO UPDATE SET
    outcome = EXCLUDED.outcome, anchor_at = NULL, due_at = NULL, hold_id = NULL,
    reason_code = EXCLUDED.reason_code, evidence = EXCLUDED.evidence,
    evaluated_at = _now, claim_token = EXCLUDED.claim_token;

  RETURN jsonb_build_object(
    'operation', 'retention_minimization_evaluated',
    'policy_version', _request.retention_policy_version,
    'ledger_amounts_preserved', true,
    'financial_classification_pending', _financial_due_at IS NULL,
    'backup_expiry_verified', false,
    'completion_ready', NOT EXISTS (
      SELECT 1
      FROM private.deletion_retention_results blocked
      WHERE blocked.request_id = _request_id
        AND (
          blocked.outcome IN ('held', 'pending_legal')
          OR (
            blocked.outcome = 'pending_anchor'
            AND blocked.reason_code <> 'active_system_completion_anchor_pending'
          )
        )
    ),
    'blocking_reasons', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'record_type', blocked.record_type,
        'reason_code', blocked.reason_code
      ) ORDER BY blocked.record_type)
      FROM private.deletion_retention_results blocked
      WHERE blocked.request_id = _request_id
        AND (
          blocked.outcome IN ('held', 'pending_legal')
          OR (
            blocked.outcome = 'pending_anchor'
            AND blocked.reason_code <> 'active_system_completion_anchor_pending'
          )
        )
    ), '[]'::JSONB),
    'results', (
      SELECT jsonb_object_agg(result.record_type, jsonb_build_object(
        'outcome', result.outcome,
        'reason_code', result.reason_code,
        'anchor_at', result.anchor_at,
        'due_at', result.due_at
      ) ORDER BY result.record_type)
      FROM private.deletion_retention_results result
      WHERE result.request_id = _request_id
    )
  );
END;
$$;
