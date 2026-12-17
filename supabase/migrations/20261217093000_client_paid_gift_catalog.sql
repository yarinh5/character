-- Keep prior receipts, staff sends and character-scoped collections intact.
-- Both client RPC overloads converge on the same writer, after replay detection.
DO $migration$
DECLARE
  _catalog text := pg_get_functiondef('public.get_conversation_stickers(uuid)'::regprocedure);
  _send text := pg_get_functiondef('private.send_sticker_message(uuid,uuid,uuid,text,integer)'::regprocedure);
  _filter constant text := 'AND collection.is_active = TRUE';
  _marker constant text := '-- The three-argument Client API can still replay historical purchases and send ordinary stickers.';
BEGIN
  IF array_length(string_to_array(_catalog, _filter), 1) IS DISTINCT FROM 2
    OR array_length(string_to_array(_send, _marker), 1) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'unexpected_sticker_contract';
  END IF;

  EXECUTE replace(_catalog, _filter, _filter || '
    AND (NOT _is_client OR (sticker.is_gift AND sticker.price_credits > 0))');
  EXECUTE replace(_send, _marker, $policy$
  IF _actor_kind = 'client' AND
    (_is_gift_purchase IS NOT TRUE OR COALESCE(_sticker.price_credits, 0) <= 0) THEN
    RAISE EXCEPTION 'sticker_not_available';
  END IF;
  -- A fresh Client purchase always requires the exact displayed price.$policy$);
END;
$migration$;
