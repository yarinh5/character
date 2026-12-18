BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at)
VALUES
  ('00000000-0000-4000-8000-0000000f3101', 'authenticated', 'authenticated', 'chat-report-operator@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000f3102', 'authenticated', 'authenticated', 'chat-report-client@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000f3103', 'authenticated', 'authenticated', 'chat-report-admin@example.invalid', now());
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-4000-8000-0000000f3101', 'operator'),
  ('00000000-0000-4000-8000-0000000f3103', 'admin');
INSERT INTO public.operators (id, user_id, full_name)
VALUES ('00000000-0000-4000-8000-0000000f3201', '00000000-0000-4000-8000-0000000f3101', 'Report fixture operator');
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES ('00000000-0000-4000-8000-0000000f3301', 'Report fixture character', true, true, 'available');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES ('00000000-0000-4000-8000-0000000f3301', '00000000-0000-4000-8000-0000000f3201');
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES ('00000000-0000-4000-8000-0000000f3401', '00000000-0000-4000-8000-0000000f3102',
        '00000000-0000-4000-8000-0000000f3301', 'open');

SELECT plan(18);
SELECT ok(NOT has_function_privilege('anon', 'public.submit_operator_chat_report(uuid, uuid, text, text, uuid)', 'EXECUTE'),
  'Anonymous sessions cannot submit a report');
SELECT ok(NOT has_function_privilege('service_role', 'public.submit_operator_chat_report(uuid, uuid, text, text, uuid)', 'EXECUTE'),
  'The new endpoint is limited to the authenticated role');
SELECT ok(NOT has_table_privilege('authenticated', 'public.operator_client_reports', 'INSERT'),
  'Browser clients still cannot write the table directly');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f3101"}';
SELECT set_config('request.headers', set_config('fixture.worker_1', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT throws_ok(
  $$SELECT public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401', 'Report reason', NULL, NULL)$$,
  'P0001', 'operator_report_context_required', 'Request IDs are mandatory');
SELECT is(
  public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
    ' Report reason ', ' Notes ', '00000000-0000-4000-8000-0000000f3501'),
  '00000000-0000-4000-8000-0000000f3501'::uuid, 'The assigned operator creates one report');
SELECT is(
  public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
    'Report reason', 'Notes', '00000000-0000-4000-8000-0000000f3501'),
  '00000000-0000-4000-8000-0000000f3501'::uuid, 'An unchanged retry returns its original report');
SELECT throws_ok(
  $$SELECT public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
      'Report reason', 'Other notes', '00000000-0000-4000-8000-0000000f3501')$$,
  'P0001', 'operator_report_request_conflict', 'The same key cannot change the report');
SELECT throws_ok(
  $$SELECT public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3103', '00000000-0000-4000-8000-0000000f3401',
      'Report reason', NULL, '00000000-0000-4000-8000-0000000f3503')$$,
  'P0001', 'conversation_client_mismatch', 'The conversation must belong to the report subject');
SELECT is(
  public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
    'Report reason', 'Notes', '00000000-0000-4000-8000-0000000f3502'),
  '00000000-0000-4000-8000-0000000f3502'::uuid, 'A new intentional report with the same text is allowed');

RESET ROLE;
SELECT is((SELECT count(*) FROM public.operator_client_reports
  WHERE conversation_id = '00000000-0000-4000-8000-0000000f3401'), 2::bigint, 'Only the two distinct intents are stored');
SELECT is((SELECT count(*) FROM public.audit_logs
  WHERE action = 'operator_client.reported' AND actor_user_id = '00000000-0000-4000-8000-0000000f3101'
    AND entity_id = '00000000-0000-4000-8000-0000000f3501'), 1::bigint, 'The retried report has one correctly attributed audit entry');
SELECT is((SELECT count(*) FROM public.analytics_events
  WHERE event_name = 'operator_report_submitted' AND metadata->>'operator_report_id' = '00000000-0000-4000-8000-0000000f3501'),
  1::bigint, 'The retried report has one analytics event');
SELECT is((SELECT count(*) FROM public.notifications
  WHERE user_id = '00000000-0000-4000-8000-0000000f3103'
    AND type = 'new_report' AND metadata->>'report_id' = '00000000-0000-4000-8000-0000000f3501'),
  1::bigint, 'The Admin receives one report notification');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f3103"}';
SET LOCAL request.headers = '{}';
SELECT is((public.admin_update_operator_client_report('00000000-0000-4000-8000-0000000f3501', 1, 'in_progress', NULL)->>'status'),
  'in_progress', 'The existing Admin moderation endpoint handles the accepted report');
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f3101"}';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT is(public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
    'Report reason', 'Notes', '00000000-0000-4000-8000-0000000f3501'),
  '00000000-0000-4000-8000-0000000f3501'::uuid, 'A retry after moderation returns the original receipt');

SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f3102"}';
SET LOCAL request.headers = '{}';
SELECT throws_ok(
  $$SELECT public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
      'Report reason', 'Notes', '00000000-0000-4000-8000-0000000f3501')$$,
  'P0001', 'operator_record_required', 'The customer cannot obtain the staff report receipt');

RESET ROLE;
DELETE FROM public.user_roles
WHERE user_id = '00000000-0000-4000-8000-0000000f3101' AND role = 'operator';
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f3101"}';
SELECT set_config('request.headers', current_setting('fixture.worker_1'), true) IS NOT NULL;
SELECT throws_ok(
  $$SELECT public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
      'Report reason', 'Notes', '00000000-0000-4000-8000-0000000f3501')$$,
  '42501', 'conversation_access_denied', 'Revoking the operator role also revokes access to earlier receipts');
SELECT throws_ok(
  $$SELECT public.submit_operator_chat_report('00000000-0000-4000-8000-0000000f3102', '00000000-0000-4000-8000-0000000f3401',
      'Report reason', 'Notes', '00000000-0000-4000-8000-0000000f3503')$$,
  '42501', 'conversation_access_denied', 'An old operator row does not authorize new reports after role revocation');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
