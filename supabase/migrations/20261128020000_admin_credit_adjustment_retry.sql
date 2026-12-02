DROP FUNCTION public.admin_adjust_client_credits(uuid, integer, text);

CREATE FUNCTION public.admin_adjust_client_credits(
  _user_id uuid,
  _amount integer,
  _reason text,
  _idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  _actor uuid := auth.uid();
  _normalized_reason text := btrim(_reason);
  _prior public.credit_transactions%ROWTYPE;
  _balance_before integer;
  _balance_after integer;
BEGIN
  IF _actor IS NULL OR public.is_admin() IS NOT TRUE THEN
    RAISE EXCEPTION 'admin_only';
  END IF;
  PERFORM private.ensure_recovery_business_open();

  IF _idempotency_key IS NULL THEN
    RAISE EXCEPTION 'admin_credit_adjustment_key_required';
  END IF;
  IF _user_id IS NULL THEN
    RAISE EXCEPTION 'user_required';
  END IF;
  IF _amount IS NULL OR _amount = 0 THEN
    RAISE EXCEPTION 'amount_must_be_non_zero';
  END IF;
  IF _normalized_reason IS NULL OR char_length(_normalized_reason) < 3 THEN
    RAISE EXCEPTION 'reason_required';
  END IF;

  -- Serialize retries before taking the wallet lock, even if the key is reused for another wallet.
  PERFORM pg_advisory_xact_lock(hashtextextended('admin-credit:' || _idempotency_key::text, 0));
  SELECT * INTO _prior FROM public.credit_transactions WHERE id = _idempotency_key;
  IF FOUND THEN
    IF _prior.type IS DISTINCT FROM 'admin_adjustment'
       OR _prior.created_by IS DISTINCT FROM _actor
       OR _prior.user_id IS DISTINCT FROM _user_id
       OR _prior.amount IS DISTINCT FROM _amount
       OR _prior.reason IS DISTINCT FROM _normalized_reason
       OR _prior.metadata->>'source' IS DISTINCT FROM 'admin_credit_ui'
       OR _prior.metadata->'idempotent_request' IS DISTINCT FROM 'true'::jsonb THEN
      RAISE EXCEPTION 'admin_credit_adjustment_idempotency_conflict';
    END IF;
    _balance_before := (_prior.metadata->>'balance_before')::integer;
    _balance_after := _prior.balance_after;
  ELSE
    IF NOT EXISTS (
      SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = 'client'
    ) THEN
      RAISE EXCEPTION 'client_not_found';
    END IF;

    INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
    VALUES (_user_id, 0, 0, 0)
    ON CONFLICT (user_id) DO NOTHING;

    SELECT balance INTO _balance_before FROM public.credit_wallets WHERE user_id = _user_id FOR UPDATE;
    _balance_after := _balance_before + _amount;
    IF _balance_after < 0 THEN
      RAISE EXCEPTION 'insufficient_credits_for_adjustment';
    END IF;

    UPDATE public.credit_wallets
    SET balance = _balance_after,
        lifetime_earned = lifetime_earned + GREATEST(_amount, 0),
        lifetime_spent = lifetime_spent + GREATEST(-_amount, 0)
    WHERE user_id = _user_id;

    INSERT INTO public.credit_transactions (
      id, user_id, amount, balance_after, type, reason, created_by, metadata
    ) VALUES (
      _idempotency_key, _user_id, _amount, _balance_after, 'admin_adjustment', _normalized_reason, _actor,
      jsonb_build_object('source', 'admin_credit_ui', 'balance_before', _balance_before, 'idempotent_request', true)
    );

    INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (_actor, 'client.credits_adjusted', 'user', _user_id::text,
            jsonb_build_object('amount', _amount, 'transaction_id', _idempotency_key));
  END IF;

  RETURN jsonb_build_object(
    'transaction_id', _idempotency_key, 'user_id', _user_id, 'amount', _amount,
    'balance_before', _balance_before, 'balance_after', _balance_after
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_adjust_client_credits(uuid, integer, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_adjust_client_credits(uuid, integer, text, uuid)
  TO authenticated;
