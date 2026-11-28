BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(76);

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
VALUES
  ('00000000-0000-4000-8000-000000262701', 'authenticated', 'authenticated',
    'ac26-session-recovery@example.invalid', now(), '{}', '{}'),
  ('00000000-0000-4000-8000-000000262702', 'authenticated', 'authenticated',
    'ac26-other-owner@example.invalid', now(), '{}', '{}'),
  ('00000000-0000-4000-8000-000000262703', 'authenticated', 'authenticated',
    'ac26-admin@example.invalid', now(), '{}', '{}'),
  ('00000000-0000-4000-8000-000000262704', 'authenticated', 'authenticated',
    'ac26-historical-admin@example.invalid', now(), '{}', '{}'),
  ('00000000-0000-4000-8000-000000262705', 'authenticated', 'authenticated',
    'ac26-operator@example.invalid', now(), '{}', '{}'),
  ('00000000-0000-4000-8000-000000262706', 'authenticated', 'authenticated',
    'ac26-promoted-client@example.invalid', now(), '{}', '{}');
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-4000-8000-000000262703', 'admin'),
  ('00000000-0000-4000-8000-000000262704', 'admin'),
  ('00000000-0000-4000-8000-000000262705', 'operator'),
  ('00000000-0000-4000-8000-000000262706', 'client')
ON CONFLICT DO NOTHING;

CREATE FUNCTION pg_temp.owner_id() RETURNS uuid LANGUAGE sql AS $$
  SELECT '00000000-0000-4000-8000-000000262701'::uuid;
$$;
CREATE FUNCTION pg_temp.request_id() RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM public.account_deletion_requests WHERE user_id = pg_temp.owner_id();
$$;
CREATE FUNCTION pg_temp.prepare_retry(_letter text) RETURNS void LANGUAGE sql AS $$
  SELECT public.prepare_account_deletion_retry_for_server(
    pg_temp.request_id(), pg_temp.owner_id(), repeat(_letter, 64), clock_timestamp() + interval '10 minutes');
$$;
CREATE FUNCTION pg_temp.confirm(_letter text) RETURNS text LANGUAGE sql AS $$
  SELECT step_name FROM public.verify_and_claim_account_deletion_revocation_for_server(
    pg_temp.request_id(), repeat(_letter, 64), pg_temp.owner_id());
$$;

INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES ('00000000-0000-4000-8000-000000262710', 'Account recovery fixture', true, true, 'available');
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES
  ('00000000-0000-4000-8000-000000262711', pg_temp.owner_id(),
    '00000000-0000-4000-8000-000000262710', 'open'),
  ('00000000-0000-4000-8000-000000262712', '00000000-0000-4000-8000-000000262702',
    '00000000-0000-4000-8000-000000262710', 'open');
INSERT INTO public.messages (id, conversation_id, sender_type, sender_id, content)
VALUES
  ('00000000-0000-4000-8000-000000262713', '00000000-0000-4000-8000-000000262711',
    'client', pg_temp.owner_id(), '[image]'),
  ('00000000-0000-4000-8000-000000262714', '00000000-0000-4000-8000-000000262712', 'client',
    '00000000-0000-4000-8000-000000262702', 'Control chat fixture');
INSERT INTO public.client_media_uploads
  (id, client_id, conversation_id, source_path, preview_path, content_type, upload_expires_at)
VALUES ('00000000-0000-4000-8000-000000262715', pg_temp.owner_id(), '00000000-0000-4000-8000-000000262711',
  'ac26-recovery/source.webp', 'ac26-recovery/preview.webp', 'image/webp', now() + interval '1 day');
UPDATE public.client_media_uploads SET status = 'processing', finalize_claimed_at = clock_timestamp(),
  finalize_claim_token = '00000000-0000-4000-8000-000000262717', finalize_claim_expires_at = clock_timestamp() + interval '5 minutes'
