-- Browser compatibility, not authorization. The request still passes through
-- JWT role selection, the original RPC, RLS and the recovery/ownership gates.
CREATE FUNCTION public.check_character_write_contract()
RETURNS void
LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated')
     AND current_setting('request.method', true) IN ('POST', 'PATCH', 'PUT', 'DELETE')
     AND (nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-client-info')
         IS DISTINCT FROM 'character-web/m250' THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'client_update_required';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.check_character_write_contract() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_character_write_contract() TO anon, authenticated, service_role;

-- Never replace a deployment's existing pre-request hook. PostgREST loads
-- this setting for the authenticator, then calls it as the requesting role.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_db_role_setting s
    CROSS JOIN LATERAL unnest(s.setconfig) setting
    WHERE s.setrole IN (0, 'authenticator'::regrole::oid)
      AND s.setdatabase IN (0, (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()))
      AND split_part(setting, '=', 1) = 'pgrst.db_pre_request'
      AND split_part(setting, '=', 2) NOT IN ('', 'public.check_character_write_contract')
  ) THEN
    RAISE EXCEPTION 'existing_postgrest_pre_request_hook_requires_review';
  END IF;
  EXECUTE format(
    'ALTER ROLE authenticator IN DATABASE %I SET pgrst.db_pre_request = %L',
    current_database(), 'public.check_character_write_contract'
  );
END;
$$;

NOTIFY pgrst, 'reload config';
