-- Same disposable session: seed M122, advance to M250, run priced-media-m250-pending.sql,
-- advance through M251 and M252, then run these assertions.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(14);
SET LOCAL request.method = 'POST';
SET LOCAL request.headers = '{"x-client-info":"character-web/m252","x-character-price":"10"}';
SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT throws_ok($$SELECT public.claim_client_media_finalize_for_server(
  pg_temp.cid(1),current_setting('cutover.pending')::uuid)$$,
  'PT409','price_changed','New claim cannot price an unquoted M250 intent retroactively');
SELECT throws_ok($$SELECT public.finalize_client_media_upload_for_server(
  pg_temp.cid(1),current_setting('cutover.processing')::uuid,'legacy-in-flight','image/webp',1024,
  current_setting('cutover.claim')::uuid)$$,
  'PT409','price_changed','An already claimed M250 upload cannot be charged on M252');
SELECT is(public.finalize_client_media_upload_for_server(
  pg_temp.cid(1),current_setting('cutover.done')::uuid,'old-image','image/webp',1024)#>>'{message,id}',
  current_setting('cutover.photo_id'),'Old photo retains its exact receipt');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.messages WHERE conversation_id=pg_temp.cid(32)),2::bigint,'Only the two completed messages exist');
SELECT is((SELECT count(*) FROM public.credit_transactions WHERE user_id=pg_temp.cid(1) AND type='message_spend'),2::bigint,'Only the two completed debits exist');
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(1)::text, true);
SELECT is(public.send_client_message(pg_temp.cid(32),'cutover',pg_temp.cid(41),1)#>>'{message,id}',
  current_setting('cutover.text_id'),'Old text retains its exact receipt');
SELECT throws_ok($$SELECT public.unlock_locked_message_attachment(pg_temp.cid(87),pg_temp.cid(89),1)$$,
  'PT409','price_changed','No permanent unlock at a different price');
SELECT throws_ok($$SELECT public.open_paid_message_attachment(pg_temp.cid(88),'legacy-paid-1',1)$$,
  'PT409','price_changed','No paid session at a different price');
SELECT is((SELECT balance FROM public.credit_wallets WHERE user_id=pg_temp.cid(1)),20,'No legacy debit on rejection');
SELECT lives_ok($$SELECT public.unlock_locked_message_attachment(pg_temp.cid(87),pg_temp.cid(89),10)$$,'Approved permanent unlock');
SELECT lives_ok($$SELECT public.unlock_locked_message_attachment(pg_temp.cid(87),pg_temp.cid(89),1)$$,'Replay permanent receipt without repricing');
SELECT lives_ok($$SELECT public.open_paid_message_attachment(pg_temp.cid(88),'legacy-paid-1',10)$$,'Approved single paid open');
SELECT lives_ok($$SELECT public.open_paid_message_attachment(pg_temp.cid(88),'legacy-paid-1',1)$$,'Replay paid session without repricing');
RESET ROLE;
SELECT results_eq($$SELECT balance,lifetime_spent FROM public.credit_wallets WHERE user_id=pg_temp.cid(1)$$,
  $$VALUES (0,40)$$,'Both approved opens debited exactly once');
SELECT * FROM finish();
ROLLBACK;
