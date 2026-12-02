-- Correct deletion scope and permit blocked recovery writes only in the signed replay transaction.
CREATE TABLE private.restore_deletion_content_scope (
 backend_pid integer NOT NULL, transaction_id xid8 NOT NULL,
 request_kind text NOT NULL, request_id uuid NOT NULL, step_claim_token uuid NOT NULL,
 PRIMARY KEY (backend_pid, transaction_id, request_kind, request_id)
);
REVOKE ALL ON private.restore_deletion_content_scope FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.require_deletion_content_authority(_kind text, _request_id uuid, _token uuid)
RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF private.recovery_business_open() THEN RETURN; END IF;
 IF NOT EXISTS (SELECT 1 FROM private.restore_deletion_content_scope s
  WHERE s.backend_pid = pg_backend_pid() AND s.transaction_id = pg_current_xact_id()
   AND s.request_kind = _kind AND s.request_id = _request_id AND s.step_claim_token = _token)
 THEN RAISE EXCEPTION 'system_recovery_blocked' USING ERRCODE = '42501'; END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.require_deletion_content_authority(text,uuid,uuid)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.deletion_content_held(_kind text, _subject uuid, _step text)
RETURNS boolean LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE _client uuid; _conversation record;
BEGIN
 IF _kind = 'account' THEN
  IF private.deletion_subject_held('account',_subject,_step) THEN RETURN true; END IF;
  FOR _conversation IN SELECT id FROM public.conversations WHERE client_id=_subject ORDER BY id LOOP
   IF private.deletion_subject_held('conversation',_conversation.id,_step) THEN RETURN true; END IF;
  END LOOP;
  RETURN false;
 ELSIF _kind = 'conversation' THEN
  SELECT client_id INTO _client FROM public.conversations WHERE id=_subject;
  IF _client IS NULL THEN RAISE EXCEPTION 'conversation_not_found'; END IF;
  IF private.deletion_subject_held('account',_client,_step) THEN RETURN true; END IF;
  RETURN private.deletion_subject_held('conversation',_subject,_step);
 END IF;
 RAISE EXCEPTION 'invalid_deletion_request_kind';
END;
$$;
REVOKE ALL ON FUNCTION private.deletion_content_held(text,uuid,text)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.redact_account_delivery_captions(_ids uuid[])
RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 UPDATE public.message_attachments a SET caption=NULL, metadata='{}'::jsonb
 FROM public.messages m WHERE m.id=a.message_id AND m.conversation_id=ANY(_ids)
  AND (a.caption IS NOT NULL OR a.metadata <> '{}'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION private.redact_account_delivery_captions(uuid[])
 FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.require_deletion_storage_lease(_kind TEXT, _request_id UUID, _claim_token UUID)
RETURNS VOID LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE _subject_id UUID;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF _kind = 'account' THEN
    SELECT r.user_id INTO _subject_id
    FROM public.account_deletion_requests r JOIN private.account_deletion_steps s ON s.request_id = r.id
    WHERE r.id = _request_id AND s.step_name = 'storage' AND s.status = 'processing'
      AND s.claim_token = _claim_token AND s.lease_expires_at > clock_timestamp();
  ELSIF _kind = 'conversation' THEN
    SELECT r.conversation_id INTO _subject_id
    FROM public.conversation_deletion_requests r JOIN private.conversation_deletion_steps s ON s.request_id = r.id
    WHERE r.id = _request_id AND s.step_name = 'storage' AND s.status = 'processing'
      AND s.claim_token = _claim_token AND s.lease_expires_at > clock_timestamp();
  ELSE RAISE EXCEPTION 'invalid_deletion_request_kind';
  END IF;
  IF _subject_id IS NULL THEN RAISE EXCEPTION 'deletion_storage_claim_stale'; END IF;
  IF NOT private.recovery_business_open() AND NOT EXISTS (
    SELECT 1 FROM private.restore_recovery_deletion_replay replay
    JOIN private.restore_recovery_control control ON control.current_event_id = replay.event_id
    WHERE replay.request_kind = _kind AND replay.request_id = _request_id
      AND replay.status = 'processing' AND NOT replay.hold
      AND replay.lease_expires_at > clock_timestamp()
      AND control.singleton AND control.access_state = 'blocked'
      AND control.recovery_deletion_replay_enabled
  ) THEN RAISE EXCEPTION 'system_recovery_blocked' USING ERRCODE = '42501'; END IF;
  IF private.deletion_content_held(_kind, _subject_id, 'storage') THEN RAISE EXCEPTION 'deletion_subject_held'; END IF;
END;
$$;

CREATE OR REPLACE VIEW private.completed_deletion_excerpt_repairs WITH (security_invoker = true) AS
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
) OR (scope.kind = 'account' AND EXISTS (
 SELECT 1 FROM public.messages m JOIN public.message_attachments a ON a.message_id=m.id
 WHERE m.conversation_id=c.id AND (a.caption IS NOT NULL OR a.metadata <> '{}'::jsonb)
));
REVOKE ALL ON private.completed_deletion_excerpt_repairs FROM PUBLIC, anon, authenticated, service_role;

-- Visibility must also cover old notification rows while physical repair waits
-- on a hold or an execution switch. Only the historically emitted routes have
-- an unambiguous conversation ID when the foreign key is absent.
CREATE OR REPLACE FUNCTION private.repair_completed_deletion_excerpts(_kind TEXT, _request_id UUID, _signed_replay BOOLEAN)
RETURNS BOOLEAN LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  _scope RECORD;
  _eligible UUID[] := '{}';
  _held BOOLEAN := FALSE;
BEGIN
  IF NOT _signed_replay AND NOT private.recovery_business_open() THEN RETURN FALSE; END IF;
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
      IF _kind = 'account' THEN PERFORM private.redact_account_delivery_captions(_eligible); END IF;
      INSERT INTO public.audit_logs(action, entity_type, entity_id, metadata)
      VALUES ('deletion.excerpts_repaired', _kind || '_deletion_request', _request_id::TEXT,
        jsonb_build_object('conversation_count', cardinality(_eligible)));
    END IF;
  END IF;
  RETURN NOT _held;
