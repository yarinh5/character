-- Staff account handling stays out of the client self-service workflow.
CREATE FUNCTION private.assert_client_account_deletion_subject(_user_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles profile WHERE profile.user_id = _user_id
  ) OR NOT EXISTS (
    SELECT 1 FROM public.user_roles role WHERE role.user_id = _user_id AND role.role = 'client'
  ) OR EXISTS (
    SELECT 1 FROM public.user_roles role WHERE role.user_id = _user_id AND role.role IN ('operator', 'admin')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'client_account_deletion_required';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.assert_client_account_deletion_subject(UUID)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.request_account_deletion(_idempotency_key UUID)
RETURNS TABLE (id UUID, status TEXT, requested_at TIMESTAMPTZ)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _user UUID := auth.uid();
  _request public.account_deletion_requests%ROWTYPE;
BEGIN
  IF _user IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF _idempotency_key IS NULL THEN RAISE EXCEPTION 'idempotency_key_required'; END IF;

  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.user_id = _user
    AND request.status NOT IN ('cancelled', 'completed')
  ORDER BY request.requested_at DESC LIMIT 1 FOR UPDATE;

  PERFORM private.assert_client_account_deletion_subject(_user);
  IF _request.id IS NULL THEN
    INSERT INTO public.account_deletion_requests (user_id, idempotency_key)
    VALUES (_user, _idempotency_key)
    ON CONFLICT (user_id, idempotency_key) DO NOTHING
    RETURNING * INTO _request;
  END IF;
  IF _request.id IS NULL THEN
    SELECT * INTO _request FROM public.account_deletion_requests request
    WHERE request.user_id = _user AND request.idempotency_key = _idempotency_key;
  END IF;
  id := _request.id; status := _request.status; requested_at := _request.requested_at;
  RETURN NEXT;
END;
$$;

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

  -- Serialize confirmation with role assignment. A new request does not take this lock:
  -- cancellation takes the request lock before the profile lock.
  PERFORM 1 FROM public.profiles profile WHERE profile.user_id = _request.user_id FOR UPDATE;
  PERFORM private.assert_client_account_deletion_subject(_request.user_id);
  _now := clock_timestamp();
  IF _verification.expires_at <= _now THEN
    RAISE EXCEPTION 'deletion_verification_invalid_or_expired';
  END IF;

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
