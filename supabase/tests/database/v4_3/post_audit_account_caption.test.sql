BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(7);

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
VALUES ('e2180000-0000-4000-8000-000000000001', 'authenticated', 'authenticated',
  'post-audit-caption@example.invalid', now(), '{}', '{}');
INSERT INTO public.characters (id, name)
VALUES ('e2180000-0000-4000-8000-000000000002', 'Caption fixture');
INSERT INTO public.conversations (id, client_id, character_id)
VALUES ('e2180000-0000-4000-8000-000000000003', 'e2180000-0000-4000-8000-000000000001',
  'e2180000-0000-4000-8000-000000000002');
INSERT INTO public.messages (id, conversation_id, sender_type, sender_id, content)
VALUES ('e2180000-0000-4000-8000-000000000004', 'e2180000-0000-4000-8000-000000000003',
  'client', 'e2180000-0000-4000-8000-000000000001', 'Synthetic personal caption');
INSERT INTO public.client_media_uploads
  (id, client_id, conversation_id, source_path, content_type, status, upload_expires_at)
VALUES ('e2180000-0000-4000-8000-000000000005', 'e2180000-0000-4000-8000-000000000001',
  'e2180000-0000-4000-8000-000000000003', 'post-audit-caption/source.webp', 'image/webp',
  'pending_upload', clock_timestamp() + interval '1 day');
UPDATE public.client_media_uploads SET status = 'processing', finalize_claimed_at = clock_timestamp(),
  finalize_claim_token = 'e2180000-0000-4000-8000-000000000006',
  finalize_claim_expires_at = clock_timestamp() + interval '5 minutes'
WHERE id = 'e2180000-0000-4000-8000-000000000005';
INSERT INTO public.message_attachments
  (id, message_id, client_upload_id, kind, view_mode, access_expires_at, caption, metadata)
VALUES ('e2180000-0000-4000-8000-000000000007', 'e2180000-0000-4000-8000-000000000004',
  'e2180000-0000-4000-8000-000000000005', 'image', 'client_24h', now() + interval '1 day',
  'Synthetic personal caption', '{"derived_caption":"Synthetic personal caption"}'::jsonb);

INSERT INTO private.deletion_retention_policy (
  policy_version, subject_kind, record_type, anchor_kind, retention_interval,
  decision_status, blocks_step, notes, personal_fields, business_need, minimization_action
)
SELECT 'post-audit-caption', subject_kind, record_type, anchor_kind, retention_interval,
  CASE WHEN record_type = 'financial_records' THEN 'approved' ELSE decision_status END,
  blocks_step, notes, personal_fields, business_need, minimization_action
FROM private.deletion_retention_policy
WHERE policy_version = 'p04-2026-11-11' AND subject_kind = 'account';
INSERT INTO public.account_deletion_requests (
  id, user_id, idempotency_key, status, confirmed_at, requested_at, cancellation_deadline,
  irreversible_started_at, content_deletion_due_at, retention_policy_version
) VALUES ('e2180000-0000-4000-8000-000000000008', 'e2180000-0000-4000-8000-000000000001',
  'e2180000-0000-4000-8000-000000000009', 'processing', now() - interval '9 days',
  now() - interval '9 days', now() - interval '2 days', now() - interval '1 day',
  now() + interval '21 days', 'post-audit-caption');
INSERT INTO private.account_deletion_steps (request_id, step_name, status)
SELECT 'e2180000-0000-4000-8000-000000000008', step,
  CASE WHEN step = 'session_revocation' THEN 'completed' ELSE 'pending' END
FROM unnest(ARRAY['session_revocation','database_content','storage','retention_minimization','auth_delete','finalize']) step;
UPDATE public.system_settings SET value = 'true'::jsonb
WHERE key = 'account_deletion_irreversible_enabled';

SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT claim_token AS db_token FROM public.claim_account_deletion_step_for_server(
  'e2180000-0000-4000-8000-000000000008') WHERE step_name = 'database_content' \gset
SELECT public.execute_account_deletion_database_step_for_server(
  'e2180000-0000-4000-8000-000000000008', :'db_token') AS db_evidence \gset
RESET ROLE;
SELECT is((SELECT caption FROM public.message_attachments
  WHERE id = 'e2180000-0000-4000-8000-000000000007'), NULL::text,
  'Fresh account deletion removes its media caption');
SELECT is((SELECT metadata FROM public.message_attachments
  WHERE id = 'e2180000-0000-4000-8000-000000000007'), '{}'::jsonb,
  'Fresh account deletion removes derived attachment metadata');
SET LOCAL ROLE service_role;
SELECT public.complete_account_deletion_step_for_server(
  'e2180000-0000-4000-8000-000000000008', 'database_content', :'db_token', :'db_evidence');
RESET ROLE;

UPDATE public.message_attachments SET caption = 'Historical synthetic caption',
  metadata = '{"derived_caption":"Historical synthetic caption"}'::jsonb
WHERE id = 'e2180000-0000-4000-8000-000000000007';
SELECT ok(EXISTS (SELECT 1 FROM private.completed_deletion_excerpt_repairs
  WHERE kind = 'account' AND request_id = 'e2180000-0000-4000-8000-000000000008'),
  'Caption-only residue enters the historical repair inventory');
SET LOCAL ROLE service_role;
SELECT * FROM public.claim_account_deletion_step_for_server('e2180000-0000-4000-8000-000000000008');
RESET ROLE;
SELECT is((SELECT caption FROM public.message_attachments
  WHERE id = 'e2180000-0000-4000-8000-000000000007'), NULL::text,
  'Historical retry removes a caption without changing the deletion receipt');
SELECT is((SELECT metadata FROM public.message_attachments
  WHERE id = 'e2180000-0000-4000-8000-000000000007'), '{}'::jsonb,
  'Historical retry removes derived metadata without changing the deletion receipt');

UPDATE public.message_attachments SET metadata = '{"derived_caption":"Metadata-only residue"}'::jsonb
WHERE id = 'e2180000-0000-4000-8000-000000000007';
SELECT ok(EXISTS (SELECT 1 FROM private.completed_deletion_excerpt_repairs
  WHERE kind = 'account' AND request_id = 'e2180000-0000-4000-8000-000000000008'),
  'Metadata-only residue enters the historical repair inventory');
SET LOCAL ROLE service_role;
SELECT * FROM public.claim_account_deletion_step_for_server('e2180000-0000-4000-8000-000000000008');
RESET ROLE;
SELECT is((SELECT metadata FROM public.message_attachments
  WHERE id = 'e2180000-0000-4000-8000-000000000007'), '{}'::jsonb,
  'Historical retry removes metadata-only residue');

SELECT * FROM finish();
ROLLBACK;