END;
$$;
CREATE OR REPLACE FUNCTION public.execute_account_deletion_database_step_for_server(
  _request_id UUID,
  _claim_token UUID
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, storage, pg_temp
AS $$
DECLARE
  _request public.account_deletion_requests%ROWTYPE;
  _messages INTEGER := 0;
  _notes INTEGER := 0;
  _customer_entries INTEGER := 0;
  _now TIMESTAMPTZ := clock_timestamp();
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  PERFORM 1 FROM private.account_deletion_steps step
  WHERE step.request_id = _request_id AND step.step_name = 'database_content'
    AND step.status = 'processing' AND step.claim_token = _claim_token
    AND step.lease_expires_at > _now FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_step_claim_stale'; END IF;
  SELECT * INTO _request FROM public.account_deletion_requests request
  WHERE request.id = _request_id AND request.irreversible_started_at IS NOT NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deletion_request_not_irreversible'; END IF;

  PERFORM private.require_deletion_content_authority('account',_request_id,_claim_token);
  IF private.deletion_content_held('account', _request.user_id, 'database_content') THEN
    RAISE EXCEPTION 'deletion_subject_held';
  END IF;
  PERFORM private.redact_account_delivery_captions(ARRAY(
   SELECT c.id FROM public.conversations c WHERE c.client_id=_request.user_id
  ));
  PERFORM private.redact_deletion_message_copies(ARRAY(
    SELECT c.id FROM public.conversations c WHERE c.client_id = _request.user_id
  ));

  INSERT INTO private.deletion_storage_objects (
    request_kind, request_id, bucket_id, object_path, ownership_source
  )
  SELECT 'account', _request_id, object.bucket_id, object.name, 'storage_owner'
  FROM storage.objects object
  WHERE object.bucket_id = 'user-avatars' AND object.owner_id = _request.user_id::TEXT
  ON CONFLICT DO NOTHING;
  INSERT INTO private.deletion_storage_objects (
    request_kind, request_id, bucket_id, object_path, ownership_source
  )
  SELECT 'account', _request_id, upload.bucket_id, path.object_path, 'client_media_upload'
  FROM public.client_media_uploads upload
  CROSS JOIN LATERAL unnest(ARRAY[upload.source_path, upload.preview_path]) path(object_path)
  WHERE upload.client_id = _request.user_id AND path.object_path IS NOT NULL
  ON CONFLICT DO NOTHING;

  UPDATE public.messages message
  SET content = '[deleted]', sender_id = CASE
      WHEN message.sender_type = 'client'::public.sender_type THEN NULL ELSE message.sender_id END
  FROM public.conversations conversation
  WHERE conversation.id = message.conversation_id AND conversation.client_id = _request.user_id
    AND (message.content <> '[deleted]' OR (
      message.sender_type = 'client'::public.sender_type AND message.sender_id IS NOT NULL));
  GET DIAGNOSTICS _messages = ROW_COUNT;
  UPDATE public.internal_notes note SET note = '[deleted]'
  FROM public.conversations conversation
  WHERE conversation.id = note.conversation_id AND conversation.client_id = _request.user_id
    AND note.note <> '[deleted]';
  GET DIAGNOSTICS _notes = ROW_COUNT;
  UPDATE public.customer_info_entries entry
  SET content = '[deleted]', metadata = '{}'::JSONB, updated_at = _now
  WHERE entry.client_id = _request.user_id
    AND (entry.content <> '[deleted]' OR entry.metadata <> '{}'::JSONB);
  GET DIAGNOSTICS _customer_entries = ROW_COUNT;

  UPDATE public.profiles
  SET display_name = 'לקוח שנמחק', email = NULL, avatar_url = NULL,
      status = 'archived', deleted_at = COALESCE(deleted_at, _now),
      pii_archived_at = COALESCE(pii_archived_at, _now), pii_archived_by = NULL,
      pii_archive_reason = 'account deletion request', updated_at = _now
  WHERE user_id = _request.user_id;
  UPDATE public.client_profiles
  SET age = NULL, gender = NULL, interests = ARRAY[]::TEXT[],
      conversation_preferences = NULL, first_name = NULL, last_name = NULL,
      date_of_birth = NULL, computed_age = NULL, city_id = NULL, bio = NULL,
      relationship_status = NULL, smoking_status = NULL, preferred_min_age = NULL,
      preferred_max_age = NULL, preferred_distance_km = NULL,
      content_preferences = '[]'::JSONB, character_preferences = '[]'::JSONB,
      profile_image_url = NULL, profile_image_urls = ARRAY[]::TEXT[], updated_at = _now
  WHERE user_id = _request.user_id;
  DELETE FROM public.client_character_preferences WHERE client_id = _request.user_id;
  DELETE FROM public.client_discovery_cycles WHERE client_id = _request.user_id;
  DELETE FROM public.conversation_read_states WHERE user_id = _request.user_id;
  DELETE FROM public.user_active_conversations WHERE user_id = _request.user_id;
  DELETE FROM public.notifications WHERE user_id = _request.user_id;
  DELETE FROM public.notification_settings WHERE user_id = _request.user_id;

  RETURN jsonb_build_object(
    'operation', 'database_content_minimized', 'messages_redacted', _messages,
    'notes_redacted', _notes, 'customer_entries_redacted', _customer_entries,
    'storage_objects_manifested', (
      SELECT count(*) FROM private.deletion_storage_objects object
      WHERE object.request_kind = 'account' AND object.request_id = _request_id
    )
  );
END;
$$;
CREATE OR REPLACE FUNCTION public.execute_conversation_deletion_database_step_for_server(
  _request_id UUID,
  _claim_token UUID
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.conversation_deletion_requests%ROWTYPE;
  _messages INTEGER := 0;
  _notes INTEGER := 0;
  _customer_entries INTEGER := 0;
  _now TIMESTAMPTZ := clock_timestamp();
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  PERFORM 1 FROM private.conversation_deletion_steps step
  WHERE step.request_id = _request_id AND step.step_name = 'database_content'
    AND step.status = 'processing' AND step.claim_token = _claim_token
    AND step.lease_expires_at > _now FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_deletion_step_claim_stale'; END IF;
  SELECT * INTO _request FROM public.conversation_deletion_requests request
  WHERE request.id = _request_id AND request.irreversible_started_at IS NOT NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_deletion_not_irreversible'; END IF;

  PERFORM private.require_deletion_content_authority('conversation',_request_id,_claim_token);
  IF private.deletion_content_held('conversation', _request.conversation_id, 'database_content') THEN
    RAISE EXCEPTION 'deletion_subject_held';
  END IF;
  PERFORM private.redact_deletion_message_copies(ARRAY[_request.conversation_id]);

  INSERT INTO private.deletion_storage_objects (
    request_kind, request_id, bucket_id, object_path, ownership_source
  )
  SELECT 'conversation', _request_id, upload.bucket_id, path.object_path, 'client_media_upload'
  FROM public.client_media_uploads upload
  CROSS JOIN LATERAL unnest(ARRAY[upload.source_path, upload.preview_path]) path(object_path)
  WHERE upload.conversation_id = _request.conversation_id AND path.object_path IS NOT NULL
  ON CONFLICT DO NOTHING;

  UPDATE public.messages SET content = '[deleted]',
    sender_id = CASE WHEN sender_type = 'client'::public.sender_type THEN NULL ELSE sender_id END
  WHERE conversation_id = _request.conversation_id
    AND (content <> '[deleted]' OR (sender_type = 'client'::public.sender_type AND sender_id IS NOT NULL));
  GET DIAGNOSTICS _messages = ROW_COUNT;
  UPDATE public.message_attachments attachment
  SET caption = NULL, metadata = '{}'::JSONB
  FROM public.messages message
  WHERE message.id = attachment.message_id AND message.conversation_id = _request.conversation_id;
  UPDATE public.internal_notes SET note = '[deleted]'
  WHERE conversation_id = _request.conversation_id AND note <> '[deleted]';
  GET DIAGNOSTICS _notes = ROW_COUNT;
  UPDATE public.customer_info_entries
  SET content = '[deleted]', metadata = '{}'::JSONB, updated_at = _now
  WHERE conversation_id = _request.conversation_id
    AND (content <> '[deleted]' OR metadata <> '{}'::JSONB);
  GET DIAGNOSTICS _customer_entries = ROW_COUNT;

  RETURN jsonb_build_object(
    'operation', 'conversation_content_minimized', 'messages_redacted', _messages,
    'notes_redacted', _notes, 'customer_entries_redacted', _customer_entries,
    'storage_objects_manifested', (
      SELECT count(*) FROM private.deletion_storage_objects object
      WHERE object.request_kind = 'conversation' AND object.request_id = _request_id
    )
  );
END;
$$;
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
    RETURN QUERY SELECT s.* FROM private.claim_account_deletion_step_for_server(_request_id) s;
  ELSE
    RETURN QUERY SELECT s.* FROM private.claim_conversation_deletion_step_for_server(_request_id) s;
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
    INSERT INTO private.restore_deletion_content_scope
      (backend_pid, transaction_id, request_kind, request_id, step_claim_token)
    VALUES (pg_backend_pid(), pg_current_xact_id(), 'account', _request_id, _step_claim_token);
    _result := public.execute_account_deletion_database_step_for_server(_request_id, _step_claim_token);
    DELETE FROM private.restore_deletion_content_scope
    WHERE backend_pid=pg_backend_pid() AND transaction_id=pg_current_xact_id()
      AND request_kind='account' AND request_id=_request_id;
    RETURN _result;
  ELSIF _step_name = 'database_content' AND _request_kind = 'conversation' THEN
    INSERT INTO private.restore_deletion_content_scope
      (backend_pid, transaction_id, request_kind, request_id, step_claim_token)
    VALUES (pg_backend_pid(), pg_current_xact_id(), 'conversation', _request_id, _step_claim_token);
    _result := public.execute_conversation_deletion_database_step_for_server(_request_id, _step_claim_token);
    DELETE FROM private.restore_deletion_content_scope
    WHERE backend_pid=pg_backend_pid() AND transaction_id=pg_current_xact_id()
      AND request_kind='conversation' AND request_id=_request_id;
    RETURN _result;
  END IF;
  RAISE EXCEPTION 'invalid_deletion_step';
END;
$$;

CREATE FUNCTION public.assert_ordinary_deletion_open_for_server()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  PERFORM private.ensure_recovery_business_open();
END;
$$;
REVOKE ALL ON FUNCTION public.assert_ordinary_deletion_open_for_server()
 FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assert_ordinary_deletion_open_for_server() TO service_role;

-- Limit only after filtering out conversations with no eligible worker.
CREATE OR REPLACE FUNCTION private.allocate_new_conversations(
  _max_assignments integer DEFAULT 50,
  _fresh_operator_id uuid DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _heartbeat_stale_minutes integer := GREATEST(private.setting_int('operator_heartbeat_stale_minutes', 5), 1);
  _work_item public.conversation_work_items%ROWTYPE;
  _conversation public.conversations%ROWTYPE;
  _operator_id uuid;
  _cycle_id uuid;
  _allocated integer := 0;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();

  IF _max_assignments IS NULL OR _max_assignments < 1 OR _max_assignments > 500 THEN
    RAISE EXCEPTION 'invalid_allocation_limit';
  END IF;

  FOR _work_item IN
    SELECT work_item.*
    FROM public.conversation_work_items work_item
    JOIN public.conversations conversation ON conversation.id = work_item.conversation_id
    JOIN public.profiles profile ON profile.user_id = work_item.client_id
    JOIN public.characters character ON character.id = work_item.character_id
    WHERE work_item.status = 'new'
      AND conversation.status <> 'closed'::public.conversation_status
      AND conversation.assigned_operator_id IS NULL
      AND conversation.needs_handling IS TRUE
      AND conversation.pending_since IS NOT NULL
      AND conversation.inactivity_expires_at IS NOT NULL
      AND profile.status = 'active'
      AND profile.deleted_at IS NULL
      AND profile.pii_archived_at IS NULL
      AND character.is_active IS TRUE
      AND NOT EXISTS (
        SELECT 1 FROM public.conversation_handling_cycles cycle
        WHERE cycle.conversation_id = work_item.conversation_id AND cycle.ended_at IS NULL
      )
      AND EXISTS (
        SELECT 1
        FROM public.operators candidate
        JOIN public.character_operator_assignments eligible_assignment
          ON eligible_assignment.operator_id = candidate.id
         AND eligible_assignment.character_id = work_item.character_id
        WHERE candidate.is_active IS TRUE
          AND candidate.deleted_at IS NULL
          AND candidate.availability_status = 'available'::public.availability_status
          AND (
            candidate.id = _fresh_operator_id
            OR (
              candidate.presence_status = 'online'
              AND candidate.last_seen_at >= clock_timestamp() - make_interval(mins => _heartbeat_stale_minutes)
            )
          )
          AND NOT EXISTS (
            SELECT 1 FROM public.operator_client_blocks blocked
            WHERE blocked.operator_id = candidate.id
              AND blocked.client_id = work_item.client_id
          )
          AND (
            SELECT count(*) FROM public.conversation_handling_cycles active_cycle
            WHERE active_cycle.operator_id = candidate.id AND active_cycle.ended_at IS NULL
          ) < 5
      )
    ORDER BY conversation.pending_since ASC, work_item.id ASC
    FOR UPDATE OF conversation SKIP LOCKED
    LIMIT _max_assignments
  LOOP
    SELECT * INTO _conversation
    FROM public.conversations conversation
    WHERE conversation.id = _work_item.conversation_id
    FOR UPDATE;

    SELECT * INTO _work_item
    FROM public.conversation_work_items work_item
    WHERE work_item.id = _work_item.id
    FOR UPDATE;

    IF _work_item.status <> 'new'
       OR _conversation.needs_handling IS NOT TRUE
       OR _conversation.assigned_operator_id IS NOT NULL
       OR _conversation.status = 'closed'::public.conversation_status THEN
      CONTINUE;
    END IF;

    _operator_id := NULL;
    SELECT operator.id INTO _operator_id
    FROM public.operators operator
    JOIN public.character_operator_assignments assignment
      ON assignment.operator_id = operator.id
     AND assignment.character_id = _work_item.character_id
    WHERE operator.is_active IS TRUE
      AND operator.deleted_at IS NULL
      AND operator.availability_status = 'available'::public.availability_status
      AND (
        operator.id = _fresh_operator_id
        OR (
          operator.presence_status = 'online'
          AND operator.last_seen_at >= clock_timestamp() - make_interval(mins => _heartbeat_stale_minutes)
        )
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.operator_client_blocks block
        WHERE block.operator_id = operator.id AND block.client_id = _work_item.client_id
      )
      AND (
        SELECT count(*) FROM public.conversation_handling_cycles active_cycle
        WHERE active_cycle.operator_id = operator.id AND active_cycle.ended_at IS NULL
      ) < 5
    ORDER BY
      (
        SELECT count(*) FROM public.conversation_handling_cycles active_cycle
        WHERE active_cycle.operator_id = operator.id AND active_cycle.ended_at IS NULL
      ) ASC,
      (
        SELECT max(previous_cycle.started_at) FROM public.conversation_handling_cycles previous_cycle
        WHERE previous_cycle.operator_id = operator.id
      ) ASC NULLS FIRST,
      operator.id ASC
    FOR UPDATE OF operator SKIP LOCKED
    LIMIT 1;

    IF _operator_id IS NULL THEN
      CONTINUE;
    END IF;

    -- The ranking count can predate another allocator's commit. Count again
    -- in a new statement while holding the operator row lock.
    IF (
      SELECT count(*) FROM public.conversation_handling_cycles active_cycle
      WHERE active_cycle.operator_id = _operator_id AND active_cycle.ended_at IS NULL
    ) >= 5 THEN
      CONTINUE;
    END IF;

    UPDATE public.conversations
    SET assigned_operator_id = _operator_id,
        late_claim_expires_at = private.late_claim_deadline(
          inactivity_expires_at, late_claim_expires_at, clock_timestamp()
        ),
        updated_at = clock_timestamp()
    WHERE id = _work_item.conversation_id
      AND assigned_operator_id IS NULL;

    IF NOT FOUND THEN
      CONTINUE;
    END IF;

    UPDATE public.conversation_work_items
    SET status = 'assigned',
        responsible_operator_id = _operator_id,
        assigned_at = clock_timestamp(),
        updated_at = clock_timestamp()
    WHERE id = _work_item.id
      AND status = 'new';

    IF NOT FOUND THEN
      RAISE EXCEPTION 'conversation_claim_state_inconsistent';
    END IF;

    INSERT INTO public.conversation_handling_cycles (
      conversation_id, work_item_id, operator_id, started_at
    ) VALUES (
      _work_item.conversation_id, _work_item.id, _operator_id, clock_timestamp()
    ) RETURNING id INTO _cycle_id;

    INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (
      NULL,
      'conversation.auto_assigned',
      'conversation',
      _work_item.conversation_id::text,
      jsonb_build_object(
        'operator_id', _operator_id,
        'cycle_id', _cycle_id,
        'capacity_limit', 5,
        'pending_since', _conversation.pending_since
      )
    );

    _allocated := _allocated + 1;
  END LOOP;

  RETURN _allocated;
END;
$$;

-- An Auth change spans provider and database transactions. Keep one durable
-- operation and one audit intent across a retry of the same requested change.
CREATE TABLE private.admin_identity_change_operations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_user_id uuid NOT NULL REFERENCES auth.users(id),
  target_user_id uuid NOT NULL REFERENCES auth.users(id),
  desired_email text NOT NULL,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'completed')),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  completed_at timestamptz
);
CREATE UNIQUE INDEX admin_identity_change_one_pending_per_target
  ON private.admin_identity_change_operations (target_user_id) WHERE status = 'pending';
