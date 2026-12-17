BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

CREATE FUNCTION pg_temp.lid(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT ('17104500-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
$$;

INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
SELECT pg_temp.lid(n), 'authenticated', 'authenticated', 'lead-window-' || n || '@example.invalid',
       now(), '{}', '{}'
FROM generate_series(1, 3) n;
INSERT INTO public.user_roles (user_id, role)
VALUES (pg_temp.lid(1), 'operator'), (pg_temp.lid(2), 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active)
VALUES (pg_temp.lid(11), pg_temp.lid(1), 'Lead worker', true);
INSERT INTO public.characters (id, name) VALUES (pg_temp.lid(20), 'Lead window character');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES (pg_temp.lid(20), pg_temp.lid(11));
INSERT INTO public.client_character_leads (id, client_id, character_id, last_liked_at)
VALUES (pg_temp.lid(30), pg_temp.lid(3), pg_temp.lid(20), now());

SELECT ok(NOT has_table_privilege('authenticated', 'public.client_character_leads', 'UPDATE'),
  'The guarded RPC remains the only browser write path');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.lid(1)::text, true);
SELECT set_config('fixture.lead_headers',
  jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text,
  true) IS NOT NULL;
SET LOCAL request.headers = '{}';
SELECT throws_ok($$SELECT public.update_character_lead_status(pg_temp.lid(30), 'closed')$$,
  '42501', 'operator_work_window_required', 'An assigned worker duplicate cannot change lead status');
SELECT throws_ok($$SELECT public.update_character_lead_status(pg_temp.lid(30), 'new')$$,
  '42501', 'operator_work_window_required', 'Repeating the current status also requires the window');
SELECT is((SELECT status FROM public.client_character_leads WHERE id = pg_temp.lid(30)), 'new',
  'A rejected write leaves the lead unchanged and does not remove read access');

SELECT set_config('request.headers', current_setting('fixture.lead_headers'), true) IS NOT NULL;
SELECT is((SELECT status FROM public.update_character_lead_status(pg_temp.lid(30), 'in_progress')),
  'in_progress', 'The assigned owner can change lead status');
SELECT is(public.release_operator_work_window(), true, 'Release the worker window');
SELECT throws_ok($$SELECT public.update_character_lead_status(pg_temp.lid(30), 'closed')$$,
  '42501', 'operator_work_window_required', 'A previously valid token no longer authorizes the writer');

RESET ROLE;
SELECT ok((SELECT status = 'in_progress' AND updated_by = pg_temp.lid(1) AND closed_at IS NULL
  FROM public.client_character_leads WHERE id = pg_temp.lid(30)), 'Only the authorized edit persisted');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE action = 'character_lead.status_changed'
  AND entity_id = pg_temp.lid(30)::text), 1::bigint, 'Rejected edits produced no audit events');

-- A revoked role must not be mistaken for an exempt actor by the shared window predicate.
DELETE FROM public.user_roles WHERE user_id = pg_temp.lid(1) AND role = 'operator';
SET LOCAL ROLE authenticated;
SET LOCAL request.headers = '{}';
SELECT set_config('request.jwt.claim.sub', pg_temp.lid(1)::text, true);
SELECT throws_ok($$SELECT public.update_character_lead_status(pg_temp.lid(30), 'closed')$$,
  '42501', 'lead_update_denied', 'An old staff row and assignment do not replace the operator role');
SELECT set_config('request.jwt.claim.sub', pg_temp.lid(3)::text, true);
SELECT throws_ok($$SELECT public.update_character_lead_status(pg_temp.lid(30), 'closed')$$,
  '42501', 'lead_update_denied', 'The client retains the original denial reason');
SELECT set_config('request.jwt.claim.sub', pg_temp.lid(2)::text, true);
SELECT is((SELECT status FROM public.update_character_lead_status(pg_temp.lid(30), 'closed')),
  'closed', 'Admin writes remain exempt from operator leases and assignments');

RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
