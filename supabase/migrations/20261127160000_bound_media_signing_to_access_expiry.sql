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
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'service_role_required'; END IF;
  SELECT attachment.* INTO _attachment FROM public.message_attachments attachment WHERE attachment.id = _attachment_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT conversation.* INTO _conversation
  FROM public.messages message JOIN public.conversations conversation ON conversation.id = message.conversation_id
  WHERE message.id = _attachment.message_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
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

NOTIFY pgrst, 'reload schema';