REVOKE ALL ON private.admin_identity_change_operations FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.begin_admin_identity_change_for_server(
  _actor uuid, _target uuid, _desired_email text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private AS $$
DECLARE _existing private.admin_identity_change_operations%ROWTYPE; _id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _actor AND role = 'admin') THEN
    RAISE EXCEPTION 'admin_required';
  END IF;
  IF EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _target AND role = 'admin') THEN
    RAISE EXCEPTION 'admin_identity_change_requires_separate_process';
  END IF;
  IF _desired_email IS NULL OR _desired_email !~* '^[^@[:space:]]+@[^@[:space:]]+$' THEN
    RAISE EXCEPTION 'invalid_identity_email';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('admin-identity:' || _target::text, 0));
  SELECT * INTO _existing FROM private.admin_identity_change_operations
    WHERE target_user_id = _target AND status = 'pending' FOR UPDATE;
  IF FOUND THEN
    IF _existing.actor_user_id IS DISTINCT FROM _actor
       OR _existing.desired_email IS DISTINCT FROM lower(_desired_email) THEN
      RAISE EXCEPTION 'identity_change_reconciliation_required';
    END IF;
    RETURN _existing.id;
  END IF;
  INSERT INTO private.admin_identity_change_operations
    (actor_user_id, target_user_id, desired_email)
  VALUES (_actor, _target, lower(_desired_email)) RETURNING id INTO _id;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, 'user.email_changed.requested', 'user', _target::text,
    jsonb_build_object('operation_id', _id, 'desired_email', lower(_desired_email)));
  RETURN _id;
