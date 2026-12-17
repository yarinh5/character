-- Both paid paths insert one event after the receipt and debit, under the
-- conversation lock. Do not reconstruct a seller for pre-cutover events.
ALTER TABLE private.gift_reward_events
  ADD COLUMN sale_operator_id uuid REFERENCES public.operators(id) ON DELETE RESTRICT;
CREATE INDEX gift_sales_operator_month_idx
  ON private.gift_reward_events (sale_operator_id, created_at)
  WHERE sale_operator_id IS NOT NULL;

CREATE FUNCTION private.capture_gift_sale_operator()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  _candidate uuid;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF (NEW.sale_operator_id, NEW.purchase_id, NEW.sticker_send_attempt_id, NEW.created_at)
       IS DISTINCT FROM
       (OLD.sale_operator_id, OLD.purchase_id, OLD.sticker_send_attempt_id, OLD.created_at) THEN
      RAISE EXCEPTION 'gift_sale_attribution_immutable';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.purchase_id IS NOT NULL THEN
    -- The author of the original paid offer, even after a transfer.
    SELECT offer.operator_id INTO _candidate
    FROM public.gift_attachment_purchases p
    JOIN public.message_attachments a ON a.id = p.attachment_id AND a.required_gift_id = p.gift_id
    JOIN public.messages offer ON offer.id = a.message_id AND offer.conversation_id = p.conversation_id
    JOIN public.operators author ON author.id = offer.operator_id AND author.user_id = offer.sender_id
    WHERE p.id = NEW.purchase_id AND p.status IN ('purchased', 'opened')
      AND p.charged_transaction_id IS NOT NULL AND offer.sender_type = 'operator';
  ELSE
    -- A character assignment or a last reply is not responsibility for a sale.
    SELECT cycle.operator_id INTO _candidate
    FROM private.sticker_send_attempts s
    JOIN public.conversations c ON c.id = s.conversation_id AND c.client_id = s.actor_user_id
    JOIN public.conversation_handling_cycles cycle ON cycle.conversation_id = c.id
      AND cycle.operator_id = c.assigned_operator_id AND cycle.ended_at IS NULL
    WHERE s.id = NEW.sticker_send_attempt_id AND s.actor_kind = 'client'
      AND s.status = 'succeeded' AND s.is_gift_purchase AND s.charged_transaction_id IS NOT NULL;
  END IF;

  -- Admin takeover can create an operator row without a worker role.
  SELECT o.id INTO NEW.sale_operator_id
  FROM public.operators o
  WHERE o.id = _candidate
    AND (NEW.purchase_id IS NOT NULL OR (o.is_active AND o.deleted_at IS NULL))
    AND EXISTS (SELECT 1 FROM public.user_roles r WHERE r.user_id = o.user_id AND r.role = 'operator')
    AND NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.user_id = o.user_id AND r.role = 'admin');
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.capture_gift_sale_operator() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER capture_gift_sale_operator
  BEFORE INSERT OR UPDATE OF sale_operator_id, purchase_id, sticker_send_attempt_id, created_at
  ON private.gift_reward_events FOR EACH ROW EXECUTE FUNCTION private.capture_gift_sale_operator();

-- A read-only, single UTC month projection. No customer snapshot or access to
-- the underlying receipts is granted. A sale is counted once, not per share.
CREATE FUNCTION public.get_operator_gift_sales(_operator_id uuid, _month date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  _actor uuid := auth.uid();
  _admin boolean := public.is_admin() IS TRUE;
BEGIN
  PERFORM private.ensure_recovery_business_open();
  IF _actor IS NULL OR _operator_id IS NULL OR private.current_actor_can_read_chat() IS NOT TRUE
    OR NOT EXISTS (
      SELECT 1 FROM public.profiles p WHERE p.user_id = _actor
        AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
    )
    OR (NOT _admin AND (public.is_operator() IS NOT TRUE OR NOT EXISTS (
      SELECT 1 FROM public.operators o WHERE o.id = _operator_id AND o.user_id = _actor
        AND o.is_active AND o.deleted_at IS NULL
    )))
  THEN RAISE EXCEPTION 'gift_sales_access_denied' USING ERRCODE = '42501'; END IF;
  IF _month IS NULL OR NOT isfinite(_month) OR extract(day FROM _month) <> 1 THEN
    RAISE EXCEPTION 'invalid_gift_sales_month' USING ERRCODE = '22023';
  END IF;

  RETURN (
    WITH sales AS (
      SELECT e.id, e.created_at, ms.sticker_id, ms.sticker_name_snapshot, -tx.amount AS credits,
        CASE WHEN NOT _admin AND private.can_user_read_conversation(
          coalesce(p.conversation_id, s.conversation_id), _actor
        ) THEN ms.id END AS preview_id,
        CASE WHEN _admin AND buyer.status = 'active' AND buyer.deleted_at IS NULL
          AND buyer.pii_archived_at IS NULL
          AND NOT private.account_deletion_blocks_business_activity(buyer.user_id)
          AND NOT private.conversation_deletion_blocks_access(coalesce(p.conversation_id, s.conversation_id))
          AND buyer.display_name !~* '(@|https?://|www[.]|[[:digit:]]([[:space:]().+-]*[[:digit:]]){6})'
          THEN nullif(btrim(buyer.display_name), '') END AS customer_name
      FROM private.gift_reward_events e
      LEFT JOIN public.gift_attachment_purchases p ON p.id = e.purchase_id
      LEFT JOIN private.sticker_send_attempts s ON s.id = e.sticker_send_attempt_id
      JOIN public.credit_transactions tx ON tx.id = coalesce(p.charged_transaction_id, s.charged_transaction_id)
        AND tx.user_id = coalesce(p.client_id, s.actor_user_id)
        AND tx.message_id = coalesce(p.gift_message_id, s.message_id)
        AND tx.type = 'sticker_spend' AND tx.amount < 0
      JOIN public.message_stickers ms ON ms.message_id = tx.message_id
        AND ms.sticker_id = coalesce(p.gift_id, s.sticker_id)
      LEFT JOIN public.profiles buyer ON _admin AND buyer.user_id = tx.user_id
      WHERE e.sale_operator_id = _operator_id
        AND e.created_at >= (_month::timestamp AT TIME ZONE 'UTC')
        AND e.created_at < ((_month + interval '1 month') AT TIME ZONE 'UTC')
    ), by_type AS (
      SELECT sticker_id,
        (array_agg(sticker_name_snapshot ORDER BY created_at DESC, id DESC))[1] AS gift_name,
        (array_agg(preview_id ORDER BY created_at DESC, id DESC)
          FILTER (WHERE preview_id IS NOT NULL))[1] AS preview_id,
        count(*) AS quantity, sum(credits) AS value_credits,
        jsonb_agg(DISTINCT customer_name ORDER BY customer_name)
          FILTER (WHERE customer_name IS NOT NULL) AS customer_names
      FROM sales GROUP BY sticker_id
    )
    SELECT coalesce(jsonb_agg(
      jsonb_build_object('gift_id', sticker_id, 'gift_name', gift_name, 'quantity', quantity,
        'value_credits', value_credits, 'preview_id', preview_id)
      || CASE WHEN _admin THEN jsonb_build_object('customer_names', coalesce(customer_names, '[]'::jsonb))
              ELSE '{}'::jsonb END
      ORDER BY quantity DESC, gift_name, sticker_id
    ), '[]'::jsonb) FROM by_type
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_operator_gift_sales(uuid, date) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_operator_gift_sales(uuid, date) TO authenticated;
