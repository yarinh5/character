-- AC26: only the freshly verified owner can claim session revocation.
-- Take the request lock before its proof or revocation step in every such path.
CREATE OR REPLACE FUNCTION public.verify_account_deletion_for_server(
  _request_id UUID,
  _token_hash TEXT,
  _verified_user_id UUID
)
RETURNS TABLE (id UUID, status TEXT, verified_at TIMESTAMPTZ)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _verification private.account_deletion_verifications%ROWTYPE;
  _request public.account_deletion_requests%ROWTYPE;
  _now TIMESTAMPTZ;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.id = _request_id FOR UPDATE;
  SELECT * INTO _verification FROM private.account_deletion_verifications verification
  WHERE verification.request_id = _request_id FOR UPDATE;
  _now := clock_timestamp();
  IF NOT FOUND OR _verification.consumed_at IS NOT NULL
    OR _verification.expires_at <= _now
    OR _verification.token_hash IS DISTINCT FROM _token_hash THEN
    RAISE EXCEPTION 'deletion_verification_invalid_or_expired';
  END IF;
  IF _request.id IS NULL OR _request.status <> 'awaiting_verification'
    OR _request.user_id IS DISTINCT FROM _verified_user_id THEN
    RAISE EXCEPTION 'deletion_request_not_verifiable';
  END IF;
  PERFORM 1 FROM auth.users auth_user
  WHERE auth_user.id = _request.user_id
    AND auth_user.email IS NOT NULL
    AND auth_user.email_confirmed_at IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'verified_email_required'; END IF;

  UPDATE private.account_deletion_verifications SET consumed_at = _now
  WHERE request_id = _request_id;
  UPDATE public.account_deletion_requests request
  SET status = 'cancellation_window',
      verified_at = COALESCE(request.verified_at, _now),
      confirmed_at = COALESCE(request.confirmed_at, _now),
      access_blocked_at = COALESCE(request.access_blocked_at, _now),
      cancellation_deadline = COALESCE(request.cancellation_deadline, _now + interval '7 days'),
      content_deletion_due_at = COALESCE(request.content_deletion_due_at, _now + interval '30 days'),
      retention_policy_version = COALESCE(request.retention_policy_version, 'p04-2026-11-11'),
      updated_at = _now
  WHERE request.id = _request_id
  RETURNING request.id, request.status, request.verified_at INTO id, status, verified_at;

  UPDATE public.profiles profile
  SET status = 'deletion_requested', updated_at = _now
  WHERE profile.user_id = _request.user_id AND COALESCE(profile.status, 'active') = 'active';

  INSERT INTO private.account_deletion_steps (request_id, step_name, status)
  VALUES
    (_request_id, 'session_revocation', 'pending'),
    (_request_id, 'database_content', 'pending'),
    (_request_id, 'storage', 'pending'),
    (_request_id, 'retention_minimization', 'pending'),
    (_request_id, 'auth_delete', 'pending'),
    (_request_id, 'finalize', 'pending')
  ON CONFLICT (request_id, step_name) DO NOTHING;
  RETURN NEXT;
END;
$$;

-- Call only with the request locked. Both issuance and consumption check eligibility.
CREATE FUNCTION private.account_deletion_revocation_retry_eligible(
  _request public.account_deletion_requests,
  _now TIMESTAMPTZ
)
RETURNS BOOLEAN
LANGUAGE sql
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT _request.status = 'cancellation_window'
    AND _request.failure_code IS NOT DISTINCT FROM 'auth_session_revocation_failed'
    AND _request.verified_at IS NOT NULL AND _request.access_blocked_at IS NOT NULL
    AND _request.confirmed_at IS NOT NULL
    AND _request.cancellation_deadline IS NOT NULL
    AND LEAST(_request.cancellation_deadline, _request.confirmed_at + interval '7 days') > _now
    AND _request.irreversible_started_at IS NULL
    AND EXISTS (
      SELECT 1 FROM private.account_deletion_steps step
      WHERE step.request_id = _request.id AND step.step_name = 'session_revocation'
        AND step.status = 'failed' AND step.failure_code = 'auth_session_revocation_failed'
        AND step.attempt_count BETWEEN 1 AND 4
        AND (step.lease_expires_at IS NULL OR step.lease_expires_at <= _now)
    );