END;
$$;
REVOKE ALL ON FUNCTION public.begin_admin_identity_change_for_server(uuid,uuid,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.begin_admin_identity_change_for_server(uuid,uuid,text)
  TO service_role;

CREATE FUNCTION public.complete_admin_identity_change_for_server(
  _actor uuid, _operation_id uuid
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private AS $$
DECLARE _operation private.admin_identity_change_operations%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _operation FROM private.admin_identity_change_operations
    WHERE id = _operation_id FOR UPDATE;
  IF NOT FOUND OR _operation.actor_user_id IS DISTINCT FROM _actor THEN
    RAISE EXCEPTION 'identity_change_operation_not_found';
  END IF;
  IF _operation.status = 'completed' THEN RETURN true; END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users
    WHERE id = _operation.target_user_id AND lower(email) = _operation.desired_email) OR
    NOT EXISTS (SELECT 1 FROM public.profiles
    WHERE user_id = _operation.target_user_id AND lower(email) = _operation.desired_email) THEN
    RAISE EXCEPTION 'identity_change_not_reconciled';
  END IF;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, 'user.email_changed', 'user', _operation.target_user_id::text,
    jsonb_build_object('operation_id', _operation.id, 'desired_email', _operation.desired_email));
  UPDATE private.admin_identity_change_operations
    SET status = 'completed', completed_at = clock_timestamp() WHERE id = _operation.id;
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.complete_admin_identity_change_for_server(uuid,uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_admin_identity_change_for_server(uuid,uuid)
  TO service_role;

-- A message's insertion sequence, not its client-visible timestamp, defines
-- whether it arrived after the last read marker.
CREATE OR REPLACE FUNCTION public.mark_conversation_read(_conversation_id uuid, _as text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE _user_id uuid := auth.uid(); _latest_id uuid; _latest_at timestamptz; _can_read boolean := false;
BEGIN
  IF _user_id IS NULL THEN RETURN; END IF;
  IF _as = 'client' THEN
    _can_read := public.is_conversation_client(_conversation_id);
  ELSIF _as IN ('operator', 'admin') THEN
    _can_read := public.is_conversation_operator(_conversation_id) OR public.is_admin();
  END IF;
  IF NOT _can_read THEN RETURN; END IF;
  SELECT id, created_at INTO _latest_id, _latest_at FROM public.messages
   WHERE conversation_id = _conversation_id
   ORDER BY handling_sequence DESC NULLS LAST, created_at DESC, id DESC LIMIT 1;
  INSERT INTO public.conversation_read_states
    (conversation_id, user_id, last_read_message_id, last_read_at)
  VALUES (_conversation_id, _user_id, _latest_id, COALESCE(_latest_at, clock_timestamp()))
  ON CONFLICT (conversation_id, user_id) DO UPDATE SET
    last_read_message_id = EXCLUDED.last_read_message_id,
    last_read_at = GREATEST(public.conversation_read_states.last_read_at, EXCLUDED.last_read_at);
  IF _as = 'client' THEN
    UPDATE public.conversations SET client_unread_count = 0 WHERE id = _conversation_id;
    UPDATE public.messages SET is_read = true WHERE conversation_id = _conversation_id
      AND sender_type <> 'client'::public.sender_type;
  ELSE
    UPDATE public.messages SET is_read = true WHERE conversation_id = _conversation_id
      AND sender_type = 'client'::public.sender_type;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_conversation_unread_counts(_conversation_ids uuid[])
RETURNS TABLE (conversation_id uuid, unread_count integer, last_read_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  WITH requested AS (
    SELECT DISTINCT unnest(coalesce(_conversation_ids, ARRAY[]::uuid[])) AS conversation_id
  ), allowed AS (
    SELECT r.conversation_id,
      CASE WHEN public.is_conversation_client(r.conversation_id) THEN 'client'
           WHEN public.is_conversation_operator(r.conversation_id) OR public.is_admin()
             THEN 'operator' ELSE NULL END AS viewer_side
    FROM requested r
  ), readable AS (
    SELECT a.conversation_id, a.viewer_side, crs.last_read_at,
      marker.handling_sequence AS last_read_sequence
    FROM allowed a
    LEFT JOIN public.conversation_read_states crs
      ON crs.conversation_id = a.conversation_id AND crs.user_id = auth.uid()
    LEFT JOIN public.messages marker ON marker.id = crs.last_read_message_id
    WHERE a.viewer_side IS NOT NULL
  )
  SELECT r.conversation_id, count(m.id)::integer, r.last_read_at
  FROM readable r
  LEFT JOIN public.messages m ON m.conversation_id = r.conversation_id
    AND (CASE WHEN r.last_read_sequence IS NOT NULL AND m.handling_sequence IS NOT NULL
      THEN m.handling_sequence > r.last_read_sequence
      ELSE m.created_at > coalesce(r.last_read_at, '-infinity'::timestamptz) END)
    AND ((r.viewer_side = 'client' AND m.sender_type <> 'client'::public.sender_type)
      OR (r.viewer_side = 'operator' AND m.sender_type = 'client'::public.sender_type))
  GROUP BY r.conversation_id, r.last_read_at;
$$;

CREATE OR REPLACE FUNCTION public.get_conversation_read_summary(_conversation_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE _client uuid; _client_at timestamptz; _operator_at timestamptz;
  _client_sequence bigint; _operator_sequence bigint;
  _latest_client_at timestamptz; _latest_operator_at timestamptz;
  _latest_client_sequence bigint; _latest_operator_sequence bigint;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF NOT (public.is_conversation_client(_conversation_id)
    OR public.is_conversation_operator(_conversation_id) OR public.is_admin()) THEN
    RAISE EXCEPTION 'not_allowed'; END IF;
  SELECT client_id INTO _client FROM public.conversations WHERE id = _conversation_id;
  SELECT crs.last_read_at, marker.handling_sequence INTO _client_at, _client_sequence
    FROM public.conversation_read_states crs
    LEFT JOIN public.messages marker ON marker.id = crs.last_read_message_id
    WHERE crs.conversation_id = _conversation_id AND crs.user_id = _client;
  SELECT max(crs.last_read_at), max(marker.handling_sequence)
    INTO _operator_at, _operator_sequence
    FROM public.conversation_read_states crs
    LEFT JOIN public.messages marker ON marker.id = crs.last_read_message_id
    WHERE crs.conversation_id = _conversation_id AND crs.user_id <> _client;
  SELECT max(created_at), max(handling_sequence)
    INTO _latest_client_at, _latest_client_sequence FROM public.messages
    WHERE conversation_id = _conversation_id AND sender_type = 'client'::public.sender_type;
  SELECT max(created_at), max(handling_sequence)
    INTO _latest_operator_at, _latest_operator_sequence FROM public.messages
    WHERE conversation_id = _conversation_id AND sender_type <> 'client'::public.sender_type;
  RETURN jsonb_build_object(
    'client_last_read_at', _client_at, 'operator_last_read_at', _operator_at,
    'client_has_seen_latest_operator_message',
      CASE WHEN _latest_operator_sequence IS NOT NULL AND _client_sequence IS NOT NULL
        THEN _client_sequence >= _latest_operator_sequence
        ELSE _latest_operator_at IS NOT NULL AND _client_at IS NOT NULL
          AND _client_at >= _latest_operator_at END,
    'operator_has_seen_latest_client_message',
      CASE WHEN _latest_client_sequence IS NOT NULL AND _operator_sequence IS NOT NULL
        THEN _operator_sequence >= _latest_client_sequence
        ELSE _latest_client_at IS NOT NULL AND _operator_at IS NOT NULL
          AND _operator_at >= _latest_client_at END);
END;
$$;

-- The UI confirms only a message it has received. A newer server message
-- arriving between page load and this call remains unread.
CREATE FUNCTION public.mark_conversation_read(
  _conversation_id uuid, _as text, _through_message_id uuid
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE _user uuid := auth.uid(); _through_seq bigint; _through_at timestamptz;
  _current_id uuid; _current_seq bigint; _current_at timestamptz; _allowed boolean := false;
BEGIN
  IF _user IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF _as = 'client' THEN _allowed := public.is_conversation_client(_conversation_id);
  ELSIF _as IN ('operator','admin') THEN
    _allowed := public.is_conversation_operator(_conversation_id) OR public.is_admin();
  END IF;
  IF NOT _allowed THEN RAISE EXCEPTION 'conversation_read_forbidden'; END IF;
  SELECT handling_sequence, created_at INTO _through_seq, _through_at
    FROM public.messages WHERE id = _through_message_id AND conversation_id = _conversation_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'read_marker_not_in_conversation'; END IF;
  INSERT INTO public.conversation_read_states(conversation_id,user_id,last_read_at)
    VALUES (_conversation_id,_user,'-infinity'::timestamptz) ON CONFLICT DO NOTHING;
  SELECT last_read_message_id INTO _current_id FROM public.conversation_read_states
    WHERE conversation_id = _conversation_id AND user_id = _user FOR UPDATE;
  SELECT handling_sequence, created_at INTO _current_seq, _current_at
    FROM public.messages WHERE id = _current_id;
  IF (_through_seq IS NOT NULL AND _current_seq IS NOT NULL AND _current_seq >= _through_seq)
    OR (_through_seq IS NULL AND _current_seq IS NULL AND _current_id IS NOT NULL
      AND (_current_at,_current_id) >= (_through_at,_through_message_id)) THEN RETURN; END IF;
  UPDATE public.conversation_read_states SET last_read_message_id = _through_message_id,
    last_read_at = greatest(last_read_at,_through_at)
    WHERE conversation_id = _conversation_id AND user_id = _user;
  IF _as = 'client' THEN
    UPDATE public.messages SET is_read = true WHERE conversation_id = _conversation_id
      AND sender_type <> 'client'::public.sender_type
      AND ((_through_seq IS NOT NULL AND handling_sequence <= _through_seq)
        OR (handling_sequence IS NULL AND (created_at,id) <= (_through_at,_through_message_id)));
    UPDATE public.conversations SET client_unread_count = (
      SELECT count(*) FROM public.messages WHERE conversation_id = _conversation_id
        AND sender_type <> 'client'::public.sender_type AND is_read IS FALSE
    ) WHERE id = _conversation_id;
  ELSE
    UPDATE public.messages SET is_read = true WHERE conversation_id = _conversation_id
      AND sender_type = 'client'::public.sender_type
      AND ((_through_seq IS NOT NULL AND handling_sequence <= _through_seq)
        OR (handling_sequence IS NULL AND (created_at,id) <= (_through_at,_through_message_id)));
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.mark_conversation_read(uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.mark_conversation_read(uuid,text,uuid) TO authenticated;

-- Each browser view owns a lease. The existing aggregate rows continue to
-- serve notification suppression and the authorized presence projection.
CREATE TABLE private.active_conversation_views (
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  view_id uuid NOT NULL,
  expires_at timestamptz NOT NULL,
  PRIMARY KEY (conversation_id,user_id,view_id)
);
CREATE INDEX active_conversation_views_expiry_idx ON private.active_conversation_views(expires_at);
REVOKE ALL ON private.active_conversation_views FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.touch_active_conversation(_conversation_id uuid,_role text,_view_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog,public,private AS $$
BEGIN
  IF auth.uid() IS NULL OR _view_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF private.can_user_read_conversation(_conversation_id,auth.uid()) IS NOT TRUE THEN
    RAISE EXCEPTION 'conversation_read_forbidden'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'active-view:' || _conversation_id::text || ':' || auth.uid()::text,0));
  INSERT INTO private.active_conversation_views(conversation_id,user_id,view_id,expires_at)
    VALUES (_conversation_id,auth.uid(),_view_id,clock_timestamp()+interval '45 seconds')
    ON CONFLICT (conversation_id,user_id,view_id) DO UPDATE SET expires_at=excluded.expires_at;
  PERFORM public.touch_active_conversation(_conversation_id,_role);
END;
$$;
REVOKE ALL ON FUNCTION public.touch_active_conversation(uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.touch_active_conversation(uuid,text,uuid) TO authenticated;

CREATE FUNCTION public.leave_active_conversation(_conversation_id uuid,_view_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog,public,private AS $$
DECLARE _latest timestamptz;
BEGIN
  IF auth.uid() IS NULL OR _view_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'active-view:' || _conversation_id::text || ':' || auth.uid()::text,0));
  DELETE FROM private.active_conversation_views
    WHERE conversation_id=_conversation_id AND user_id=auth.uid() AND view_id=_view_id;
  SELECT max(expires_at) INTO _latest FROM private.active_conversation_views
    WHERE conversation_id=_conversation_id AND user_id=auth.uid()
      AND expires_at > clock_timestamp();
  IF _latest IS NULL THEN
    DELETE FROM public.user_active_conversations
      WHERE conversation_id=_conversation_id AND user_id=auth.uid();
  ELSE
    UPDATE public.user_active_conversations SET expires_at=_latest,
      last_seen_at=clock_timestamp()
      WHERE conversation_id=_conversation_id AND user_id=auth.uid();
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.leave_active_conversation(uuid,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.leave_active_conversation(uuid,uuid) TO authenticated;

CREATE TABLE private.conversation_presence_views (
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  view_id uuid NOT NULL,
  is_typing boolean NOT NULL,
  expires_at timestamptz NOT NULL,
  PRIMARY KEY (conversation_id,user_id,view_id)
);
CREATE INDEX conversation_presence_views_expiry_idx
  ON private.conversation_presence_views(expires_at);
REVOKE ALL ON private.conversation_presence_views FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.set_conversation_presence(
  _conversation_id uuid,_role text,_display_name text,_active boolean,_typing boolean,_view_id uuid
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog,public,private AS $$
DECLARE _trusted_role text; _trusted_name text; _latest timestamptz; _any_typing boolean;
BEGIN
  IF auth.uid() IS NULL OR _view_id IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'presence-view:' || _conversation_id::text || ':' || auth.uid()::text,0));
  IF _active IS TRUE THEN
    IF private.can_user_read_conversation(_conversation_id,auth.uid()) IS NOT TRUE THEN
      RAISE EXCEPTION 'conversation_read_forbidden'; END IF;
    SELECT trusted_role,trusted_display_name INTO _trusted_role,_trusted_name
      FROM private.resolve_conversation_presence_identity(_conversation_id,auth.uid());
    IF _role IS DISTINCT FROM _trusted_role THEN RAISE EXCEPTION 'presence_identity_mismatch'; END IF;
    INSERT INTO private.conversation_presence_views
      (conversation_id,user_id,view_id,is_typing,expires_at)
    VALUES (_conversation_id,auth.uid(),_view_id,_typing,clock_timestamp()+interval '45 seconds')
    ON CONFLICT (conversation_id,user_id,view_id) DO UPDATE SET
      is_typing=excluded.is_typing,expires_at=excluded.expires_at;
  ELSE
    DELETE FROM private.conversation_presence_views
      WHERE conversation_id=_conversation_id AND user_id=auth.uid() AND view_id=_view_id;
  END IF;
  SELECT max(expires_at),bool_or(is_typing) INTO _latest,_any_typing
    FROM private.conversation_presence_views
    WHERE conversation_id=_conversation_id AND user_id=auth.uid()
      AND expires_at > clock_timestamp();
  IF _latest IS NULL THEN
    DELETE FROM public.conversation_presence_states
      WHERE conversation_id=_conversation_id AND user_id=auth.uid();
  ELSE
    IF _trusted_role IS NULL THEN
      SELECT role,display_name INTO _trusted_role,_trusted_name
        FROM public.conversation_presence_states
        WHERE conversation_id=_conversation_id AND user_id=auth.uid();
      IF _trusted_role IS NULL THEN
        SELECT trusted_role,trusted_display_name INTO _trusted_role,_trusted_name
          FROM private.resolve_conversation_presence_identity(_conversation_id,auth.uid());
      END IF;
    END IF;
    INSERT INTO public.conversation_presence_states
      (conversation_id,user_id,role,display_name,active_in_conversation,is_typing,last_seen_at,expires_at)
    VALUES (_conversation_id,auth.uid(),_trusted_role,_trusted_name,true,
      coalesce(_any_typing,false),clock_timestamp(),_latest)
    ON CONFLICT (conversation_id,user_id) DO UPDATE SET
      role=excluded.role,display_name=excluded.display_name,
      active_in_conversation=true,is_typing=excluded.is_typing,
      last_seen_at=excluded.last_seen_at,expires_at=excluded.expires_at;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.set_conversation_presence(uuid,text,text,boolean,boolean,uuid)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.set_conversation_presence(uuid,text,text,boolean,boolean,uuid)
  TO authenticated;


-- Promotion requires a live client and no confirmed deletion request.
CREATE OR REPLACE FUNCTION public.admin_save_operator_configuration(
  _user_id uuid,
  _operation text,
  _full_name text,
  _is_active boolean,
  _availability_status public.availability_status,
  _character_ids uuid[] DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  _actor uuid := auth.uid();
  _operator public.operators%ROWTYPE;
  _roles public.app_role[];
  _action text;
BEGIN
  IF _actor IS NULL OR public.is_admin() IS NOT TRUE THEN RAISE EXCEPTION 'admin_required'; END IF;
  PERFORM private.ensure_recovery_business_open();
  PERFORM private.acquire_handling_writer_barrier();
  IF _operation IS NULL OR _operation NOT IN ('create', 'promote', 'update')
    OR _full_name IS NULL OR char_length(btrim(_full_name)) NOT BETWEEN 1 AND 120
    OR _is_active IS NULL OR _availability_status IS NULL THEN
    RAISE EXCEPTION 'invalid_operator_configuration';
  END IF;
  IF cardinality(_character_ids) > 50 OR array_position(_character_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_operator_assignments';
  END IF;
  PERFORM 1 FROM public.profiles
  WHERE user_id = _user_id AND deleted_at IS NULL AND pii_archived_at IS NULL
    AND (_operation = 'update' OR status = 'active') FOR UPDATE;
  IF _operation IN ('create', 'promote') AND EXISTS (
    SELECT 1 FROM public.account_deletion_requests request
    WHERE request.user_id = _user_id AND request.confirmed_at IS NOT NULL
      AND request.cancelled_at IS NULL
  ) THEN RAISE EXCEPTION 'confirmed_deletion_cannot_be_promoted'; END IF;
  IF NOT FOUND THEN RAISE EXCEPTION 'active_target_profile_required'; END IF;
  -- Assignment/role revocation triggers lock the affected chats. Acquire those
  -- rows before the operator row, matching the claim and transfer lock order.
  PERFORM 1 FROM public.conversations c
  JOIN public.character_operator_assignments a ON a.character_id = c.character_id
  JOIN public.operators op ON op.id = a.operator_id
  WHERE op.user_id = _user_id AND (
    _operation <> 'update' OR op.is_active IS DISTINCT FROM _is_active
    OR (_character_ids IS NOT NULL AND NOT (a.character_id = ANY(_character_ids))))
  ORDER BY c.id FOR UPDATE OF c;
  SELECT array_agg(role) INTO _roles FROM public.user_roles WHERE user_id = _user_id;
  IF _operation IN ('create', 'promote') THEN
    IF _roles IS DISTINCT FROM ARRAY['client'::public.app_role] THEN
      RAISE EXCEPTION 'client_role_required';
    END IF;
    PERFORM public.admin_set_user_role(_user_id, 'operator');
    UPDATE public.profiles SET display_name = btrim(_full_name) WHERE user_id = _user_id;
  END IF;

  SELECT * INTO STRICT _operator FROM public.operators WHERE user_id = _user_id FOR UPDATE;
  IF _operator.deleted_at IS NOT NULL THEN RAISE EXCEPTION 'archived_operator_update_forbidden'; END IF;
  IF _operation = 'update' AND NOT COALESCE(_roles && ARRAY['operator','admin']::public.app_role[], false) THEN
    RAISE EXCEPTION 'operator_role_required';
  END IF;
  IF NOT _is_active AND (_actor = _user_id OR 'admin'::public.app_role = ANY(_roles)) THEN
    RAISE EXCEPTION 'cannot_disable_admin_operator';
  END IF;
  UPDATE public.operators
  SET full_name = btrim(_full_name), is_active = _is_active,
      availability_status = CASE WHEN _is_active THEN _availability_status ELSE 'offline' END
  WHERE id = _operator.id;
  IF _character_ids IS NOT NULL THEN
    DELETE FROM public.character_operator_assignments
    WHERE operator_id = _operator.id AND NOT (character_id = ANY(_character_ids));
    INSERT INTO public.character_operator_assignments (operator_id, character_id)
    SELECT _operator.id, wanted.id FROM (SELECT DISTINCT unnest(_character_ids) AS id) AS wanted
    ON CONFLICT (character_id, operator_id) DO NOTHING;
  END IF;
  _action := CASE _operation WHEN 'create' THEN 'operator.created'
    WHEN 'promote' THEN 'user.promoted_to_operator' ELSE 'operator.updated' END;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, _action, CASE WHEN _operation = 'promote' THEN 'user' ELSE 'operator' END,
    CASE WHEN _operation = 'promote' THEN _user_id::text ELSE _operator.id::text END,
    jsonb_build_object('user_id', _user_id, 'operator_id', _operator.id,
      'is_active', _is_active, 'availability_status', CASE WHEN _is_active THEN _availability_status ELSE 'offline' END,
      'assignments_replaced', _character_ids IS NOT NULL,
      'character_count', (SELECT count(*) FROM public.character_operator_assignments WHERE operator_id = _operator.id)));
  RETURN _operator.id;
END;
$$;

CREATE TABLE private.admin_operator_provisioning_operations (
  id uuid PRIMARY KEY,
  actor_user_id uuid NOT NULL REFERENCES auth.users(id),
  email text NOT NULL,
  full_name text NOT NULL,
  is_active boolean NOT NULL,
  character_ids uuid[] NOT NULL,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','completed')),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  completed_at timestamptz
);
CREATE UNIQUE INDEX admin_operator_provisioning_one_pending_email
  ON private.admin_operator_provisioning_operations(email) WHERE status='pending';
REVOKE ALL ON private.admin_operator_provisioning_operations
  FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.begin_operator_provisioning_for_server(
  _operation_id uuid,_actor uuid,_email text,_full_name text,_is_active boolean,_character_ids uuid[]
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,private AS $$
DECLARE _existing private.admin_operator_provisioning_operations%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id=_actor AND role='admin') THEN
    RAISE EXCEPTION 'admin_required'; END IF;
  IF _operation_id IS NULL OR _email IS NULL OR _full_name IS NULL OR _is_active IS NULL
    OR _character_ids IS NULL OR cardinality(_character_ids)>50 THEN
    RAISE EXCEPTION 'invalid_provisioning_request'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('operator-provision:'||lower(_email),0));
  SELECT * INTO _existing FROM private.admin_operator_provisioning_operations
    WHERE id=_operation_id FOR UPDATE;
  IF FOUND THEN
    IF _existing.actor_user_id IS DISTINCT FROM _actor OR _existing.email IS DISTINCT FROM lower(_email)
      OR _existing.full_name IS DISTINCT FROM _full_name OR _existing.is_active IS DISTINCT FROM _is_active
      OR _existing.character_ids IS DISTINCT FROM _character_ids THEN
      RAISE EXCEPTION 'operator_provisioning_payload_conflict'; END IF;
    RETURN true;
  END IF;
  IF EXISTS (SELECT 1 FROM private.admin_operator_provisioning_operations
    WHERE email=lower(_email) AND status='pending') THEN
    RAISE EXCEPTION 'operator_provisioning_reconciliation_required'; END IF;
  INSERT INTO private.admin_operator_provisioning_operations
    (id,actor_user_id,email,full_name,is_active,character_ids)
    VALUES (_operation_id,_actor,lower(_email),_full_name,_is_active,_character_ids);
  INSERT INTO public.audit_logs(actor_user_id,action,entity_type,entity_id,metadata)
    VALUES (_actor,'operator.auth_provisioned.requested','user',NULL,
      jsonb_build_object('operation_id',_operation_id,'email',lower(_email)));
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.begin_operator_provisioning_for_server(uuid,uuid,text,text,boolean,uuid[])
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.begin_operator_provisioning_for_server(uuid,uuid,text,text,boolean,uuid[])
  TO service_role;

CREATE FUNCTION public.find_operator_provisioned_auth_for_server(_operation_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,private AS $$
DECLARE _operation private.admin_operator_provisioning_operations%ROWTYPE; _user uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _operation FROM private.admin_operator_provisioning_operations
    WHERE id=_operation_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'provisioning_operation_not_found'; END IF;
  SELECT id INTO _user FROM auth.users WHERE lower(email)=_operation.email
    AND raw_app_meta_data->>'provisioning_operation_id'=_operation_id::text
    AND deleted_at IS NULL;
  RETURN _user;
END;
$$;
REVOKE ALL ON FUNCTION public.find_operator_provisioned_auth_for_server(uuid)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.find_operator_provisioned_auth_for_server(uuid) TO service_role;

CREATE FUNCTION public.finish_operator_provisioning(_operation_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,private AS $$
DECLARE _operation private.admin_operator_provisioning_operations%ROWTYPE;
  _user uuid; _operator uuid;
BEGIN
  IF auth.uid() IS NULL OR public.is_admin() IS NOT TRUE THEN RAISE EXCEPTION 'admin_required'; END IF;
  SELECT * INTO _operation FROM private.admin_operator_provisioning_operations
    WHERE id=_operation_id FOR UPDATE;
  IF NOT FOUND OR _operation.actor_user_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'provisioning_operation_not_found'; END IF;
  SELECT id INTO _user FROM auth.users WHERE lower(email)=_operation.email
    AND raw_app_meta_data->>'provisioning_operation_id'=_operation_id::text
    AND deleted_at IS NULL;
  IF _user IS NULL THEN RAISE EXCEPTION 'provisioned_auth_user_not_found'; END IF;
  IF _operation.status='completed' THEN
    SELECT id INTO _operator FROM public.operators WHERE user_id=_user;
    IF _operator IS NULL THEN RAISE EXCEPTION 'operator_configuration_not_found'; END IF;
    RETURN _operator;
  END IF;
  _operator := public.admin_save_operator_configuration(
    _user,'create',_operation.full_name,_operation.is_active,
    CASE WHEN _operation.is_active THEN 'available' ELSE 'offline' END::public.availability_status,
    _operation.character_ids);
  UPDATE private.admin_operator_provisioning_operations
    SET status='completed',completed_at=clock_timestamp() WHERE id=_operation_id;
  INSERT INTO public.audit_logs(actor_user_id,action,entity_type,entity_id,metadata)
    VALUES (auth.uid(),'operator.auth_provisioned','user',_user::text,
      jsonb_build_object('operation_id',_operation_id,'operator_id',_operator));
  RETURN _operator;
END;
$$;
REVOKE ALL ON FUNCTION public.finish_operator_provisioning(uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.finish_operator_provisioning(uuid) TO authenticated;
