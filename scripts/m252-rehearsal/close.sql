-- Rehearsal only. Run via the isolated local admin socket, not a migration.
-- Finish this short setup before connecting the single migration/lock holder.
BEGIN;
SET LOCAL lock_timeout = '2s';
DO $only_local$
BEGIN
  IF current_database() <> 'cgate' OR inet_server_addr() IS NOT NULL
     OR current_setting('data_directory') <> '/scratch/pg'
     OR current_setting('cron.launch_active_jobs', true) IS DISTINCT FROM 'off'
     OR session_user <> 'supabase_admin' OR current_user <> 'supabase_admin' OR pg_is_in_recovery() THEN
    RAISE EXCEPTION 'offline cgate rehearsal only';
  END IF;
END $only_local$;
-- Lab only: let the non-superuser verify two private settings without
-- granting it general access to server configuration.
CREATE FUNCTION private.cx_m252_lab() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $proof$
  SELECT current_database()='cgate' AND current_setting('data_directory')='/scratch/pg'
    AND current_setting('cron.launch_active_jobs',true)='off'
    AND current_setting('listen_addresses')='127.0.0.1'
    AND current_setting('hba_file')='/scratch/local-only.hba'
$proof$;
REVOKE ALL ON FUNCTION private.cx_m252_lab() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION private.cx_m252_lab() TO postgres;
SET LOCAL ROLE postgres;

DO $check$
BEGIN
  IF (SELECT count(*) FROM supabase_migrations.schema_migrations) <> 117
     OR (SELECT max(version) FROM supabase_migrations.schema_migrations) <> '20261204103034'
     OR to_regprocedure('private.set_planned_maintenance(boolean)') IS NOT NULL
     OR EXISTS (
       SELECT FROM pg_db_role_setting s CROSS JOIN LATERAL unnest(s.setconfig) cfg
       WHERE s.setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database())
         AND s.setrole = 0 AND cfg LIKE 'default_transaction_read_only=%'
     )
     OR (SELECT count(*) FROM cron.job) <> 2
     OR (SELECT count(*) FROM cron.job WHERE active AND username = current_user
         AND jobname IN ('simulated-minute', 'simulated-history') AND command = 'SELECT 1') <> 2
     OR EXISTS (SELECT FROM cron.job_run_details WHERE end_time IS NULL)
     OR EXISTS (SELECT FROM pg_prepared_xacts WHERE database = current_database())
     OR EXISTS (SELECT FROM pg_stat_activity WHERE usename = 'cli_login_postgres')
     OR EXISTS (SELECT FROM storage.s3_multipart_uploads)
     OR EXISTS (SELECT FROM public.client_media_uploads
                WHERE finalized_at IS NULL AND upload_expires_at > now()) THEN
    RAISE EXCEPTION 'source, sessions, jobs or uploads not ready';
  END IF;
END $check$;

-- Only the short-lived migration login can write, after SET ROLE postgres.
-- Do not trust role names supplied in HTTP headers, GUC flags or application_name.
CREATE FUNCTION private.cx_m252_writer() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog AS $gate$
BEGIN
  IF session_user <> 'cli_login_postgres' OR current_user <> 'postgres'
     OR NOT pg_has_role(session_user, 'postgres', 'SET') THEN
    RAISE EXCEPTION USING ERRCODE = 'PT503', MESSAGE = 'cutover_closed';
  END IF;
  RETURN NULL;
END $gate$;
REVOKE ALL ON FUNCTION private.cx_m252_writer() FROM PUBLIC, anon, authenticated, service_role;

-- The DDL guard runs in the same transaction as each CREATE TABLE.
CREATE FUNCTION private.cx_m252_install_on_create() RETURNS event_trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog AS $ddl$
DECLARE t record;
BEGIN
  FOR t IN
    SELECT DISTINCT c.oid::regclass AS rel
    FROM pg_event_trigger_ddl_commands() e JOIN pg_class c ON c.oid = e.objid
    WHERE e.classid = 'pg_class'::regclass AND c.relkind IN ('r','p')
      AND e.schema_name IN ('public','private') AND NOT e.in_extension
  LOOP
    EXECUTE format('CREATE TRIGGER a_cx_m252_fence BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON %s
      FOR EACH STATEMENT EXECUTE FUNCTION private.cx_m252_writer()', t.rel);
  END LOOP;
END $ddl$;
REVOKE ALL ON FUNCTION private.cx_m252_install_on_create() FROM PUBLIC, anon, authenticated, service_role;
CREATE EVENT TRIGGER cx_m252_new_table ON ddl_command_end
  WHEN TAG IN ('CREATE TABLE','CREATE TABLE AS','SELECT INTO')
  EXECUTE FUNCTION private.cx_m252_install_on_create();

-- auth.users gets a guard instead of a long-held SHARE lock: four new
-- foreign keys reference it. Do not install any triggers in Storage.
DO $install$
DECLARE t record; n integer := 0;
BEGIN
  FOR t IN SELECT oid::regclass AS rel FROM pg_class
    WHERE (relnamespace IN ('public'::regnamespace, 'private'::regnamespace)
           AND relkind IN ('r','p')) OR oid = 'auth.users'::regclass
    ORDER BY oid
  LOOP
    EXECUTE format('CREATE TRIGGER a_cx_m252_fence BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON %s
      FOR EACH STATEMENT EXECUTE FUNCTION private.cx_m252_writer()', t.rel);
    n := n+1;
  END LOOP;
  IF n <> 116 THEN RAISE EXCEPTION 'unexpected initial guard count %', n; END IF;
END $install$;
SELECT cron.alter_job(jobid, active => false) FROM cron.job
  WHERE active AND username=current_user AND jobname IN ('simulated-minute','simulated-history')
  AND command='SELECT 1';
ALTER DATABASE cgate SET default_transaction_read_only = on;
COMMIT;
