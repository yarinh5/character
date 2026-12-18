-- A catalog collection remains the storage owner; it is not a restriction on
-- a paid Gift. Preserve the previous scope for every other kind of media.
DO $catalog$
DECLARE
  _fn regprocedure;
  _sql text;
  _marker text;
  _gift text;
BEGIN
  FOR _fn, _marker, _gift IN SELECT * FROM (VALUES
    ('public.get_conversation_stickers(uuid)'::regprocedure, 'collection.character_id IS NULL', 'sticker'),
    ('public.get_conversation_gifts(uuid)'::regprocedure, 'collection.character_id IS NULL', 'sticker'),
    ('private.send_operator_gift_media_message(uuid,uuid,text)'::regprocedure, 'collection.character_id IS NULL', 'sticker'),
    ('private.send_sticker_message(uuid,uuid,uuid,text,integer)'::regprocedure, 'collection.character_id IS NULL', 'sticker'),
    ('public.resolve_conversation_sticker_object_path_before_wp01_5(uuid,uuid,uuid)'::regprocedure, 'sc.character_id IS NULL', 's')
  ) AS entries(fn, marker, gift)
  LOOP
    _sql := pg_get_functiondef(_fn);
    IF strpos(_sql, 'AND (' || _marker || ' OR ') = 0 THEN
      RAISE EXCEPTION 'unknown_gift_scope: %', _fn;
    END IF;
    EXECUTE replace(_sql, _marker, _marker || format(' OR (%1$I.is_gift AND %1$I.price_credits > 0)', _gift));
  END LOOP;
END;
$catalog$;

-- Preserve historical attribution fields, but do not create a new exclusive
-- seller. Each actual allocation is the single source for history and alerts.
DROP TRIGGER capture_gift_sale_operator ON private.gift_reward_events;
CREATE TRIGGER capture_gift_sale_operator
  BEFORE UPDATE OF sale_operator_id, purchase_id, sticker_send_attempt_id, created_at
  ON private.gift_reward_events FOR EACH ROW EXECUTE FUNCTION private.capture_gift_sale_operator();

CREATE INDEX gift_allocations_operator_time_idx
  ON private.gift_reward_allocations (operator_id, created_at DESC);

CREATE VIEW private.operator_gift_receipts AS
SELECT a.operator_id, a.created_at, a.amount, a.point_transaction_id,
  ms.sticker_id, ms.sticker_name_snapshot, -tx.amount AS credits,
  CASE WHEN buyer.status = 'active' AND buyer.deleted_at IS NULL
    AND buyer.pii_archived_at IS NULL
    AND NOT private.account_deletion_blocks_business_activity(buyer.user_id)
    AND NOT private.conversation_deletion_blocks_access(coalesce(p.conversation_id, s.conversation_id))
    AND buyer.display_name !~* '(@|https?://|www[.]|[[:digit:]]([[:space:]().+-]*[[:digit:]]){6})'
    THEN nullif(btrim(buyer.display_name), '') END AS customer_name
FROM private.gift_reward_allocations a
JOIN private.gift_reward_events e ON e.id = a.gift_reward_event_id
LEFT JOIN public.gift_attachment_purchases p ON p.id = e.purchase_id
LEFT JOIN private.sticker_send_attempts s ON s.id = e.sticker_send_attempt_id
JOIN public.credit_transactions tx ON tx.id = coalesce(p.charged_transaction_id, s.charged_transaction_id)
  AND tx.user_id = coalesce(p.client_id, s.actor_user_id)
  AND tx.message_id = coalesce(p.gift_message_id, s.message_id)
  AND tx.type = 'sticker_spend' AND tx.amount < 0
JOIN public.message_stickers ms ON ms.message_id = tx.message_id
  AND ms.sticker_id = coalesce(p.gift_id, s.sticker_id)
