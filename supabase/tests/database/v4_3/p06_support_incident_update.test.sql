BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(9);

INSERT INTO auth.users(id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
VALUES ('00000000-0000-4000-8000-000000086201', 'authenticated', 'authenticated', 'incident-update-admin@example.invalid', 'x', now(), '{}', '{}', now(), now());
INSERT INTO public.user_roles(user_id, role)
VALUES ('00000000-0000-4000-8000-000000086201', 'admin');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SET LOCAL "request.jwt.claim.sub" = '00000000-0000-4000-8000-000000086201';

SELECT id AS incident_id FROM public.admin_create_support_incident(
  'outage', 'critical', 'Synthetic update regression', 'Synthetic incident, no external delivery.',
  NULL, ARRAY[]::uuid[], '00000000-0000-4000-8000-000000086202'
)
\gset

SELECT lives_ok(format($q$SELECT public.admin_update_support_incident(%L, 1, 'acknowledged', auth.uid(), 'Acknowledged by operator')$q$, :'incident_id'), 'admin acknowledges an open incident using version 1');
SELECT ok(EXISTS(SELECT 1 FROM public.support_incidents WHERE id = :'incident_id' AND status = 'acknowledged'
  AND owner_admin_id = auth.uid() AND version = 2 AND acknowledged_at IS NOT NULL AND resolved_at IS NULL), 'acknowledgment updates only its timestamp and increments version');
SELECT coalesce(acknowledged_at::text, 'missing') AS first_ack FROM public.support_incidents WHERE id = :'incident_id' \gset

SELECT throws_ok(format($q$SELECT public.admin_update_support_incident(%L, 1, 'resolved', auth.uid(), 'Stale update')$q$, :'incident_id'), 'expected_version_mismatch', 'a stale version cannot resolve the incident');
SELECT lives_ok(format($q$SELECT public.admin_update_support_incident(%L, 2, 'resolved', auth.uid(), 'Resolved by operator')$q$, :'incident_id'), 'admin resolves the incident using version 2');
SELECT ok(EXISTS(SELECT 1 FROM public.support_incidents WHERE id = :'incident_id' AND status = 'resolved' AND version = 3
  AND acknowledged_at::text = :'first_ack' AND resolved_at IS NOT NULL AND resolved_at >= acknowledged_at), 'resolution preserves acknowledgment and saves a distinct status timestamp');
SELECT is((SELECT array_agg(action ORDER BY action) FROM public.support_incident_actions WHERE incident_id = :'incident_id'),
  ARRAY['Acknowledged by operator', 'Resolved by operator'], 'only accepted updates add action records');
SELECT is((SELECT count(*) FROM public.audit_logs WHERE entity_id = :'incident_id' AND action = 'support.incident.updated'
  AND actor_user_id = auth.uid()), 2::bigint, 'only accepted updates add audit records');

SELECT lives_ok(format($q$SELECT public.admin_update_support_incident(%L, 3, 'open', auth.uid(), NULL)$q$, :'incident_id'), 'admin can reopen the resolved incident using version 3');
SELECT ok(EXISTS(SELECT 1 FROM public.support_incidents WHERE id = :'incident_id' AND status = 'open' AND version = 4
  AND acknowledged_at::text = :'first_ack' AND resolved_at IS NULL), 'reopening preserves acknowledgment and clears only the resolution timestamp');

RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