WHERE id = '00000000-0000-4000-8000-000000262715';
INSERT INTO public.message_attachments (id, message_id, client_upload_id, kind, view_mode, access_expires_at)
SELECT '00000000-0000-4000-8000-000000262716', id, '00000000-0000-4000-8000-000000262715',
  'image', 'client_24h', created_at + interval '24 hours'
FROM public.messages WHERE id = '00000000-0000-4000-8000-000000262713';
UPDATE public.client_media_uploads SET status = 'finalized', finalized_at = clock_timestamp(),
  access_expires_at = (SELECT access_expires_at FROM public.message_attachments WHERE id = '00000000-0000-4000-8000-000000262716'),
  message_id = '00000000-0000-4000-8000-000000262713', message_attachment_id = '00000000-0000-4000-8000-000000262716',
  idempotency_key = 'ac26-recovery-media', finalize_claimed_at = NULL, finalize_claim_token = NULL, finalize_claim_expires_at = NULL
WHERE id = '00000000-0000-4000-8000-000000262715';

SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT is(public.resolve_message_attachment_media_for_server(
  pg_temp.owner_id(), '00000000-0000-4000-8000-000000262716')->>'path',
  'ac26-recovery/preview.webp', 'Eligible owner can resolve the attached image');
RESET ROLE;

SELECT ok(NOT has_function_privilege('anon', signature, 'EXECUTE')
  AND NOT has_function_privilege('authenticated', signature, 'EXECUTE')
  AND has_function_privilege('service_role', signature, 'EXECUTE'), signature || ' is service-only')
FROM (VALUES
  ('public.prepare_account_deletion_retry_for_server(uuid,uuid,text,timestamptz)'),
  ('public.verify_and_claim_account_deletion_revocation_for_server(uuid,text,uuid)'),
  ('public.authorize_account_deletion_revocation_for_server(uuid,uuid,uuid)')
) AS rpc(signature);

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000262701';
SELECT is((SELECT count(*) FROM public.conversations
  WHERE id = '00000000-0000-4000-8000-000000262711'), 1::bigint, 'Client can read their eligible conversation');
SELECT is((SELECT count(*) FROM public.messages
  WHERE conversation_id = '00000000-0000-4000-8000-000000262711'), 1::bigint, 'Client can read their eligible messages');
SELECT is((SELECT status FROM public.request_account_deletion(gen_random_uuid())),
  'awaiting_verification', 'Owner opens a request');
RESET ROLE;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SET LOCAL ROLE service_role;
SELECT public.prepare_account_deletion_verification_for_server(
  pg_temp.request_id(), repeat('a', 64), clock_timestamp() + interval '10 minutes');
SELECT throws_ok($$SELECT pg_temp.prepare_retry('b')$$, 'P0001', 'deletion_request_not_verifiable',
  'An initial request is not a retry');
RESET ROLE;
SAVEPOINT blocked_initial_claim;
INSERT INTO private.deletion_retention_policy
  (policy_version, subject_kind, record_type, anchor_kind, decision_status, blocks_step, notes)
VALUES ('p04-2026-11-11', 'account', 'synthetic_revocation_gate', 'confirmed_at',
  'pending_legal', 'session_revocation', 'Synthetic claim gate');
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT pg_temp.confirm('a')$$, 'P0001', 'session_revocation_claim_unavailable',
  'Initial confirmation cannot bypass a retention policy gate');
SELECT is((SELECT status FROM public.account_deletion_requests WHERE id = pg_temp.request_id()),
  'awaiting_verification', 'A failed claim rolls back initial verification');
ROLLBACK TO SAVEPOINT blocked_initial_claim;
SET LOCAL ROLE service_role;
SELECT is(pg_temp.confirm('a'), 'session_revocation', 'Initial proof atomically claims session revocation');
SELECT throws_ok($$SELECT pg_temp.confirm('a')$$, 'P0001', 'session_revocation_claim_unavailable',
  'A live revocation lease cannot be claimed again');
RESET ROLE;