LEFT JOIN public.profiles buyer ON buyer.user_id = tx.user_id;
REVOKE ALL ON private.operator_gift_receipts FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.assert_gift_history_reader(_operator_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM private.ensure_recovery_business_open();
  IF auth.uid() IS NULL OR _operator_id IS NULL OR private.current_actor_can_read_chat() IS NOT TRUE
    OR NOT EXISTS (
      SELECT FROM public.profiles p WHERE p.user_id = auth.uid()
        AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
    )
    OR (public.is_admin() IS NOT TRUE AND (public.is_operator() IS NOT TRUE OR NOT EXISTS (
      SELECT FROM public.operators o WHERE o.id = _operator_id AND o.user_id = auth.uid()
        AND o.is_active AND o.deleted_at IS NULL
    )))
  THEN RAISE EXCEPTION 'gift_sales_access_denied' USING ERRCODE = '42501'; END IF;
  PERFORM private.assert_operator_work_window();
END;
$$;
REVOKE ALL ON FUNCTION private.assert_gift_history_reader(uuid) FROM PUBLIC, anon, authenticated, service_role;

DROP FUNCTION public.get_operator_gift_sales(uuid, date);
CREATE FUNCTION public.get_operator_gift_sales(_operator_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM private.assert_gift_history_reader(_operator_id);
  RETURN (
    WITH by_type AS (
      SELECT sticker_id,
        (array_agg(sticker_name_snapshot ORDER BY created_at DESC, point_transaction_id DESC))[1] AS gift_name,
        count(*) AS quantity, sum(credits) AS value_credits,
        jsonb_agg(DISTINCT customer_name ORDER BY customer_name)
          FILTER (WHERE customer_name IS NOT NULL) AS customer_names
      FROM private.operator_gift_receipts WHERE operator_id = _operator_id GROUP BY sticker_id
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'gift_id', sticker_id, 'gift_name', gift_name, 'quantity', quantity,
      'value_credits', value_credits, 'customer_names', coalesce(customer_names, '[]'::jsonb))
      ORDER BY quantity DESC, gift_name, sticker_id
    ), '[]'::jsonb) FROM by_type
  );
END;
$$;

-- The wallet is updated before its allocations are inserted in the same
-- transaction. A wallet event can cover multiple committed Gifts. No PII
-- is put in Realtime or copied into a permanent notifications table.
CREATE FUNCTION public.get_my_gift_alerts(_wallet_update timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  _op uuid;
BEGIN
  SELECT id INTO _op FROM public.operators
  WHERE user_id = auth.uid() AND is_active AND deleted_at IS NULL;
  PERFORM private.assert_gift_history_reader(_op);
  RETURN (
    SELECT coalesce(jsonb_agg(jsonb_build_object('id', point_transaction_id,
      'gift_id', sticker_id, 'gift_name', sticker_name_snapshot,
      'points', amount, 'customer_name', customer_name)
      ORDER BY created_at, point_transaction_id), '[]'::jsonb)
    FROM private.operator_gift_receipts
    WHERE operator_id = _op AND _wallet_update IS NOT NULL
      AND created_at >= greatest(_wallet_update, statement_timestamp() - interval '1 minute')
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_operator_gift_sales(uuid), public.get_my_gift_alerts(timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_operator_gift_sales(uuid), public.get_my_gift_alerts(timestamptz)
  TO authenticated;

-- Preview only the purchased catalog icon. A reward is not permission to
-- view the buyer's conversation, message, photo or private Storage path.
CREATE FUNCTION public.resolve_reward_sticker_for_server(_actor_user_id uuid, _sticker_id uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT s.object_path FROM public.stickers s
  JOIN public.sticker_collections c ON s.collection_id = c.id
  WHERE s.id = _sticker_id AND s.is_gift AND s.is_active AND s.ingest_status = 'ready'
    AND s.bucket_id = 'sticker-media' AND c.is_active
    AND private.recovery_business_open()
    AND EXISTS (
      SELECT FROM public.operators o
      JOIN public.user_roles r ON r.user_id = o.user_id AND r.role = 'operator'
      JOIN public.profiles p ON p.user_id = o.user_id
      JOIN private.operator_gift_receipts a ON a.operator_id = o.id
      WHERE o.user_id = _actor_user_id AND o.is_active AND o.deleted_at IS NULL
        AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
        AND NOT private.account_deletion_blocks_business_activity(o.user_id)
        AND a.sticker_id = s.id
    );
$$;
REVOKE ALL ON FUNCTION public.resolve_reward_sticker_for_server(uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_reward_sticker_for_server(uuid,uuid) TO service_role;
