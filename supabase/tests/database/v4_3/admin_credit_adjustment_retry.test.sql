BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(13);

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at)
VALUES
  ('00000000-0000-4000-8000-0000000a9601', 'authenticated', 'authenticated', 'credit-retry-owner@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000a9602', 'authenticated', 'authenticated', 'credit-retry-client@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000a9603', 'authenticated', 'authenticated', 'credit-retry-other@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000a9604', 'authenticated', 'authenticated', 'credit-retry-other-owner@example.invalid', now());
INSERT INTO public.user_roles (user_id, role)
VALUES ('00000000-0000-4000-8000-0000000a9601', 'admin'),
       ('00000000-0000-4000-8000-0000000a9604', 'admin');
INSERT INTO public.credit_wallets (user_id, balance, lifetime_earned, lifetime_spent)
VALUES ('00000000-0000-4000-8000-0000000a9602', 10, 10, 0)
ON CONFLICT (user_id) DO UPDATE SET balance = 10, lifetime_earned = 10, lifetime_spent = 0;

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000a9601"}';
CREATE TEMP TABLE first_credit_receipt AS
SELECT public.admin_adjust_client_credits(
  '00000000-0000-4000-8000-0000000a9602', 7, '  Synthetic adjustment  ', '00000000-0000-4000-8000-0000000a9611'
) AS receipt;
SELECT is(
  (SELECT (receipt->>'balance_after')::integer FROM first_credit_receipt), 17,
  'first adjustment commits the expected balance'
);
SELECT is(
  public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', -3, 'Synthetic debit', '00000000-0000-4000-8000-0000000a9612')->>'balance_after',
  '14', 'a new key applies a separate debit'
);
SELECT is(
  public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', 7, 'Synthetic adjustment', '00000000-0000-4000-8000-0000000a9611'),
  (SELECT receipt FROM first_credit_receipt),
  'retry after a lost response returns the original receipt even after the wallet changed'
);
SELECT throws_ok(
  $$ SELECT public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', 8, 'Synthetic adjustment', '00000000-0000-4000-8000-0000000a9611') $$,
  'P0001', 'admin_credit_adjustment_idempotency_conflict', 'an existing key cannot change the amount'
);
SELECT throws_ok(
  $$ SELECT public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', 7, 'Different adjustment', '00000000-0000-4000-8000-0000000a9611') $$,
  'P0001', 'admin_credit_adjustment_idempotency_conflict', 'an existing key cannot change the reason'
);
SELECT throws_ok(
  $$ SELECT public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9603', 7, 'Synthetic adjustment', '00000000-0000-4000-8000-0000000a9611') $$,
  'P0001', 'admin_credit_adjustment_idempotency_conflict', 'an existing key cannot change the client'
);
SELECT throws_ok(
  $$ SELECT public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', 7, 'Synthetic adjustment', NULL) $$,
  'P0001', 'admin_credit_adjustment_key_required', 'missing keys cannot reach the wallet'
);
SELECT throws_ok(
  $$ SELECT public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', -15, 'Overdraw', '00000000-0000-4000-8000-0000000a9613') $$,
  'P0001', 'insufficient_credits_for_adjustment', 'an oversized debit remains blocked'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000a9604"}';
SELECT throws_ok(
  $$ SELECT public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', 7, 'Synthetic adjustment', '00000000-0000-4000-8000-0000000a9611') $$,
  'P0001', 'admin_credit_adjustment_idempotency_conflict', 'a different admin cannot reuse the receipt key'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000a9602"}';
SELECT throws_ok(
  $$ SELECT public.admin_adjust_client_credits('00000000-0000-4000-8000-0000000a9602', 7, 'Synthetic adjustment', '00000000-0000-4000-8000-0000000a9611') $$,
  'P0001', 'admin_only', 'non-admin callers cannot replay a receipt'
);
RESET ROLE;
SELECT results_eq(
  $$ SELECT balance, lifetime_earned, lifetime_spent FROM public.credit_wallets WHERE user_id = '00000000-0000-4000-8000-0000000a9602' $$,
  $$ VALUES (14, 17, 3) $$, 'replay changes neither the balance nor the lifetime counters'
);
SELECT is(
  (SELECT count(*) FROM public.credit_transactions WHERE user_id = '00000000-0000-4000-8000-0000000a9602' AND type = 'admin_adjustment'),
  2::bigint, 'the ledger records each accepted adjustment once'
);
SELECT is(
  (SELECT count(*) FROM public.audit_logs
   WHERE action = 'client.credits_adjusted' AND actor_user_id = '00000000-0000-4000-8000-0000000a9601'
     AND entity_type = 'user' AND entity_id = '00000000-0000-4000-8000-0000000a9602'),
  2::bigint, 'each accepted adjustment is audited once'
);
SELECT * FROM finish();
ROLLBACK;
