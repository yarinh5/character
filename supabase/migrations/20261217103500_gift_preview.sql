-- The clear asset, its preview path and all original signing rules stay separate.
CREATE TABLE private.gift_media_previews (
  media_asset_id uuid PRIMARY KEY REFERENCES public.character_media_assets(id) ON DELETE CASCADE,
  source_sha256 text NOT NULL,
  webp bytea NOT NULL CHECK (
    octet_length(webp) BETWEEN 30 AND 512
    AND substr(webp, 1, 4) = convert_to('RIFF', 'UTF8')
    AND substr(webp, 9, 8) = convert_to('WEBPVP8 ', 'UTF8')
    -- Simple VP8 keyframe dimensions are little-endian at offsets 26 and 28.
    AND get_byte(webp, 26) BETWEEN 1 AND 8 AND get_byte(webp, 27) = 0
    AND get_byte(webp, 28) BETWEEN 1 AND 8 AND get_byte(webp, 29) = 0
  )
);
ALTER TABLE private.gift_media_previews ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.gift_media_previews FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.store_gift_preview_for_server(
  _actor_user_id uuid,
  _asset_id uuid,
  _sha256 text,
  _preview_webp_base64 text
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'service_role_required';
  END IF;

  INSERT INTO private.gift_media_previews (media_asset_id, source_sha256, webp)
  SELECT a.id, a.sha256, decode(_preview_webp_base64, 'base64')
  FROM public.character_media_assets a
  WHERE a.id = _asset_id AND a.sha256 = _sha256 AND a.updated_by_user_id = _actor_user_id
    AND a.bucket_id = 'character-media' AND a.ingest_status = 'ready'
    AND a.status IN ('available', 'restored') AND a.deletion_started_at IS NULL
    AND a.width >= 128 AND a.height >= 128
    AND EXISTS (
      SELECT 1 FROM public.user_roles r WHERE r.user_id = _actor_user_id AND r.role = 'admin'
    )
  ON CONFLICT (media_asset_id) DO NOTHING;
END;
$$;
REVOKE ALL ON FUNCTION public.store_gift_preview_for_server(uuid, uuid, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.store_gift_preview_for_server(uuid, uuid, text, text)
  TO service_role;

CREATE FUNCTION public.get_gift_attachment_preview(_attachment_id uuid)
RETURNS text
LANGUAGE sql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT replace(encode(preview.webp, 'base64'), E'\n', '')
  FROM public.message_attachments attachment
  JOIN public.messages message ON message.id = attachment.message_id
  JOIN public.conversations conversation ON conversation.id = message.conversation_id
  JOIN public.character_media_assets asset ON asset.id = attachment.media_asset_id
  JOIN private.gift_media_previews preview
    ON preview.media_asset_id = asset.id AND preview.source_sha256 = asset.sha256
  JOIN public.character_media_deliveries delivery
    ON delivery.message_attachment_id = attachment.id AND delivery.media_asset_id = asset.id
    AND delivery.conversation_id = conversation.id AND delivery.client_id = conversation.client_id
  JOIN public.get_message_attachment_access(ARRAY[_attachment_id]) entitlement
    ON entitlement.attachment_id = attachment.id
    AND entitlement.required_gift_id = attachment.required_gift_id
  WHERE attachment.id = _attachment_id
    AND conversation.client_id = auth.uid() AND conversation.client_hidden_at IS NULL
    AND private.can_user_read_conversation(conversation.id, auth.uid()) IS TRUE
    AND message.sender_type IN ('operator', 'admin')
    AND attachment.kind = 'image' AND attachment.client_upload_id IS NULL
    AND attachment.access_mode = 'standard' AND attachment.view_mode = 'paid_open'
    AND attachment.required_gift_id IS NOT NULL
    AND entitlement.render_state = 'gift_purchase_required'
    AND asset.bucket_id = 'character-media' AND asset.ingest_status = 'ready'
    AND asset.status IN ('available', 'restored') AND asset.deletion_started_at IS NULL;
$$;
REVOKE ALL ON FUNCTION public.get_gift_attachment_preview(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_gift_attachment_preview(uuid) TO authenticated;