$$;
REVOKE ALL ON FUNCTION private.account_deletion_revocation_retry_eligible(public.account_deletion_requests, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.prepare_account_deletion_retry_for_server(
  _request_id UUID,
  _verified_user_id UUID,
  _token_hash TEXT,
  _expires_at TIMESTAMPTZ
)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.account_deletion_requests%ROWTYPE;
  _now TIMESTAMPTZ;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF _token_hash IS NULL OR _token_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid_token_hash'; END IF;
  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.id = _request_id AND request.user_id = _verified_user_id FOR UPDATE;
  _now := clock_timestamp();
  IF NOT FOUND OR NOT private.account_deletion_revocation_retry_eligible(_request, _now) THEN
    RAISE EXCEPTION 'deletion_request_not_verifiable';
  END IF;
  PERFORM 1 FROM auth.users auth_user
  WHERE auth_user.id = _verified_user_id AND auth_user.email IS NOT NULL
    AND auth_user.email_confirmed_at IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'verified_email_required'; END IF;
  IF _expires_at IS NULL OR _expires_at <= _now OR _expires_at > _now + interval '30 minutes' THEN
    RAISE EXCEPTION 'invalid_verification_expiry';
  END IF;

  -- The initial proof is already consumed. Reuse its request-bound slot, not the cancellation proof.
  INSERT INTO private.account_deletion_verifications AS verification (request_id, token_hash, expires_at)
  VALUES (_request_id, _token_hash,
    LEAST(_expires_at, _request.cancellation_deadline, _request.confirmed_at + interval '7 days'))
  ON CONFLICT (request_id) DO UPDATE
  SET token_hash = EXCLUDED.token_hash, expires_at = EXCLUDED.expires_at,
    consumed_at = NULL, created_at = _now
  WHERE verification.token_hash IS DISTINCT FROM EXCLUDED.token_hash;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid_token_hash'; END IF;
END;
$$;

CREATE FUNCTION public.verify_and_claim_account_deletion_revocation_for_server(
  _request_id UUID,
  _token_hash TEXT,
  _verified_user_id UUID
)
RETURNS TABLE (
  request_id UUID, step_name TEXT, attempt_count INTEGER,
  claim_token UUID, lease_expires_at TIMESTAMPTZ
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.account_deletion_requests%ROWTYPE;
  _verification private.account_deletion_verifications%ROWTYPE;
  _initial BOOLEAN;
  _now TIMESTAMPTZ;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.id = _request_id AND request.user_id = _verified_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_request_not_verifiable'; END IF;
  _initial := _request.status = 'awaiting_verification';

  IF _initial THEN
    PERFORM public.verify_account_deletion_for_server(_request_id, _token_hash, _verified_user_id);
    SELECT * INTO _request FROM public.account_deletion_requests request WHERE request.id = _request_id;
  ELSE
    IF NOT private.account_deletion_revocation_retry_eligible(_request, clock_timestamp()) THEN
      RAISE EXCEPTION 'session_revocation_claim_unavailable';
    END IF;
    PERFORM 1 FROM auth.users auth_user
    WHERE auth_user.id = _verified_user_id AND auth_user.email IS NOT NULL
      AND auth_user.email_confirmed_at IS NOT NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'verified_email_required'; END IF;
    SELECT * INTO _verification FROM private.account_deletion_verifications verification
    WHERE verification.request_id = _request_id FOR UPDATE;
    IF NOT FOUND OR _verification.consumed_at IS NOT NULL
      OR _verification.expires_at <= clock_timestamp()
      OR _verification.token_hash IS DISTINCT FROM _token_hash THEN
      RAISE EXCEPTION 'deletion_verification_invalid_or_expired';
    END IF;
  END IF;

  _now := clock_timestamp();
  RETURN QUERY
  UPDATE private.account_deletion_steps step
  SET status = 'processing', attempt_count = step.attempt_count + 1,
    claimed_at = _now, claim_token = gen_random_uuid(),
    lease_expires_at = _now + interval '5 minutes', failure_code = NULL, updated_at = _now
  WHERE step.request_id = _request_id AND step.step_name = 'session_revocation'
    AND _request.confirmed_at IS NOT NULL AND _request.cancellation_deadline IS NOT NULL
    AND LEAST(_request.cancellation_deadline, _request.confirmed_at + interval '7 days') > _now
    AND _request.irreversible_started_at IS NULL
    AND (step.lease_expires_at IS NULL OR step.lease_expires_at <= _now)
    AND (
      (_initial AND step.status = 'pending' AND step.attempt_count = 0)
      OR (NOT _initial AND _verification.expires_at > _now AND step.status = 'failed'
        AND step.failure_code = 'auth_session_revocation_failed' AND step.attempt_count BETWEEN 1 AND 4)
    )
    AND NOT EXISTS (
      SELECT 1 FROM private.deletion_retention_policy policy
      WHERE policy.policy_version = _request.retention_policy_version
        AND policy.subject_kind = 'account' AND policy.blocks_step = step.step_name
        AND policy.decision_status <> 'approved'
    )
  RETURNING step.request_id, step.step_name, step.attempt_count,
    step.claim_token, step.lease_expires_at;
  IF NOT FOUND THEN RAISE EXCEPTION 'session_revocation_claim_unavailable'; END IF;

  IF NOT _initial THEN
    UPDATE private.account_deletion_verifications verification SET consumed_at = _now
    WHERE verification.request_id = _request_id;
  END IF;
END;
$$;

-- Recheck authority immediately before Edge dispatches to the separate Auth service.
-- A provider call admitted here may race with cancellation, but cannot settle over it.
CREATE FUNCTION public.authorize_account_deletion_revocation_for_server(
  _request_id UUID,
  _verified_user_id UUID,
  _claim_token UUID
)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.account_deletion_requests%ROWTYPE;
  _now TIMESTAMPTZ;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.id = _request_id AND request.user_id = _verified_user_id FOR UPDATE;
  _now := clock_timestamp();
  IF NOT FOUND OR _request.status <> 'cancellation_window'
    OR _request.verified_at IS NULL OR _request.access_blocked_at IS NULL
    OR _request.confirmed_at IS NULL OR _request.cancellation_deadline IS NULL
    OR LEAST(_request.cancellation_deadline, _request.confirmed_at + interval '7 days') <= _now
    OR _request.irreversible_started_at IS NOT NULL THEN
    RAISE EXCEPTION 'revocation_dispatch_unavailable';
  END IF;
  PERFORM 1 FROM private.account_deletion_steps step
  WHERE step.request_id = _request_id AND step.step_name = 'session_revocation'
    AND step.status = 'processing' AND step.claim_token = _claim_token
    AND step.lease_expires_at > _now;
  IF NOT FOUND THEN RAISE EXCEPTION 'revocation_dispatch_unavailable'; END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.prepare_account_deletion_retry_for_server(UUID, UUID, TEXT, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.verify_and_claim_account_deletion_revocation_for_server(UUID, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.authorize_account_deletion_revocation_for_server(UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.prepare_account_deletion_retry_for_server(UUID, UUID, TEXT, TIMESTAMPTZ),
  public.verify_and_claim_account_deletion_revocation_for_server(UUID, TEXT, UUID),
  public.authorize_account_deletion_revocation_for_server(UUID, UUID, UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.claim_account_deletion_step_for_server(_request_id UUID)
RETURNS TABLE (
  request_id UUID, step_name TEXT, attempt_count INTEGER,
  claim_token UUID, lease_expires_at TIMESTAMPTZ
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.account_deletion_requests%ROWTYPE;
  _irreversible_enabled BOOLEAN := private.setting_bool('account_deletion_irreversible_enabled', FALSE);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.id = _request_id FOR UPDATE;
  IF NOT FOUND OR _request.status IN ('cancelled', 'completed', 'active_system_completed') THEN RETURN; END IF;

  IF _request.status = 'cancellation_window' AND clock_timestamp() >= _request.cancellation_deadline THEN
    IF NOT _irreversible_enabled THEN
      UPDATE public.account_deletion_requests SET status = 'blocked_retention', updated_at = clock_timestamp()
      WHERE id = _request_id;
    ELSE
      UPDATE public.account_deletion_requests
      SET status = 'ready_for_deletion', irreversible_started_at = COALESCE(irreversible_started_at, clock_timestamp()),
        updated_at = clock_timestamp()
      WHERE id = _request_id AND irreversible_started_at IS NULL;
    END IF;
  END IF;

  RETURN QUERY
  WITH candidate AS (
    SELECT step.request_id, step.step_name
    FROM private.account_deletion_steps step
    JOIN public.account_deletion_requests request ON request.id = step.request_id
    WHERE step.request_id = _request_id
      AND step.step_name <> 'session_revocation'
      AND step.attempt_count < 5
      AND (step.status IN ('pending', 'failed')
        OR (step.status = 'processing' AND step.lease_expires_at <= clock_timestamp()))
      AND (
        step.step_name <> 'retention_minimization'
        OR step.failure_code IS DISTINCT FROM 'retention_conditions_pending'
      )
      AND _irreversible_enabled
      AND request.irreversible_started_at IS NOT NULL
      AND NOT private.account_deletion_hold_blocks_step(request.user_id, step.step_name)
      AND (
        step.step_name NOT IN ('database_content', 'storage')
        OR EXISTS (
          SELECT 1 FROM private.account_deletion_steps predecessor
          WHERE predecessor.request_id = step.request_id
            AND predecessor.step_name = CASE step.step_name
              WHEN 'database_content' THEN 'session_revocation'
              WHEN 'storage' THEN 'database_content'
            END
            AND predecessor.status = 'completed'
        )
      )
      AND NOT EXISTS (
        SELECT 1 FROM private.deletion_retention_policy policy
        WHERE policy.policy_version = request.retention_policy_version
          AND policy.subject_kind = 'account'
          AND policy.blocks_step = step.step_name
          AND policy.decision_status <> 'approved'
      )
      AND NOT EXISTS (
        SELECT 1 FROM private.account_deletion_steps predecessor
        WHERE predecessor.request_id = step.request_id
          AND (
            CASE step.step_name
              WHEN 'retention_minimization' THEN predecessor.step_name = 'storage'
              WHEN 'auth_delete' THEN predecessor.step_name = 'retention_minimization'
              WHEN 'finalize' THEN predecessor.step_name IN (
                'session_revocation', 'database_content', 'storage', 'retention_minimization', 'auth_delete'
              )
              ELSE FALSE
            END
          )
          AND predecessor.status <> 'completed'
      )
    ORDER BY CASE step.step_name
      WHEN 'database_content' THEN 2 WHEN 'storage' THEN 3
      WHEN 'retention_minimization' THEN 4 WHEN 'auth_delete' THEN 5 ELSE 6 END
    LIMIT 1 FOR UPDATE OF step SKIP LOCKED
  )
  UPDATE private.account_deletion_steps step
  SET status = 'processing', attempt_count = step.attempt_count + 1,
    claimed_at = clock_timestamp(), claim_token = gen_random_uuid(),
    lease_expires_at = clock_timestamp() + interval '5 minutes', failure_code = NULL,
    updated_at = clock_timestamp()
  FROM candidate
  WHERE step.request_id = candidate.request_id AND step.step_name = candidate.step_name
  RETURNING step.request_id, step.step_name, step.attempt_count,
    step.claim_token, step.lease_expires_at;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_account_deletion_step_for_server(
  _request_id UUID, _step_name TEXT, _claim_token UUID, _evidence JSONB
)
RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE _remaining INTEGER; _status TEXT;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF _evidence IS NULL OR _evidence = '{}'::jsonb THEN RAISE EXCEPTION 'deletion_evidence_required'; END IF;
  -- Irreversible executors already lock their step before the request; do not invert that order.
  IF _step_name = 'session_revocation' THEN
    PERFORM 1 FROM public.account_deletion_requests request
    WHERE request.id = _request_id AND request.status NOT IN ('cancelled', 'completed', 'active_system_completed')
    FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;
  END IF;
  UPDATE private.account_deletion_steps step
  SET status = 'completed', completed_at = clock_timestamp(), evidence = _evidence,
    claim_token = NULL, lease_expires_at = NULL, failure_code = NULL, updated_at = clock_timestamp()
  WHERE step.request_id = _request_id AND step.step_name = _step_name
    AND step.status = 'processing' AND step.claim_token = _claim_token
    AND step.lease_expires_at > clock_timestamp();
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;
  SELECT count(*) INTO _remaining FROM private.account_deletion_steps
  WHERE request_id = _request_id AND status <> 'completed';
  UPDATE public.account_deletion_requests request
  SET status = CASE
      WHEN _remaining = 0 THEN 'active_system_completed'
      WHEN _step_name = 'session_revocation'
        AND request.status IN ('blocked_retention', 'ready_for_deletion') THEN request.status
      WHEN _step_name = 'session_revocation'
        AND request.irreversible_started_at IS NULL THEN 'cancellation_window'
      ELSE 'processing'
    END,
    active_system_completed_at = CASE WHEN _remaining = 0 THEN clock_timestamp() ELSE active_system_completed_at END,
    completed_at = CASE WHEN _remaining = 0 THEN clock_timestamp() ELSE completed_at END,
    updated_at = clock_timestamp(), failure_code = NULL
  WHERE request.id = _request_id AND request.status NOT IN ('cancelled', 'completed', 'active_system_completed')
  RETURNING request.status INTO _status;
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;
  RETURN _status;
END;
$$;

CREATE OR REPLACE FUNCTION public.fail_account_deletion_step_for_server(
  _request_id UUID, _step_name TEXT, _claim_token UUID, _failure_code TEXT
)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF char_length(COALESCE(_failure_code, '')) NOT BETWEEN 1 AND 120 THEN RAISE EXCEPTION 'invalid_failure_code'; END IF;
  IF _step_name = 'session_revocation' THEN
    PERFORM 1 FROM public.account_deletion_requests request
    WHERE request.id = _request_id AND request.status NOT IN ('cancelled', 'completed', 'active_system_completed')
    FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;
  END IF;
  UPDATE private.account_deletion_steps step
  SET status = 'failed', failure_code = _failure_code, claim_token = NULL,
    lease_expires_at = NULL, updated_at = clock_timestamp()
  WHERE step.request_id = _request_id AND step.step_name = _step_name
    AND step.status = 'processing' AND step.claim_token = _claim_token
    AND (_step_name <> 'session_revocation' OR step.lease_expires_at > clock_timestamp());
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;

  UPDATE public.account_deletion_requests request
  SET status = CASE
      WHEN _step_name = 'session_revocation' AND _failure_code = 'auth_session_revocation_failed'
        AND request.status = 'cancellation_window' AND request.irreversible_started_at IS NULL
        AND request.cancellation_deadline > clock_timestamp() THEN request.status
      ELSE 'failed'
    END,
    failure_code = _failure_code, updated_at = clock_timestamp()
  WHERE request.id = _request_id AND request.status NOT IN ('cancelled', 'completed', 'active_system_completed');
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.cancel_account_deletion_for_server(
  _request_id UUID,
  _verified_user_id UUID,
  _token_hash TEXT
)
RETURNS TABLE (id UUID, status TEXT, cancelled_at TIMESTAMPTZ)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.account_deletion_requests%ROWTYPE;
  _verification private.account_deletion_cancellation_verifications%ROWTYPE;
  _now TIMESTAMPTZ;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.id = _request_id AND request.user_id = _verified_user_id FOR UPDATE;
  SELECT * INTO _verification
  FROM private.account_deletion_cancellation_verifications verification
  WHERE verification.request_id = _request_id FOR UPDATE;
  _now := clock_timestamp();
  IF NOT FOUND OR _verification.user_id IS DISTINCT FROM _verified_user_id
    OR _verification.token_hash IS DISTINCT FROM _token_hash
    OR _verification.consumed_at IS NOT NULL OR _verification.expires_at <= _now THEN
    RAISE EXCEPTION 'fresh_identity_verification_required';
  END IF;
  IF _request.id IS NULL THEN RAISE EXCEPTION 'deletion_request_not_found'; END IF;
  IF _request.status <> 'cancellation_window'
    OR _request.cancellation_deadline IS NULL OR _request.cancellation_deadline <= _now
    OR _request.irreversible_started_at IS NOT NULL THEN
    RAISE EXCEPTION 'deletion_cancellation_window_closed';
  END IF;

  UPDATE private.account_deletion_cancellation_verifications
  SET consumed_at = _now WHERE request_id = _request_id;
  UPDATE public.account_deletion_requests request
  SET status = 'cancelled', cancelled_at = _now, updated_at = _now
  WHERE request.id = _request_id
  RETURNING request.id, request.status, request.cancelled_at INTO id, status, cancelled_at;
  UPDATE public.profiles profile SET status = 'active', updated_at = _now
  WHERE profile.user_id = _verified_user_id AND profile.status = 'deletion_requested';
  UPDATE private.account_deletion_steps step
  SET status = 'failed', failure_code = 'request_cancelled',
    claim_token = NULL, lease_expires_at = NULL, updated_at = _now
  WHERE step.request_id = _request_id AND step.status <> 'completed';
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_verified_user_id, 'account_deletion_cancelled', 'account_deletion_request', _request_id,
    jsonb_build_object('requires_new_login', true, 'identity_verification', 'supabase_auth_email'));
  RETURN NEXT;
END;
$$;

-- Restore cancellation only for legacy rows whose sole attempted work was the
-- exact provider failure. Do not reset attempts, resurrect old proofs or extend deadlines.
UPDATE public.account_deletion_requests request
SET status = 'cancellation_window', updated_at = clock_timestamp()
WHERE request.status = 'failed' AND request.failure_code = 'auth_session_revocation_failed'
  AND request.verified_at IS NOT NULL AND request.access_blocked_at IS NOT NULL
  AND request.confirmed_at IS NOT NULL AND request.cancellation_deadline IS NOT NULL
  AND LEAST(request.cancellation_deadline, request.confirmed_at + interval '7 days') > clock_timestamp()
  AND request.irreversible_started_at IS NULL AND request.cancelled_at IS NULL
  AND request.completed_at IS NULL AND request.active_system_completed_at IS NULL
  AND EXISTS (
    SELECT 1 FROM private.account_deletion_steps step
    WHERE step.request_id = request.id AND step.step_name = 'session_revocation'
      AND step.status = 'failed' AND step.failure_code = 'auth_session_revocation_failed'
      AND step.attempt_count > 0 AND step.claim_token IS NULL AND step.lease_expires_at IS NULL
  )
  AND NOT EXISTS (
    SELECT 1 FROM private.account_deletion_steps step
    WHERE step.request_id = request.id AND step.step_name <> 'session_revocation'
      AND (step.status <> 'pending' OR step.attempt_count <> 0)
  );