CREATE TEMP TABLE ac26_original_request AS
SELECT id, verified_at, confirmed_at, access_blocked_at, cancellation_deadline, content_deletion_due_at
FROM public.account_deletion_requests WHERE id = pg_temp.request_id();
CREATE TEMP TABLE ac26_initial_claim AS
SELECT claim_token FROM private.account_deletion_steps
WHERE request_id = pg_temp.request_id() AND step_name = 'session_revocation';

SELECT public.fail_account_deletion_step_for_server(pg_temp.request_id(), 'session_revocation',
  (SELECT claim_token FROM ac26_initial_claim), 'auth_session_revocation_failed');
SELECT is((SELECT status FROM public.account_deletion_requests WHERE id = pg_temp.request_id()),
  'cancellation_window', 'The provider failure preserves the cancellation window');
SELECT ok((SELECT status = 'failed' AND attempt_count = 1
    AND failure_code = 'auth_session_revocation_failed' AND claim_token IS NULL AND lease_expires_at IS NULL
  FROM private.account_deletion_steps WHERE request_id = pg_temp.request_id() AND step_name = 'session_revocation'),
  'The exact failed attempt is persisted and its lease released');
SELECT ok(private.account_deletion_blocks_business_activity(pg_temp.owner_id()),
  'Recoverable failure does not restore business access');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT is_empty($$SELECT id FROM public.conversations WHERE id = '00000000-0000-4000-8000-000000262711'$$,
  'Confirmed request blocks access to the subject conversation');
SELECT is_empty($$SELECT id FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-000000262711'$$,
  'Confirmed request blocks access to the subject transcript');
SELECT is(public.can_read_current_conversation('00000000-0000-4000-8000-000000262711'), false,
  'Confirmed request denies the conversation read-access decision');
SELECT is_empty($$SELECT id FROM public.message_attachments WHERE id = '00000000-0000-4000-8000-000000262716'$$,
  'Confirmed request blocks access to attachment metadata');
SELECT is((SELECT status FROM public.account_deletion_requests WHERE id = pg_temp.request_id()),
  'cancellation_window', 'Confirmed owner can still read their recovery status');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000262702';
SELECT is((SELECT count(*) FROM public.messages
  WHERE conversation_id = '00000000-0000-4000-8000-000000262712'), 1::bigint,
  'Unrelated client retains access to their own transcript');
SELECT is_empty($$SELECT id FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-000000262711'$$,
  'Unrelated client remains denied access to the subject transcript');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000262703';
SELECT is((SELECT count(*) FROM public.messages
  WHERE conversation_id = '00000000-0000-4000-8000-000000262711'), 1::bigint,
  'An unrelated administrator retains authorized access');
SELECT throws_ok($$SELECT * FROM public.request_account_deletion(gen_random_uuid())$$,
  '42501', 'client_account_deletion_required', 'An administrator cannot start self-service deletion');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000262705';
SELECT throws_ok($$SELECT * FROM public.request_account_deletion(gen_random_uuid())$$,
  '42501', 'client_account_deletion_required', 'An operator cannot start self-service deletion');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000262706';
SELECT set_config('ac26.promotion_request', (SELECT id::text FROM public.request_account_deletion(gen_random_uuid())), true);
RESET ROLE;

SET LOCAL "request.jwt.claim.role" = 'service_role';
SET LOCAL ROLE service_role;
SELECT public.prepare_account_deletion_verification_for_server(
  current_setting('ac26.promotion_request')::uuid, repeat('9', 64), clock_timestamp() + interval '10 minutes');
RESET ROLE;
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-4000-8000-000000262706', 'admin');
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT * FROM public.verify_and_claim_account_deletion_revocation_for_server(
  current_setting('ac26.promotion_request')::uuid, repeat('9', 64), '00000000-0000-4000-8000-000000262706')$$,
  '42501', 'client_account_deletion_required', 'An account promoted after requesting cannot confirm self-service deletion');
