-- The holder must remain connected until the handoff. No writes here.
-- Fail instead of waiting if an upload or auth transaction is already writing.
BEGIN READ WRITE;
DO $only_local$
BEGIN
  IF current_database() <> 'cgate' OR inet_server_addr() IS DISTINCT FROM '127.0.0.1'::inet
     OR private.cx_m252_lab() IS DISTINCT FROM true
     OR session_user <> 'cli_login_postgres' OR current_user <> 'postgres'
     OR (SELECT usename FROM pg_stat_activity WHERE pid=pg_backend_pid()) IS DISTINCT FROM session_user
     OR pg_is_in_recovery() THEN
    RAISE EXCEPTION 'offline cgate rehearsal only';
  END IF;
END $only_local$;
DO $lock$
DECLARE t record; n integer := 0;
BEGIN
  IF (SELECT count(*) FROM pg_trigger WHERE tgfoid = 'private.cx_m252_writer()'::regprocedure AND tgenabled='O')
       IS DISTINCT FROM (SELECT CASE count(*) WHEN 117 THEN 116 WHEN 146 THEN 123 END
                         FROM supabase_migrations.schema_migrations)
     OR EXISTS (
       SELECT FROM pg_class c WHERE c.relnamespace IN ('public'::regnamespace, 'private'::regnamespace)
       AND c.relkind IN ('r','p') AND NOT EXISTS (
         SELECT FROM pg_trigger g WHERE g.tgrelid=c.oid AND g.tgenabled='O'
         AND g.tgfoid='private.cx_m252_writer()'::regprocedure
       )
     )
     OR EXISTS (SELECT FROM cron.job WHERE active)
     OR EXISTS (SELECT FROM cron.job_run_details WHERE end_time IS NULL) THEN
    RAISE EXCEPTION 'fence or cron pause missing';
  END IF;
  FOR t IN SELECT c.oid::regclass AS rel FROM pg_class c
    JOIN pg_namespace s ON s.oid = c.relnamespace
    WHERE c.relkind IN ('r','p') AND (
      (s.nspname = 'auth' AND c.relname NOT IN ('users','schema_migrations'))
      OR (s.nspname = 'storage' AND c.relname NOT IN ('migrations','buckets_vectors','vector_indexes'))
    ) ORDER BY c.oid
  LOOP
    EXECUTE format('LOCK TABLE %s IN SHARE MODE NOWAIT',t.rel);
    n := n+1;
  END LOOP;
  IF n <> 32 THEN RAISE EXCEPTION 'unexpected lock count %',n; END IF;
END $lock$;
-- Do not COMMIT, ROLLBACK or close the connection in the middle of the rehearsal.
SELECT pg_backend_pid() AS holder_pid;
