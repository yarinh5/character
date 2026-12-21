BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT plan(9);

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
SELECT lives_ok('SELECT public.check_character_write_contract()', 'current client passes version check');
SET LOCAL ROLE anon;
SET LOCAL request.headers = '{}';
SELECT throws_ok('SELECT public.check_character_write_contract()', 'PT409', 'client_update_required', 'anonymous RPC cannot omit the protocol');
SET LOCAL ROLE service_role;
SELECT lives_ok('SELECT public.check_character_write_contract()', 'internal service RPC is not a browser');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