RESET ROLE;
SELECT is((SELECT request.status FROM public.account_deletion_requests request
  JOIN private.account_deletion_verifications verification ON verification.request_id = request.id
  JOIN public.profiles profile ON profile.user_id = request.user_id
  WHERE request.id = current_setting('ac26.promotion_request')::uuid
    AND verification.consumed_at IS NULL AND profile.status = 'active'),
  'awaiting_verification', 'Rejected confirmation does not consume proof or block the account');
SELECT is_empty($$SELECT request_id FROM private.account_deletion_steps
  WHERE request_id = current_setting('ac26.promotion_request')::uuid$$,
  'Rejected confirmation does not start deletion steps');

-- Model a historical confirmed staff request without going through the self-service entrypoints.
INSERT INTO public.account_deletion_requests
  (user_id, idempotency_key, status, verified_at, confirmed_at, access_blocked_at, cancellation_deadline)
VALUES ('00000000-0000-4000-8000-000000262704', gen_random_uuid(), 'cancellation_window',
  now(), now(), now(), now() + interval '7 days');
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000262704';
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL ROLE authenticated;
SELECT is_empty($$SELECT id FROM public.conversations WHERE id = '00000000-0000-4000-8000-000000262712'$$,
  'An additional staff role cannot reopen conversations to the confirmed account');
SELECT is_empty($$SELECT id FROM public.messages WHERE conversation_id = '00000000-0000-4000-8000-000000262712'$$,
  'An additional staff role cannot reopen transcripts to the confirmed account');
SELECT is_empty($$SELECT id FROM public.message_attachments WHERE id = '00000000-0000-4000-8000-000000262716'$$,
  'An additional staff role cannot reopen attachment metadata to the confirmed account');
RESET ROLE;
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000262701';
SET LOCAL "request.jwt.claim.role" = 'service_role';

SET LOCAL ROLE service_role;
SELECT is(public.resolve_message_attachment_media_for_server(
  pg_temp.owner_id(), '00000000-0000-4000-8000-000000262716'), NULL::jsonb,
  'Confirmed request blocks signing a new URL for the attached image');
SELECT is_empty($$SELECT * FROM public.claim_account_deletion_step_for_server(pg_temp.request_id())$$,
  'The background claim cannot retry revocation');
SELECT throws_ok($$SELECT pg_temp.confirm('a')$$, 'P0001', 'deletion_verification_invalid_or_expired',
  'The consumed initial proof is not a retry proof');
SELECT throws_ok($$SELECT public.prepare_account_deletion_retry_for_server(pg_temp.request_id(),
    '00000000-0000-4000-8000-000000262702', repeat('b', 64), clock_timestamp() + interval '10 minutes')$$,
  'P0001', 'deletion_request_not_verifiable', 'Another confirmed user cannot prepare a retry for this request');
SELECT throws_ok($$SELECT public.prepare_account_deletion_retry_for_server(pg_temp.request_id(),
    pg_temp.owner_id(), repeat('b', 64), clock_timestamp() - interval '1 second')$$,
  'P0001', 'invalid_verification_expiry', 'An already expired proof cannot be issued');
SELECT throws_ok($$SELECT public.prepare_account_deletion_retry_for_server(pg_temp.request_id(),
    pg_temp.owner_id(), repeat('b', 64), clock_timestamp() + interval '31 minutes')$$,
  'P0001', 'invalid_verification_expiry', 'A proof cannot outlive the email proof operating window');
SELECT lives_ok($$SELECT pg_temp.prepare_retry('b')$$, 'The confirmed owner can prepare fresh proof');
SELECT lives_ok($$SELECT pg_temp.prepare_retry('c')$$, 'A newer proof can be issued before consuming the first');
SELECT throws_ok($$SELECT pg_temp.confirm('b')$$, 'P0001', 'deletion_verification_invalid_or_expired',
  'The newer proof supersedes the old link');
SELECT throws_ok($$SELECT * FROM public.verify_and_claim_account_deletion_revocation_for_server(
    pg_temp.request_id(), repeat('c', 64), '00000000-0000-4000-8000-000000262702')$$,
  'P0001', 'deletion_request_not_verifiable', 'Another user cannot consume even the correct hash');
