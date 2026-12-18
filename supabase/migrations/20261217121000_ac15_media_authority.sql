-- Forward correction for the 15-answer acceptance review.
-- Keep the original function signatures, privileges, legacy policies and TTLs.
DO $authority$
DECLARE
  _delivery text := pg_get_functiondef(
    'private.record_character_media_delivery(public.character_media_reservations,public.message_attachments,uuid)'::regprocedure
  );
  _signer text := pg_get_functiondef(
    'public.resolve_message_attachment_media_for_server(uuid,uuid)'::regprocedure
  );
  _delivery_anchor text := '  INSERT INTO public.character_media_deliveries (';
  _signer_anchor text := '    SELECT * INTO _session FROM private.gift_attachment_open_sessions session';
  _gift_result_anchor text := $result$'access_expires_at', _session.expires_at$result$;
BEGIN
  IF cardinality(string_to_array(_delivery, _delivery_anchor)) <> 2
     OR cardinality(string_to_array(_signer, _signer_anchor)) <> 2
     OR cardinality(string_to_array(_signer, _gift_result_anchor)) <> 2 THEN
    RAISE EXCEPTION 'unexpected_media_authority_definition';
  END IF;

  -- Both send writers hold the asset lock used by assignment changes. Only new
  -- sends reach this point; a rejected delivery rolls back its message too.
  EXECUTE replace(_delivery, _delivery_anchor, $guard$  IF NOT EXISTS (
    SELECT 1 FROM public.character_media_assets asset
    WHERE asset.id = _reservation.media_asset_id
      AND (asset.is_global OR EXISTS (
        SELECT 1 FROM public.character_media_asset_characters assignment
        WHERE assignment.media_asset_id = asset.id
          AND assignment.character_id = _conversation.character_id
      ))
  ) THEN RAISE EXCEPTION 'media_asset_not_found'; END IF;
$guard$ || _delivery_anchor);

  -- The staff return precedes this client-only session result.
  _signer := replace(_signer, _gift_result_anchor, _gift_result_anchor || $result$, 'gift_session', TRUE$result$);

  -- Only the client gift branch reaches this lookup. A session proves timing,
  -- not continuing business access. Match first-open denials without exposing why.
  EXECUTE replace(_signer, _signer_anchor, $guard$    IF _conversation.status = 'closed'::public.conversation_status
      OR _conversation.client_hidden_at IS NOT NULL THEN RETURN NULL; END IF;
    BEGIN
      PERFORM private.ensure_gift_media_access(_actor_user_id, _conversation.id, _attachment.media_asset_id);
    EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
      RETURN NULL;
    END;
$guard$ || _signer_anchor);
END;
$authority$;
