BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(19);

SELECT ok(NOT has_function_privilege('anon', 'public.submit_client_conversation_report(uuid, text, text, uuid)', 'EXECUTE'),
  'Anonymous sessions cannot use the report endpoint');
SELECT ok(NOT has_table_privilege('authenticated', 'public.reports', 'INSERT'),
  'The browser role cannot write reports directly');
SELECT is_empty(
  $$SELECT policyname FROM pg_policies
    WHERE schemaname = 'public' AND tablename = 'reports' AND cmd IN ('INSERT', 'ALL')$$,
  'The legacy direct insert policy is removed');

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at)
VALUES
  ('00000000-0000-4000-8000-0000000f2101', 'authenticated', 'authenticated', 'scoped-report-owner@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000f2102', 'authenticated', 'authenticated', 'scoped-report-other@example.invalid', now()),
  ('00000000-0000-4000-8000-0000000f2103', 'authenticated', 'authenticated', 'scoped-report-admin@example.invalid', now());
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-4000-8000-0000000f2103', 'admin');
INSERT INTO public.characters (id, name, is_active, is_visible, availability_status)
VALUES ('00000000-0000-4000-8000-0000000f2201', 'Report owner fixture', true, true, 'available'),
       ('00000000-0000-4000-8000-0000000f2202', 'Report other fixture', true, true, 'available');
INSERT INTO public.conversations (id, client_id, character_id, status)
VALUES ('00000000-0000-4000-8000-0000000f2301', '00000000-0000-4000-8000-0000000f2101', '00000000-0000-4000-8000-0000000f2201', 'open'),
       ('00000000-0000-4000-8000-0000000f2302', '00000000-0000-4000-8000-0000000f2101', '00000000-0000-4000-8000-0000000f2202', 'open'),
       ('00000000-0000-4000-8000-0000000f2303', '00000000-0000-4000-8000-0000000f2102', '00000000-0000-4000-8000-0000000f2201', 'open');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f2101"}';
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', '   ', 'Details', '00000000-0000-4000-8000-0000000f2401')$$,
  'P0001', 'invalid_client_report_content', 'The server requires a normalized reason'
);
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', repeat('x', 201), 'Details', '00000000-0000-4000-8000-0000000f2401')$$,
  'P0001', 'invalid_client_report_content', 'The server enforces the reason length'
);
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', 'Reason', repeat('x', 1001), '00000000-0000-4000-8000-0000000f2401')$$,
  'P0001', 'invalid_client_report_content', 'The server enforces the details length'
);
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', 'Reason', NULL, NULL)$$,
  'P0001', 'client_report_request_id_required', 'A request ID is mandatory'
);
SELECT is(public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', '  Reason  ', ' Details ', '00000000-0000-4000-8000-0000000f2401'), '00000000-0000-4000-8000-0000000f2401'::uuid,
  'The owner creates the report through the scoped RPC');
SELECT is(public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', 'Reason', 'Details', '00000000-0000-4000-8000-0000000f2401'), '00000000-0000-4000-8000-0000000f2401'::uuid,
  'An unchanged retry returns the original report ID');
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', 'Other reason', 'Details', '00000000-0000-4000-8000-0000000f2401')$$,
  'P0001', 'client_report_request_conflict', 'An occupied request ID cannot change the reason'
);
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2302', 'Reason', 'Details', '00000000-0000-4000-8000-0000000f2401')$$,
  'P0001', 'client_report_request_conflict', 'An occupied request ID cannot be used on another conversation'
);
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f2102"}';
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', 'Independent report', NULL, '00000000-0000-4000-8000-0000000f2402')$$,
  '42501', 'conversation_access_denied', 'A different client cannot submit for a conversation they do not own'
);
RESET ROLE;
SELECT results_eq(
  $$SELECT id, reporter_id, conversation_id, reason, details, status::text
    FROM public.reports WHERE conversation_id IN ('00000000-0000-4000-8000-0000000f2301', '00000000-0000-4000-8000-0000000f2302', '00000000-0000-4000-8000-0000000f2303') ORDER BY id$$,
  $$VALUES ('00000000-0000-4000-8000-0000000f2401'::uuid, '00000000-0000-4000-8000-0000000f2101'::uuid, '00000000-0000-4000-8000-0000000f2301'::uuid, 'Reason'::text, 'Details'::text, 'open'::text)$$,
  'Only the owner report exists and its normalized moderation fields are unchanged');
SELECT is((SELECT count(*) FROM public.analytics_events WHERE event_name = 'report_created'
  AND metadata->>'report_id' = '00000000-0000-4000-8000-0000000f2401'), 1::bigint, 'The duplicate produces no second analytics event');
SELECT is((SELECT count(*) FROM public.notifications WHERE user_id = '00000000-0000-4000-8000-0000000f2103' AND type = 'new_report'
  AND metadata->>'report_id' = '00000000-0000-4000-8000-0000000f2401'), 1::bigint, 'The Admin receives one report notification');

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f2103"}';
SELECT is(public.admin_update_report_status('00000000-0000-4000-8000-0000000f2401', 'reviewed')->>'status', 'reviewed',
  'Existing Admin moderation can still advance the report status');
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f2101"}';
SELECT is(public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', 'Reason', 'Details', '00000000-0000-4000-8000-0000000f2401'), '00000000-0000-4000-8000-0000000f2401'::uuid, 'Retry after Admin review returns the report without reopening it');
SELECT public.hide_conversation_for_client('00000000-0000-4000-8000-0000000f2301');
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2301', 'Reason', 'Details', '00000000-0000-4000-8000-0000000f2401')$$,
  '42501', 'conversation_access_denied', 'A replay cannot act after personal hiding'
);
RESET ROLE;
SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claims = '{"role":"service_role"}';
SELECT status FROM public.begin_restore_recovery_for_server(
  '00000000-0000-4000-8000-0000000f2501', 'client-report-synthetic-drill', 'fixture-authority', 'fixture-snapshot',
  now(), '00000000-0000-4000-8000-0000000f2103', repeat('a', 64));
RESET ROLE;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"role":"authenticated","sub":"00000000-0000-4000-8000-0000000f2101"}';
SELECT throws_ok(
  $$SELECT public.submit_client_conversation_report('00000000-0000-4000-8000-0000000f2302', 'Report during recovery', NULL, '00000000-0000-4000-8000-0000000f2403')$$,
  '42501', 'system_recovery_blocked', 'Report creation honors the existing recovery freeze'
);
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