RESET ROLE;

SAVEPOINT unconfirmed;
UPDATE auth.users SET email_confirmed_at = NULL WHERE id = pg_temp.owner_id();
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT pg_temp.prepare_retry('d')$$, 'P0001', 'verified_email_required',
  'Prepare requires a still-confirmed email');
SELECT throws_ok($$SELECT pg_temp.confirm('c')$$, 'P0001', 'verified_email_required',
  'Consume requires a still-confirmed email');
RESET ROLE;
UPDATE auth.users SET email_confirmed_at = now() WHERE id = pg_temp.owner_id();
RELEASE SAVEPOINT unconfirmed;

-- Simulate each persisted gate without sleeping or calling a provider.
SELECT throws_ok($$SELECT pg_temp.confirm('d')$$, 'P0001', 'deletion_verification_invalid_or_expired',
  'An arbitrary proof cannot consume a prepared link');
UPDATE private.account_deletion_verifications SET expires_at = now() - interval '1 second'
WHERE request_id = pg_temp.request_id();
SELECT throws_ok($$SELECT pg_temp.confirm('c')$$, 'P0001', 'deletion_verification_invalid_or_expired',
  'Expired retry proof cannot claim revocation');
SELECT pg_temp.prepare_retry('d');

UPDATE private.account_deletion_steps SET lease_expires_at = now() + interval '1 hour'
WHERE request_id = pg_temp.request_id() AND step_name = 'session_revocation';
SELECT throws_ok($$SELECT pg_temp.prepare_retry('e')$$, 'P0001', 'deletion_request_not_verifiable',
  'Prepare rejects a live lease');
SELECT throws_ok($$SELECT pg_temp.confirm('d')$$, 'P0001', 'session_revocation_claim_unavailable',
  'Consume rejects a live lease');
UPDATE private.account_deletion_steps SET lease_expires_at = NULL, attempt_count = 5
WHERE request_id = pg_temp.request_id() AND step_name = 'session_revocation';
SELECT throws_ok($$SELECT pg_temp.prepare_retry('e')$$, 'P0001', 'deletion_request_not_verifiable',
  'Prepare rejects exhausted attempts');
SELECT throws_ok($$SELECT pg_temp.confirm('d')$$, 'P0001', 'session_revocation_claim_unavailable',
  'Consume also rejects exhausted attempts');
UPDATE private.account_deletion_steps SET attempt_count = 1, failure_code = 'other_failure'
WHERE request_id = pg_temp.request_id() AND step_name = 'session_revocation';
SELECT throws_ok($$SELECT pg_temp.prepare_retry('e')$$, 'P0001', 'deletion_request_not_verifiable',
  'Recovery requires the exact persisted provider failure, not just request-level failure');
UPDATE private.account_deletion_steps SET failure_code = 'auth_session_revocation_failed'
WHERE request_id = pg_temp.request_id() AND step_name = 'session_revocation';
SAVEPOINT unverified_request;
UPDATE public.account_deletion_requests SET verified_at = NULL WHERE id = pg_temp.request_id();
SELECT throws_ok($$SELECT pg_temp.prepare_retry('e')$$, 'P0001', 'deletion_request_not_verifiable',
  'Recovery requires persisted initial verification');
ROLLBACK TO SAVEPOINT unverified_request;
SAVEPOINT unblocked_request;
UPDATE public.account_deletion_requests SET access_blocked_at = NULL WHERE id = pg_temp.request_id();
SELECT throws_ok($$SELECT pg_temp.confirm('d')$$, 'P0001', 'session_revocation_claim_unavailable',
  'Recovery also requires the persisted access block');
ROLLBACK TO SAVEPOINT unblocked_request;

