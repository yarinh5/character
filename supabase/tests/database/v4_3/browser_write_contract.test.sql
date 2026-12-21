BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(20);

SELECT ok(EXISTS (
  SELECT 1 FROM pg_catalog.pg_db_role_setting s
  WHERE s.setrole = 'authenticator'::regrole::oid
    AND s.setdatabase = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
    AND 'pgrst.db_pre_request=public.check_character_write_contract' = ANY(s.setconfig)
), 'PostgREST checks the contract on this database');

SET LOCAL ROLE authenticated;
SET LOCAL request.method = 'POST';
SET LOCAL request.headers = '{}';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT409', 'client_update_required', 'missing protocol');
SET LOCAL request.headers = '{"x-client-info":"supabase-js-web/2"}';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT409', 'client_update_required', 'legacy RPC');
SET LOCAL request.method = 'PATCH';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT409', 'client_update_required', 'legacy update');
SET LOCAL request.method = 'DELETE';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT409', 'client_update_required', 'legacy delete');
SET LOCAL request.method = 'GET';
SELECT lives_ok('SELECT public.check_character_write_contract()', 'read-only HTTP remains available');
SET LOCAL request.method = 'POST';
SET LOCAL request.headers = '{"x-client-info":"character-web/m250"}';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT409', 'client_update_required', 'former release fails on the existing session');
SET LOCAL request.headers = '{"x-client-info":"character-web/m252"}';
SELECT lives_ok('SELECT public.check_character_write_contract()', 'current client passes version check');
SET LOCAL ROLE anon;
SET LOCAL request.headers = '{}';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT409', 'client_update_required', 'anonymous RPC cannot omit the protocol');
SET LOCAL ROLE service_role;
SELECT lives_ok('SELECT public.check_character_write_contract()', 'internal service RPC is not a browser');
RESET ROLE;
SELECT ok(NOT has_function_privilege('authenticated','private.set_planned_maintenance(boolean)','EXECUTE')
  AND NOT has_function_privilege('service_role','private.set_planned_maintenance(boolean)','EXECUTE'),
  'No application or service role can release maintenance');
SELECT is(public.get_character_write_state(), '{"paused":false,"contract":"character-web/m252"}'::jsonb, 'Contract is discoverable');
SELECT private.set_planned_maintenance(true);
SELECT is(public.get_character_write_state()->>'paused', 'true', 'Maintenance can be observed without a write');
SET LOCAL ROLE authenticated;
SET LOCAL request.headers = '{"x-client-info":"character-web/m252"}';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT503', 'planned_maintenance', 'Existing HTTP session cannot write');
SET LOCAL request.method = 'GET';
SELECT lives_ok('SELECT public.check_character_write_contract()', 'State reads still work');
RESET ROLE;
SELECT throws_ok('UPDATE public.profiles SET status=status WHERE false','PT503','planned_maintenance','Statement barrier also covers direct writes');
SELECT throws_ok('DELETE FROM public.messages WHERE false','PT503','planned_maintenance','Statement barrier covers deletes');
SELECT throws_ok('INSERT INTO public.notifications SELECT * FROM public.notifications LIMIT 0','PT503','planned_maintenance','Statement barrier covers inserts');
SELECT private.set_planned_maintenance(false);
SELECT lives_ok('UPDATE public.profiles SET status=status WHERE false', 'Explicit release permits writes');
SELECT is(public.get_character_write_state()->>'paused','false','Maintenance is released');
SELECT * FROM finish();
ROLLBACK;
