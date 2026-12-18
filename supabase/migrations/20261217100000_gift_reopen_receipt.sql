-- A second tab may still display the purchase button after the first tab opened
-- the photo. Bind its key to the existing receipt, even if it retries much later.
DO $migration$
DECLARE
  _writer text := pg_get_functiondef('public.purchase_attachment_gift(uuid,uuid,uuid)'::regprocedure);
  _lock constant text := 'ORDER BY purchase.created_at DESC, purchase.id DESC LIMIT 1 FOR UPDATE;';
BEGIN
  IF array_length(string_to_array(_writer, _lock), 1) IS DISTINCT FROM 2
    OR strpos(_writer, 'WHERE attachment.id = _attachment_id FOR UPDATE;') = 0 THEN
    RAISE EXCEPTION 'unexpected_attachment_purchase_contract';
  END IF;

  -- Keep attachment -> conversation -> purchase lock order. Use a new statement
  -- snapshot in case an unconsumed purchase was opened while waiting on its lock.
  EXECUTE replace(_writer, _lock, _lock || $active$
    IF NOT FOUND THEN
      SELECT p.* INTO _purchase
      FROM private.gift_attachment_open_sessions s
      JOIN public.gift_attachment_purchases p ON p.id = s.purchase_id
      WHERE s.client_id = _client_id AND s.attachment_id = _attachment_id
        AND p.client_id = _client_id AND p.attachment_id = _attachment_id
        AND p.status = 'opened' AND s.completed_at IS NULL AND s.expires_at > clock_timestamp()
      ORDER BY s.opened_at DESC, s.id DESC LIMIT 1 FOR UPDATE OF p;
    END IF;$active$);
END;
$migration$;