UPDATE public.account_deletion_requests SET cancellation_deadline = now() + interval '1 minute'
WHERE id = pg_temp.request_id();
SELECT pg_temp.prepare_retry('e');
SELECT ok((SELECT proof.expires_at = request.cancellation_deadline
  FROM private.account_deletion_verifications proof JOIN public.account_deletion_requests request
    ON request.id = proof.request_id WHERE request.id = pg_temp.request_id()),
  'The issued proof expiry is capped at the original window deadline');
UPDATE public.account_deletion_requests SET cancellation_deadline = now() - interval '1 second'
WHERE id = pg_temp.request_id();
SELECT throws_ok($$SELECT pg_temp.confirm('e')$$, 'P0001', 'session_revocation_claim_unavailable',
  'Even an unexpired proof cannot survive a closed window');
SELECT throws_ok($$SELECT pg_temp.prepare_retry('f')$$, 'P0001', 'deletion_request_not_verifiable',
  'A closed window cannot issue another retry');
UPDATE public.account_deletion_requests request SET cancellation_deadline = original.cancellation_deadline
FROM ac26_original_request original WHERE request.id = original.id;

CREATE TEMP TABLE ac26_retry_claim AS
SELECT * FROM public.verify_and_claim_account_deletion_revocation_for_server(
  pg_temp.request_id(), repeat('e', 64), pg_temp.owner_id());
SELECT ok((SELECT claim.request_id = pg_temp.request_id() AND claim.step_name = 'session_revocation'
    AND claim.attempt_count = 2 AND claim.claim_token <> initial.claim_token
    AND claim.lease_expires_at > clock_timestamp()
  FROM ac26_retry_claim claim CROSS JOIN ac26_initial_claim initial),
  'Retry returns one new fenced claim for the same revocation step');
SELECT is((SELECT count(*) FROM ac26_retry_claim), 1::bigint, 'Exactly one claim is returned');
SELECT lives_ok($$SELECT public.authorize_account_deletion_revocation_for_server(pg_temp.request_id(),
    pg_temp.owner_id(), (SELECT claim_token FROM ac26_retry_claim))$$,
  'The dispatch gate admits the live leased claim for the verified owner');
SELECT throws_ok($$SELECT public.authorize_account_deletion_revocation_for_server(pg_temp.request_id(),
    '00000000-0000-4000-8000-000000262702'::uuid, (SELECT claim_token FROM ac26_retry_claim))$$,
  'P0001', 'revocation_dispatch_unavailable', 'A different identity cannot dispatch revocation');
SELECT throws_ok($$SELECT public.authorize_account_deletion_revocation_for_server(pg_temp.request_id(),
    pg_temp.owner_id(), (SELECT claim_token FROM ac26_initial_claim))$$,
  'P0001', 'revocation_dispatch_unavailable', 'An earlier claim cannot dispatch revocation');
SELECT ok(NOT EXISTS (SELECT id, verified_at, confirmed_at, access_blocked_at,
  cancellation_deadline, content_deletion_due_at FROM public.account_deletion_requests
  WHERE id = pg_temp.request_id() EXCEPT SELECT * FROM ac26_original_request),
  'Retry leaves the original lifecycle timestamps unchanged');
SELECT is((SELECT sum(attempt_count) FROM private.account_deletion_steps
  WHERE request_id = pg_temp.request_id() AND step_name <> 'session_revocation'),
  0::bigint, 'Retry neither claims nor attempts any other step');

SAVEPOINT stale_retry;
UPDATE public.account_deletion_requests SET cancellation_deadline = clock_timestamp() - interval '1 second'
WHERE id = pg_temp.request_id();
SELECT throws_ok($$SELECT public.authorize_account_deletion_revocation_for_server(pg_temp.request_id(),
    pg_temp.owner_id(), (SELECT claim_token FROM ac26_retry_claim))$$,
  'P0001', 'revocation_dispatch_unavailable', 'An unexpired lease cannot dispatch past the cancellation deadline');
