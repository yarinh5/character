-- The operator controls this switch through SQL only. Recovery state, proofs
-- and release procedures are independent and are never changed by this gate.
CREATE TABLE private.planned_maintenance (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  paused boolean NOT NULL
);
INSERT INTO private.planned_maintenance (paused) VALUES (false);
REVOKE ALL ON private.planned_maintenance FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.set_planned_maintenance(_paused boolean)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
BEGIN
  -- Drain transactions admitted before the switch. No session cache.
  PERFORM pg_advisory_xact_lock(20261221, 252);
  UPDATE private.planned_maintenance SET paused = _paused WHERE singleton;
  IF NOT FOUND THEN RAISE EXCEPTION 'maintenance_state_missing'; END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.set_planned_maintenance(boolean) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.get_character_write_state()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'contract', 'character-web/m252',
    'paused', coalesce((SELECT paused FROM private.planned_maintenance WHERE singleton), true)
  );
$$;
REVOKE ALL ON FUNCTION public.get_character_write_state() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_character_write_state() TO anon, authenticated, service_role;

-- Statement-level, including calls from already connected sessions and
-- SECURITY DEFINER routines. A lock conflict rejects rather than queues a send.
CREATE FUNCTION private.guard_planned_maintenance()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  -- Check the selected API role even inside a definer RPC. Do not depend on
  -- a pooled PostgREST connection having reloaded its pre-request setting.
  IF current_setting('role', true) IN ('anon','authenticated')
     AND (session_user = 'authenticator' OR nullif(current_setting('request.method', true), '') IS NOT NULL)
     AND (nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-client-info')
         IS DISTINCT FROM 'character-web/m252' THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'client_update_required';
  END IF;
  IF NOT pg_try_advisory_xact_lock_shared(20261221, 252) THEN
    RAISE EXCEPTION USING ERRCODE = 'PT503', MESSAGE = 'planned_maintenance';
  END IF;
  -- At stronger isolation an old snapshot must not keep admitting writes
  -- after the switch. A changed row aborts such a transaction.
  IF current_setting('transaction_isolation') IN ('repeatable read','serializable') THEN
    PERFORM 1 FROM private.planned_maintenance WHERE singleton AND NOT paused FOR SHARE;
  ELSE
    PERFORM 1 FROM private.planned_maintenance WHERE singleton AND NOT paused;
  END IF;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'PT503', MESSAGE = 'planned_maintenance';
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_planned_maintenance() FROM PUBLIC, anon, authenticated, service_role;

DO $$
DECLARE t regclass;
BEGIN
  FOR t IN SELECT c.oid::regclass FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind IN ('r','p')
      AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = 'pg_class'::regclass
                      AND d.objid = c.oid AND d.deptype = 'e')
    ORDER BY c.oid
  LOOP
    EXECUTE format('CREATE TRIGGER guard_planned_maintenance BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON %s FOR EACH STATEMENT EXECUTE FUNCTION private.guard_planned_maintenance()', t);
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.check_character_write_contract()
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = '' AS $$
BEGIN
  IF current_setting('request.method', true) IN ('POST', 'PATCH', 'PUT', 'DELETE') THEN
    IF current_user IN ('anon', 'authenticated')
       AND (nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-client-info')
           IS DISTINCT FROM 'character-web/m252' THEN
      RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'client_update_required';
    END IF;
    IF public.get_character_write_state()->>'paused' IS DISTINCT FROM 'false'
       AND current_setting('request.path', true) IS DISTINCT FROM '/rpc/get_character_write_state' THEN
      RAISE EXCEPTION USING ERRCODE = 'PT503', MESSAGE = 'planned_maintenance';
    END IF;
  END IF;
END;
$$;

-- Existing send functions resolve authorization, idempotency and the actual
-- debit. A custom function SET clause needs privileges the migration role
-- lacks. Restore the local quote on return; errors roll it back with the call.
-- Only a NEW debit needs agreement. Receipt replays do not insert ledger rows.
CREATE FUNCTION public.send_client_message(
  _conversation_id uuid, _content text, _idempotency_key uuid, _accepted_price_credits integer
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER
SET search_path = '' AS $$
DECLARE
  previous_price text := coalesce(current_setting('character.accepted_price', true), '');
  receipt jsonb;
BEGIN
  PERFORM set_config('character.accepted_price', coalesce(_accepted_price_credits::text, 'missing'), true);
  receipt := public.send_client_message(_conversation_id, _content, _idempotency_key);
  PERFORM set_config('character.accepted_price', previous_price, true);
  RETURN receipt;
END;
$$;
REVOKE ALL ON FUNCTION public.send_client_message(uuid, text, uuid, integer) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.send_client_message(uuid, text, uuid, integer) TO authenticated;

CREATE FUNCTION public.purchase_attachment_gift(
  _attachment_id uuid, _gift_id uuid, _idempotency_key uuid, _accepted_price_credits integer
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER
SET search_path = '' AS $$
DECLARE
  previous_price text := coalesce(current_setting('character.accepted_price', true), '');
  receipt jsonb;
BEGIN
  PERFORM set_config('character.accepted_price', coalesce(_accepted_price_credits::text, 'missing'), true);
  receipt := public.purchase_attachment_gift(_attachment_id, _gift_id, _idempotency_key);
  PERFORM set_config('character.accepted_price', previous_price, true);
  RETURN receipt;
END;
$$;
REVOKE ALL ON FUNCTION public.purchase_attachment_gift(uuid, uuid, uuid, integer) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.purchase_attachment_gift(uuid, uuid, uuid, integer) TO authenticated;

CREATE FUNCTION public.unlock_locked_message_attachment(
  _attachment_id uuid, _idempotency_key uuid, _accepted_price_credits integer
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER
SET search_path = '' AS $$
DECLARE
  previous_price text := coalesce(current_setting('character.accepted_price', true), '');
  receipt jsonb;
BEGIN
  PERFORM set_config('character.accepted_price', coalesce(_accepted_price_credits::text, 'missing'), true);
  receipt := public.unlock_locked_message_attachment(_attachment_id, _idempotency_key);
  PERFORM set_config('character.accepted_price', previous_price, true);
  RETURN receipt;
END;
$$;
REVOKE ALL ON FUNCTION public.unlock_locked_message_attachment(uuid, uuid, integer) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.unlock_locked_message_attachment(uuid, uuid, integer) TO authenticated;

CREATE FUNCTION public.open_paid_message_attachment(
  _attachment_id uuid, _idempotency_key text, _accepted_price_credits integer
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER
SET search_path = '' AS $$
DECLARE
  previous_price text := coalesce(current_setting('character.accepted_price', true), '');
  receipt jsonb;
BEGIN
  PERFORM set_config('character.accepted_price', coalesce(_accepted_price_credits::text, 'missing'), true);
  receipt := public.open_paid_message_attachment(_attachment_id, _idempotency_key);
  PERFORM set_config('character.accepted_price', previous_price, true);
  RETURN receipt;
END;
$$;
REVOKE ALL ON FUNCTION public.open_paid_message_attachment(uuid, text, integer) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.open_paid_message_attachment(uuid, text, integer) TO authenticated;

-- Never infer an old pending upload's price. Completed uploads retain their
-- original receipt. New intent and claim calls must carry the same quote.
ALTER TABLE public.client_media_uploads ADD COLUMN accepted_price_credits integer
  CHECK (accepted_price_credits > 0);

CREATE FUNCTION private.check_upload_quote()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  headers jsonb := nullif(current_setting('request.headers', true), '')::jsonb;
  api boolean := session_user = 'authenticator' OR nullif(current_setting('request.method', true), '') IS NOT NULL;
  price integer;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.accepted_price_credits IS DISTINCT FROM OLD.accepted_price_credits THEN
      RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'price_changed';
    END IF;
    IF NEW.status IS NOT DISTINCT FROM OLD.status OR NEW.status <> 'processing' THEN RETURN NEW; END IF;
  END IF;
  price := private.client_message_price_credits();
  IF api AND (headers->>'x-client-info' IS DISTINCT FROM 'character-web/m252'
              OR headers->>'x-character-price' IS DISTINCT FROM price::text) THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'price_changed';
  END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.accepted_price_credits := price;
  ELSIF NEW.accepted_price_credits IS DISTINCT FROM price THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'price_changed';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.check_upload_quote() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER check_upload_quote BEFORE INSERT OR UPDATE OF status, accepted_price_credits
ON public.client_media_uploads FOR EACH ROW EXECUTE FUNCTION private.check_upload_quote();

CREATE FUNCTION private.check_client_debit_quote()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  accepted text := nullif(current_setting('character.accepted_price', true), '');
  api boolean := session_user = 'authenticator' OR nullif(current_setting('request.method', true), '') IS NOT NULL;
  headers jsonb := nullif(current_setting('request.headers', true), '')::jsonb;
  upload_price integer;
BEGIN
  IF NEW.type = 'message_spend' AND NEW.metadata ? 'client_upload_id' THEN
    SELECT accepted_price_credits INTO upload_price FROM public.client_media_uploads
      WHERE id = (NEW.metadata->>'client_upload_id')::uuid AND client_id = NEW.user_id;
    IF upload_price IS DISTINCT FROM -NEW.amount OR
        (api AND (headers->>'x-client-info' IS DISTINCT FROM 'character-web/m252'
                  OR headers->>'x-character-price' IS DISTINCT FROM upload_price::text)) THEN
      RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'price_changed';
    END IF;
  ELSIF (api OR accepted IS NOT NULL) AND accepted IS DISTINCT FROM (-NEW.amount)::text THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'price_changed';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.check_client_debit_quote() FROM PUBLIC, anon, authenticated, service_role;
-- Standalone gifts already validate _accepted_price_credits in send_sticker_message.
CREATE TRIGGER check_client_debit_quote BEFORE INSERT ON public.credit_transactions
FOR EACH ROW WHEN (NEW.type IN ('message_spend','paid_image_open_spend','locked_image_unlock')
  OR (NEW.type = 'sticker_spend' AND NEW.reason = 'attachment_gift_purchase'))
EXECUTE FUNCTION private.check_client_debit_quote();

NOTIFY pgrst, 'reload schema';
