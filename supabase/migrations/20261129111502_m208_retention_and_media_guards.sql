-- A hold and a deletion step use the same transaction lock. Pinning the Storage row
-- also fences operations already dispatched by a worker. Storage v1.54 removes
-- the metadata row before sending the removal to its object backend.
CREATE TABLE private.deletion_hold_storage_objects (
  hold_id UUID NOT NULL REFERENCES private.deletion_holds(id) ON DELETE CASCADE,
  object_id UUID NOT NULL REFERENCES storage.objects(id) ON DELETE RESTRICT,
  PRIMARY KEY (hold_id, object_id)
);
CREATE INDEX deletion_hold_storage_objects_object_idx ON private.deletion_hold_storage_objects(object_id);
ALTER TABLE private.deletion_hold_storage_objects ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.deletion_hold_storage_objects FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.lock_deletion_hold_subject(_kind TEXT, _subject_id UUID)
RETURNS VOID LANGUAGE sql VOLATILE STRICT SET search_path = pg_catalog, pg_temp AS $$
  SELECT pg_advisory_xact_lock(hashtextextended('deletion-hold/' || _kind || '/' || _subject_id::TEXT, 0));
$$;
REVOKE ALL ON FUNCTION private.lock_deletion_hold_subject(TEXT, UUID) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.deletion_subject_held(_kind TEXT, _subject_id UUID, _step TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM private.lock_deletion_hold_subject(_kind, _subject_id);
  IF _kind = 'conversation' THEN
    RETURN EXISTS (
      SELECT 1 FROM private.deletion_holds h
      WHERE h.subject_kind = _kind AND h.subject_id = _subject_id AND h.released_at IS NULL
    );
  END IF;
  RETURN private.account_deletion_hold_blocks_step(_subject_id, _step);
END;
$$;
REVOKE ALL ON FUNCTION private.deletion_subject_held(TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.pin_held_storage_objects(_hold private.deletion_holds)
RETURNS VOID LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM private.lock_deletion_hold_subject(_hold.subject_kind, _hold.subject_id);
  IF _hold.released_at IS NOT NULL THEN RETURN; END IF;
  -- These account-only categories do not cover personal media. Unknown categories
  -- follow the existing conservative account hold rule.
  IF _hold.subject_kind = 'account' AND _hold.record_type IN
    ('internal_credits_points', 'financial_records', 'safety_reports', 'blocks', 'admin_audit', 'backups')
  THEN RETURN; END IF;

  INSERT INTO private.deletion_hold_storage_objects(hold_id, object_id)
  SELECT _hold.id, object.id
  FROM public.client_media_uploads upload
  CROSS JOIN LATERAL unnest(ARRAY[upload.source_path, upload.preview_path]) path(name)
  JOIN storage.objects object ON object.bucket_id = upload.bucket_id AND object.name = path.name
  WHERE (_hold.subject_kind = 'conversation' AND upload.conversation_id = _hold.subject_id)
     OR (_hold.subject_kind = 'account' AND upload.client_id = _hold.subject_id)
  ORDER BY object.id FOR KEY SHARE OF object
  ON CONFLICT DO NOTHING;

  IF _hold.subject_kind = 'account' THEN
    INSERT INTO private.deletion_hold_storage_objects(hold_id, object_id)
    SELECT _hold.id, object.id FROM storage.objects object
    WHERE object.bucket_id = 'user-avatars' AND object.owner_id = _hold.subject_id::TEXT
    ORDER BY object.id FOR KEY SHARE OF object
    ON CONFLICT DO NOTHING;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.pin_held_storage_objects(private.deletion_holds) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.sync_deletion_hold_storage_objects()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    PERFORM private.lock_deletion_hold_subject(OLD.subject_kind, OLD.subject_id);
    DELETE FROM private.deletion_hold_storage_objects WHERE hold_id = OLD.id;
  END IF;
  PERFORM private.pin_held_storage_objects(NEW);
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.sync_deletion_hold_storage_objects() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER sync_deletion_hold_storage_objects
AFTER INSERT OR UPDATE OF subject_kind, subject_id, record_type, released_at ON private.deletion_holds
FOR EACH ROW EXECUTE FUNCTION private.sync_deletion_hold_storage_objects();

DO $$
DECLARE _hold private.deletion_holds%ROWTYPE;
BEGIN
  FOR _hold IN SELECT * FROM private.deletion_holds WHERE released_at IS NULL ORDER BY id LOOP
    PERFORM private.pin_held_storage_objects(_hold);
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_conversation_deletion_step_for_server(_request_id UUID)
RETURNS TABLE (
  request_id UUID, step_name TEXT, attempt_count INTEGER,
  claim_token UUID, lease_expires_at TIMESTAMPTZ
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _request public.conversation_deletion_requests%ROWTYPE;
  _enabled BOOLEAN := private.setting_bool('conversation_deletion_irreversible_enabled', FALSE);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT * INTO _request FROM public.conversation_deletion_requests WHERE id = _request_id FOR UPDATE;
  IF NOT FOUND OR _request.status IN ('cancelled', 'completed', 'active_system_completed') THEN RETURN; END IF;
  IF NOT _enabled OR private.deletion_subject_held('conversation', _request.conversation_id, 'database_content') THEN
    UPDATE public.conversation_deletion_requests SET status = 'blocked_retention', updated_at = clock_timestamp()
    WHERE id = _request_id AND status IN ('access_blocked', 'ready_for_deletion', 'failed', 'processing');
    RETURN;
  END IF;
  UPDATE public.conversation_deletion_requests
  SET status = 'ready_for_deletion', irreversible_started_at = COALESCE(irreversible_started_at, clock_timestamp()),
    updated_at = clock_timestamp()
  WHERE id = _request_id AND status IN ('access_blocked', 'blocked_retention', 'failed');
  RETURN QUERY
  WITH candidate AS (
    SELECT step.request_id, step.step_name
    FROM private.conversation_deletion_steps step
    JOIN public.conversation_deletion_requests request ON request.id = step.request_id
    WHERE step.request_id = _request_id AND request.irreversible_started_at IS NOT NULL
      AND step.attempt_count < 5
      AND (step.status IN ('pending', 'failed')
        OR (step.status = 'processing' AND step.lease_expires_at <= clock_timestamp()))
      AND NOT EXISTS (
        SELECT 1 FROM private.deletion_retention_policy policy
        WHERE policy.policy_version = request.retention_policy_version
          AND policy.subject_kind = 'conversation' AND policy.blocks_step = step.step_name
          AND policy.decision_status <> 'approved'
      )
      AND NOT EXISTS (
        SELECT 1 FROM private.conversation_deletion_steps predecessor
        WHERE predecessor.request_id = step.request_id
          AND CASE step.step_name WHEN 'storage' THEN predecessor.step_name = 'database_content'
            WHEN 'finalize' THEN predecessor.step_name IN ('database_content', 'storage') ELSE FALSE END
          AND predecessor.status <> 'completed'
      )
    ORDER BY CASE step.step_name WHEN 'database_content' THEN 1 WHEN 'storage' THEN 2 ELSE 3 END
    LIMIT 1 FOR UPDATE OF step SKIP LOCKED
  )
  UPDATE private.conversation_deletion_steps step
  SET status = 'processing', attempt_count = step.attempt_count + 1,
    claimed_at = clock_timestamp(), claim_token = gen_random_uuid(),
    lease_expires_at = clock_timestamp() + interval '5 minutes', failure_code = NULL,
    updated_at = clock_timestamp()
  FROM candidate
  WHERE step.request_id = candidate.request_id AND step.step_name = candidate.step_name
  RETURNING step.request_id, step.step_name, step.attempt_count, step.claim_token, step.lease_expires_at;
END;
$$;

CREATE FUNCTION private.require_deletion_storage_lease(_kind TEXT, _request_id UUID, _claim_token UUID)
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
  IF private.deletion_subject_held(_kind, _subject_id, 'storage') THEN RAISE EXCEPTION 'deletion_subject_held'; END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.require_deletion_storage_lease(TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.list_deletion_storage_objects_for_server(
  _request_kind TEXT,
  _request_id UUID,
  _claim_token UUID
)
RETURNS TABLE (bucket_id TEXT, object_path TEXT)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
BEGIN
  PERFORM private.require_deletion_storage_lease(_request_kind, _request_id, _claim_token);
  RETURN QUERY SELECT object.bucket_id, object.object_path
  FROM private.deletion_storage_objects object
  WHERE object.request_kind = _request_kind AND object.request_id = _request_id
    AND object.status = 'pending'
  ORDER BY object.bucket_id, object.object_path;
END;
$$;

CREATE FUNCTION public.authorize_deletion_storage_object_for_server(
  _request_kind TEXT, _request_id UUID, _claim_token UUID, _bucket_id TEXT, _object_path TEXT
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM private.require_deletion_storage_lease(_request_kind, _request_id, _claim_token);
  IF NOT EXISTS (
    SELECT 1 FROM private.deletion_storage_objects o
    WHERE o.request_kind = _request_kind AND o.request_id = _request_id AND o.status = 'pending'
      AND o.bucket_id = _bucket_id AND o.object_path = _object_path
  ) THEN RAISE EXCEPTION 'deletion_storage_object_not_manifested'; END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.authorize_deletion_storage_object_for_server(TEXT, UUID, UUID, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.authorize_deletion_storage_object_for_server(TEXT, UUID, UUID, TEXT, TEXT)
  TO service_role;

-- Both current notification rows and the original link-only notification format
-- can contain a message excerpt. Preserve notification routing, counts and audit.
CREATE FUNCTION private.redact_deletion_message_copies(_conversation_ids UUID[])
RETURNS VOID LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  UPDATE public.conversations SET last_message_preview = NULL
  WHERE id = ANY(_conversation_ids) AND last_message_preview IS NOT NULL;
  UPDATE public.notifications n SET body = NULL
  WHERE n.type = 'new_message' AND n.body IS NOT NULL AND (
    n.conversation_id = ANY(_conversation_ids)
    OR (n.conversation_id IS NULL AND n.link IN (
      SELECT route.prefix || conversation_id::TEXT
      FROM unnest(_conversation_ids) ids(conversation_id)
      CROSS JOIN (VALUES ('/app/chat/'), ('/operator/chat/')) route(prefix)
    ))
  );
END;
$$;
REVOKE ALL ON FUNCTION private.redact_deletion_message_copies(UUID[]) FROM PUBLIC, anon, authenticated, service_role;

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

  IF private.deletion_subject_held('account', _request.user_id, 'database_content') THEN
    RAISE EXCEPTION 'deletion_subject_held';
  END IF;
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

  IF private.deletion_subject_held('conversation', _request.conversation_id, 'database_content') THEN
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

CREATE OR REPLACE FUNCTION private.can_user_read_conversation(
  _conversation_id UUID,
  _user_id UUID
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT _conversation_id IS NOT NULL AND _user_id IS NOT NULL
    AND private.recovery_business_open()
    AND NOT private.conversation_deletion_blocks_access(_conversation_id)
    AND NOT private.account_deletion_blocks_business_activity(_user_id) AND (
    EXISTS (
      SELECT 1 FROM public.conversations c WHERE c.id = _conversation_id AND c.client_id = _user_id
    ) OR EXISTS (
      SELECT 1 FROM public.user_roles ur WHERE ur.user_id = _user_id AND ur.role = 'admin'
    ) OR EXISTS (
      SELECT 1
      FROM public.conversations c
      JOIN public.character_operator_assignments coa ON coa.character_id = c.character_id
      JOIN public.operators o ON o.id = coa.operator_id
      WHERE c.id = _conversation_id
        AND o.user_id = _user_id
        AND o.is_active = true
        AND o.deleted_at IS NULL
        AND EXISTS (
          SELECT 1 FROM public.user_roles ur
          WHERE ur.user_id = _user_id AND ur.role IN ('operator', 'admin')
        )
    )
  );
$$;

CREATE OR REPLACE FUNCTION public.resolve_message_attachment_media_for_server(
  _actor_user_id UUID,
  _attachment_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _attachment public.message_attachments%ROWTYPE;
  _conversation public.conversations%ROWTYPE;
  _upload public.client_media_uploads%ROWTYPE;
  _asset public.character_media_assets%ROWTYPE;
  _session private.gift_attachment_open_sessions%ROWTYPE;
  _path TEXT;
  _ttl INTEGER;
  _is_staff BOOLEAN;
  _access_expires_at TIMESTAMPTZ;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT attachment.* INTO _attachment FROM public.message_attachments attachment WHERE attachment.id = _attachment_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT conversation.* INTO _conversation
  FROM public.messages message JOIN public.conversations conversation ON conversation.id = message.conversation_id
  WHERE message.id = _attachment.message_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF private.can_user_read_conversation(_conversation.id, _actor_user_id) IS NOT TRUE THEN RETURN NULL; END IF;
  _is_staff := EXISTS (SELECT 1 FROM public.user_roles role WHERE role.user_id = _actor_user_id AND role.role = 'admin')
    OR EXISTS (SELECT 1 FROM public.operators operator
      JOIN public.character_operator_assignments assignment ON assignment.operator_id = operator.id
      WHERE operator.user_id = _actor_user_id AND operator.is_active = TRUE
        AND assignment.character_id = _conversation.character_id);

  IF _attachment.client_upload_id IS NOT NULL THEN
    IF _attachment.access_expires_at IS NULL OR _attachment.access_expires_at <= clock_timestamp()
      OR (_conversation.client_id IS DISTINCT FROM _actor_user_id AND NOT _is_staff) THEN RETURN NULL; END IF;
    SELECT * INTO _upload FROM public.client_media_uploads upload WHERE upload.id = _attachment.client_upload_id;
    IF NOT FOUND OR _upload.status = 'deleted' THEN RETURN NULL; END IF;
    _ttl := LEAST(300, FLOOR(EXTRACT(EPOCH FROM (_attachment.access_expires_at - clock_timestamp())))::INTEGER);
    IF _ttl < 1 THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('bucket', _upload.bucket_id, 'path', COALESCE(_upload.preview_path, _upload.source_path),
      'ttl_seconds', _ttl, 'access_expires_at', _attachment.access_expires_at);
  END IF;

  IF _attachment.required_gift_id IS NOT NULL THEN
    SELECT * INTO _asset FROM public.character_media_assets asset WHERE asset.id = _attachment.media_asset_id;
    IF NOT FOUND OR _asset.ingest_status <> 'ready' OR _asset.status = 'disabled' THEN RETURN NULL; END IF;
    IF _is_staff THEN RETURN jsonb_build_object('bucket', _asset.bucket_id, 'path', _asset.preview_path, 'ttl_seconds', 60); END IF;
    IF _conversation.client_id IS DISTINCT FROM _actor_user_id THEN RETURN NULL; END IF;
    SELECT * INTO _session FROM private.gift_attachment_open_sessions session
    WHERE session.attachment_id = _attachment.id AND session.client_id = _actor_user_id
      AND session.completed_at IS NULL AND session.expires_at > clock_timestamp()
    ORDER BY session.opened_at DESC, session.id DESC LIMIT 1;
    IF NOT FOUND THEN RETURN NULL; END IF;
    _ttl := GREATEST(1, CEIL(EXTRACT(EPOCH FROM (_session.expires_at - clock_timestamp())))::INTEGER);
    RETURN jsonb_build_object('bucket', _asset.bucket_id, 'path', _asset.preview_path,
      'ttl_seconds', _ttl, 'access_expires_at', _session.expires_at);
  END IF;

  IF _attachment.view_mode = 'view_once' AND _attachment.view_policy_version = 'regular_60s_v1' THEN
    SELECT * INTO _asset FROM public.character_media_assets asset WHERE asset.id = _attachment.media_asset_id;
    IF NOT FOUND OR _asset.ingest_status <> 'ready' OR _asset.status = 'disabled' THEN RETURN NULL; END IF;
    IF _is_staff THEN RETURN jsonb_build_object('bucket', _asset.bucket_id, 'path', _asset.preview_path, 'ttl_seconds', 60); END IF;
    _access_expires_at := _attachment.view_once_opened_at + interval '60 seconds';
    IF _conversation.client_id IS DISTINCT FROM _actor_user_id
      OR _attachment.view_once_opened_at IS NULL
      OR _attachment.view_once_completed_at IS NOT NULL
      OR _access_expires_at <= clock_timestamp() THEN RETURN NULL; END IF;
    _ttl := GREATEST(1, CEIL(EXTRACT(EPOCH FROM (_access_expires_at - clock_timestamp())))::INTEGER);
    RETURN jsonb_build_object('bucket', _asset.bucket_id, 'path', _asset.preview_path,
      'ttl_seconds', _ttl, 'access_expires_at', _access_expires_at);
  END IF;

  _path := public.resolve_character_media_preview_path_for_server(_actor_user_id, 'message_attachment', _attachment_id);
  _ttl := public.get_message_attachment_view_url_ttl_for_server(_actor_user_id, _attachment_id);
  IF _path IS NULL OR _ttl IS NULL OR _ttl < 1 THEN RETURN NULL; END IF;

  IF _conversation.client_id = _actor_user_id AND _attachment.view_mode = 'view_once' THEN
    _access_expires_at := _attachment.view_once_opened_at + interval '7 seconds';
    IF _access_expires_at IS NULL OR _access_expires_at <= clock_timestamp() THEN RETURN NULL; END IF;
  ELSIF _conversation.client_id = _actor_user_id AND _attachment.view_mode = 'paid_open' THEN
    SELECT session.expires_at INTO _access_expires_at
    FROM private.message_attachment_open_sessions session
    WHERE session.attachment_id = _attachment.id AND session.client_id = _actor_user_id
      AND session.status = 'opened' AND session.completed_at IS NULL AND session.expires_at > clock_timestamp()
    ORDER BY session.opened_at DESC, session.id DESC LIMIT 1;
    IF NOT FOUND THEN RETURN NULL; END IF;
  END IF;

  RETURN jsonb_strip_nulls(jsonb_build_object('bucket', 'character-media', 'path', _path,
    'ttl_seconds', _ttl, 'access_expires_at', _access_expires_at));
END;
$$;

-- Legacy client reports have updated_at, which also changes when deletion scrubs
-- details. Preserve the last available timestamp for already-closed reports on
-- their first update, and stamp subsequent closure transitions on the server.
ALTER TABLE public.reports ADD COLUMN resolved_at TIMESTAMPTZ;
CREATE FUNCTION private.track_client_report_closure()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.status NOT IN ('resolved', 'dismissed') THEN
    NEW.resolved_at := NULL;
  ELSIF TG_OP = 'UPDATE' AND OLD.status IN ('resolved', 'dismissed') THEN
    NEW.resolved_at := COALESCE(OLD.resolved_at, OLD.updated_at);
  ELSE
    NEW.resolved_at := clock_timestamp();
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.track_client_report_closure() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER track_client_report_closure BEFORE INSERT OR UPDATE ON public.reports
FOR EACH ROW EXECUTE FUNCTION private.track_client_report_closure();

CREATE FUNCTION private.account_safety_report_anchors(_client_id UUID)
RETURNS TABLE (open_count BIGINT, last_closed_at TIMESTAMPTZ)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT count(*) FILTER (WHERE incident.is_open), max(incident.closed_at)
  FROM (
    SELECT r.status IN ('open', 'reviewed') AS is_open,
      CASE WHEN r.status IN ('resolved', 'dismissed') THEN COALESCE(r.resolved_at, r.updated_at) END AS closed_at
    FROM public.reports r WHERE r.reporter_id = _client_id
    UNION ALL
    SELECT r.status IN ('open', 'in_progress'), r.resolved_at
    FROM public.operator_client_reports r WHERE r.client_id = _client_id
  ) incident;
$$;
REVOKE ALL ON FUNCTION private.account_safety_report_anchors(UUID) FROM PUBLIC, anon, authenticated, service_role;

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
  _open_safety BIGINT := 0;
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
    SELECT a.open_count, a.last_closed_at INTO _open_safety, _anchor
    FROM private.account_safety_report_anchors(_request.user_id) a;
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
        OR (
          EXISTS (
            SELECT 1 FROM private.deletion_retention_results result
            WHERE result.request_id = request.id AND result.record_type = 'safety_reports'
              AND result.outcome = 'pending_anchor' AND result.reason_code = 'incident_closure_anchor_missing'
          )
          AND (SELECT a.open_count = 0 FROM private.account_safety_report_anchors(request.user_id) a)
        )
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