ROLLBACK TO SAVEPOINT stale_retry;
UPDATE private.account_deletion_steps SET lease_expires_at = now() - interval '1 second'
WHERE request_id = pg_temp.request_id() AND step_name = 'session_revocation';
SELECT throws_ok($$SELECT public.authorize_account_deletion_revocation_for_server(pg_temp.request_id(),
    pg_temp.owner_id(), (SELECT claim_token FROM ac26_retry_claim))$$,
  'P0001', 'revocation_dispatch_unavailable', 'An expired lease cannot dispatch revocation');
SELECT throws_ok($$SELECT public.fail_account_deletion_step_for_server(pg_temp.request_id(),
    'session_revocation', (SELECT claim_token FROM ac26_retry_claim), 'auth_session_revocation_failed')$$,
  'P0001', 'deletion_step_claim_stale', 'An expired revocation lease cannot persist a provider failure');
SELECT throws_ok($$SELECT pg_temp.prepare_retry('f')$$, 'P0001', 'deletion_request_not_verifiable',
  'An expired lease without a recorded failure is not recoverable');
ROLLBACK TO SAVEPOINT stale_retry;

SELECT public.fail_account_deletion_step_for_server(pg_temp.request_id(), 'session_revocation',
  (SELECT claim_token FROM ac26_retry_claim), 'auth_session_revocation_failed');
SELECT throws_ok($$SELECT pg_temp.confirm('e')$$, 'P0001', 'deletion_verification_invalid_or_expired',
  'Consumed retry proof cannot be replayed after the new failure');
SELECT pg_temp.prepare_retry('f');
UPDATE ac26_retry_claim SET claim_token = (SELECT claim_token
  FROM public.verify_and_claim_account_deletion_revocation_for_server(
    pg_temp.request_id(), repeat('f', 64), pg_temp.owner_id()));

SELECT lives_ok($$SELECT public.prepare_account_deletion_cancellation_for_server(
    pg_temp.request_id(), pg_temp.owner_id(), repeat('0', 64), clock_timestamp() + interval '10 minutes')$$,
  'Cancellation proof can be issued independently while a retry is in flight');
SELECT is((SELECT status FROM public.cancel_account_deletion_for_server(
    pg_temp.request_id(), pg_temp.owner_id(), repeat('0', 64))), 'cancelled',
  'Cancellation wins over a subsequently arriving settlement');
SELECT throws_ok($$SELECT public.authorize_account_deletion_revocation_for_server(pg_temp.request_id(),
    pg_temp.owner_id(), (SELECT claim_token FROM ac26_retry_claim))$$,
  'P0001', 'revocation_dispatch_unavailable', 'A cancelled request cannot dispatch revocation');
SELECT throws_ok($$SELECT public.complete_account_deletion_step_for_server(pg_temp.request_id(),
    'session_revocation', (SELECT claim_token FROM ac26_retry_claim), '{"synthetic":true}')$$,
  'P0001', 'deletion_step_claim_stale', 'Late success cannot reopen the cancelled request');
SELECT throws_ok($$SELECT public.fail_account_deletion_step_for_server(pg_temp.request_id(),
    'session_revocation', (SELECT claim_token FROM ac26_retry_claim), 'auth_session_revocation_failed')$$,
  'P0001', 'deletion_step_claim_stale', 'Late failure cannot reopen the cancelled request');
SELECT ok(NOT private.account_deletion_blocks_business_activity(pg_temp.owner_id()),
  'Cancellation releases the business access block');
SELECT is(public.resolve_message_attachment_media_for_server(
  pg_temp.owner_id(), '00000000-0000-4000-8000-000000262716')->>'path',
  'ac26-recovery/preview.webp', 'Cancellation restores authorized image resolution');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT is((SELECT count(*) FROM public.messages
  WHERE conversation_id = '00000000-0000-4000-8000-000000262711'), 1::bigint,
  'Cancellation restores authorized access without deleting the transcript');
SELECT is(public.can_read_current_conversation('00000000-0000-4000-8000-000000262711'), true,
  'Cancellation restores the authorized conversation read-access decision');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
