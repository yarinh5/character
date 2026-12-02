-- Some completed M208 database steps omitted message excerpts. Identify actual
-- residual content from the recorded irreversible stage. The view is also a
-- read-only inventory for retries once a disabled workflow or hold is released.
CREATE VIEW private.completed_deletion_excerpt_repairs WITH (security_invoker = true) AS
SELECT scope.kind, scope.request_id, c.id AS conversation_id, c.client_id
FROM (
  SELECT 'conversation'::TEXT AS kind, r.id AS request_id, r.conversation_id
  FROM public.conversation_deletion_requests r
  JOIN private.conversation_deletion_steps s ON s.request_id = r.id
  WHERE r.irreversible_started_at IS NOT NULL AND r.status <> 'cancelled'
    AND s.step_name = 'database_content' AND s.status = 'completed'
    AND s.evidence->>'operation' = 'conversation_content_minimized'
  UNION ALL
  SELECT 'account', r.id, conversation.id
  FROM public.account_deletion_requests r
  JOIN private.account_deletion_steps s ON s.request_id = r.id
  JOIN public.conversations conversation ON conversation.client_id = r.user_id
  WHERE r.irreversible_started_at IS NOT NULL AND r.status <> 'cancelled'
    AND s.step_name = 'database_content' AND s.status = 'completed'
    AND s.evidence->>'operation' = 'database_content_minimized'
) scope
JOIN public.conversations c ON c.id = scope.conversation_id
WHERE c.last_message_preview IS NOT NULL OR EXISTS (
  SELECT 1 FROM public.notifications n
  WHERE n.type = 'new_message' AND n.body IS NOT NULL AND (
    n.conversation_id = c.id OR (n.conversation_id IS NULL
      AND n.link IN ('/app/chat/' || c.id::TEXT, '/operator/chat/' || c.id::TEXT))
  )
);
REVOKE ALL ON private.completed_deletion_excerpt_repairs FROM PUBLIC, anon, authenticated, service_role;

-- Visibility must also cover old notification rows while physical repair waits
-- on a hold or an execution switch. Only the historically emitted routes have
-- an unambiguous conversation ID when the foreign key is absent.
CREATE FUNCTION private.notification_message_excerpt_visible(_conversation_id UUID, _link TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE _id UUID := _conversation_id;
BEGIN
  IF _id IS NULL THEN
    _id := substring(_link FROM '^/(?:app|operator)/chat/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$')::UUID;
  END IF;
  RETURN _id IS NULL OR (
    NOT private.conversation_deletion_blocks_access(_id) AND NOT EXISTS (
      SELECT 1 FROM public.conversations c
      JOIN public.account_deletion_requests r ON r.user_id = c.client_id
      JOIN private.account_deletion_steps s ON s.request_id = r.id
      WHERE c.id = _id AND r.irreversible_started_at IS NOT NULL AND r.status <> 'cancelled'
        AND s.step_name = 'database_content' AND s.status = 'completed'
    )
  );
END;
$$;
REVOKE ALL ON FUNCTION private.notification_message_excerpt_visible(UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.notification_message_excerpt_visible(UUID, TEXT) TO authenticated;
CREATE POLICY "Hide excerpts from deleted conversations" ON public.notifications
AS RESTRICTIVE FOR SELECT TO authenticated USING (
  type <> 'new_message' OR body IS NULL OR private.notification_message_excerpt_visible(conversation_id, link)
);

CREATE FUNCTION private.repair_completed_deletion_excerpts(_kind TEXT, _request_id UUID, _signed_replay BOOLEAN)
RETURNS BOOLEAN LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  _scope RECORD;
  _eligible UUID[] := '{}';
  _held BOOLEAN := FALSE;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM private.completed_deletion_excerpt_repairs v
    WHERE v.kind = _kind AND v.request_id = _request_id) THEN RETURN TRUE; END IF;
  IF NOT private.setting_bool(_kind || '_deletion_irreversible_enabled', FALSE)
    OR (NOT _signed_replay AND NOT private.recovery_business_open()) THEN RETURN FALSE; END IF;

  IF _kind = 'account' THEN
    PERFORM 1 FROM public.account_deletion_requests WHERE id = _request_id FOR UPDATE;
  ELSE
    PERFORM 1 FROM public.conversation_deletion_requests WHERE id = _request_id FOR UPDATE;
  END IF;
  FOR _scope IN SELECT v.client_id, v.conversation_id FROM private.completed_deletion_excerpt_repairs v
    WHERE v.kind = _kind AND v.request_id = _request_id ORDER BY v.client_id, v.conversation_id
  LOOP
    IF private.deletion_subject_held('account', _scope.client_id, 'database_content')
      OR private.deletion_subject_held('conversation', _scope.conversation_id, 'database_content') THEN
      _held := TRUE;
    ELSE
      _eligible := array_append(_eligible, _scope.conversation_id);
    END IF;
  END LOOP;
  IF cardinality(_eligible) > 0 THEN
    SELECT array_agg(v.conversation_id) INTO _eligible FROM private.completed_deletion_excerpt_repairs v
    WHERE v.kind = _kind AND v.request_id = _request_id AND v.conversation_id = ANY(_eligible);
    IF cardinality(_eligible) > 0 THEN
      PERFORM private.redact_deletion_message_copies(_eligible);
      INSERT INTO public.audit_logs(action, entity_type, entity_id, metadata)
      VALUES ('deletion.excerpts_repaired', _kind || '_deletion_request', _request_id::TEXT,
        jsonb_build_object('conversation_count', cardinality(_eligible)));
    END IF;
  END IF;
  RETURN NOT _held;
END;
$$;
REVOKE ALL ON FUNCTION private.repair_completed_deletion_excerpts(TEXT, UUID, BOOLEAN)
  FROM PUBLIC, anon, authenticated, service_role;

-- The ordinary claim is the request-keyed retry entry point even for completed
-- jobs. The original completion ledger and its signed hashes stay intact.
ALTER FUNCTION public.claim_conversation_deletion_step_for_server(UUID) SET SCHEMA private;
ALTER FUNCTION public.claim_account_deletion_step_for_server(UUID) SET SCHEMA private;
REVOKE ALL ON FUNCTION private.claim_conversation_deletion_step_for_server(UUID),
  private.claim_account_deletion_step_for_server(UUID) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.claim_conversation_deletion_step_for_server(_request_id UUID)
RETURNS TABLE (request_id UUID, step_name TEXT, attempt_count INTEGER, claim_token UUID, lease_expires_at TIMESTAMPTZ)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF private.repair_completed_deletion_excerpts('conversation', _request_id, FALSE) THEN
    RETURN QUERY SELECT s.* FROM private.claim_conversation_deletion_step_for_server(_request_id) s;
  END IF;
END;
$$;
CREATE FUNCTION public.claim_account_deletion_step_for_server(_request_id UUID)
RETURNS TABLE (request_id UUID, step_name TEXT, attempt_count INTEGER, claim_token UUID, lease_expires_at TIMESTAMPTZ)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF private.repair_completed_deletion_excerpts('account', _request_id, FALSE) THEN
    RETURN QUERY SELECT s.* FROM private.claim_account_deletion_step_for_server(_request_id) s;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.claim_conversation_deletion_step_for_server(UUID),
  public.claim_account_deletion_step_for_server(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_conversation_deletion_step_for_server(UUID),
  public.claim_account_deletion_step_for_server(UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.claim_restore_deletion_workflow_step_for_server(
  _event_id UUID, _event_version INTEGER, _request_kind TEXT,
  _request_id UUID, _replay_claim_token UUID
)
RETURNS TABLE (request_id UUID, step_name TEXT, attempt_count INTEGER, claim_token UUID, lease_expires_at TIMESTAMPTZ)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM private.require_restore_deletion_workflow_claim(
    _event_id, _event_version, _request_kind, _request_id, _replay_claim_token
  );
  IF NOT private.repair_completed_deletion_excerpts(_request_kind, _request_id, TRUE) THEN
    RAISE EXCEPTION 'recovery_deletion_excerpt_repair_blocked';
  END IF;
  IF _request_kind = 'account' THEN
    RETURN QUERY SELECT s.* FROM public.claim_account_deletion_step_for_server(_request_id) s;
  ELSE
    RETURN QUERY SELECT s.* FROM public.claim_conversation_deletion_step_for_server(_request_id) s;
  END IF;
END;
$$;

DO $$
DECLARE _request RECORD;
BEGIN
  IF private.recovery_business_open() AND (
    private.setting_bool('conversation_deletion_irreversible_enabled', FALSE)
    OR private.setting_bool('account_deletion_irreversible_enabled', FALSE)
  ) THEN
    FOR _request IN SELECT DISTINCT v.kind, v.request_id FROM private.completed_deletion_excerpt_repairs v
      ORDER BY v.kind, v.request_id
    LOOP
      PERFORM private.repair_completed_deletion_excerpts(_request.kind, _request.request_id, FALSE);
    END LOOP;
  END IF;
END;
$$;
