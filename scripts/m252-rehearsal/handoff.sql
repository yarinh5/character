-- Local rehearsal: restore only our reversible gate. There is no data cleanup.
-- Run on the lock holder itself. A partial upgrade stays closed.

-- A client in autocommit mode may keep executing after a failed statement.
-- Keep every release operation inside the same guarded statement.
DO $handoff$
DECLARE n integer; tip text; m integer; t record;
BEGIN
  SET LOCAL lock_timeout = '2s';
  IF current_database() <> 'cgate' OR inet_server_addr() IS DISTINCT FROM '127.0.0.1'::inet
     OR private.cx_m252_lab() IS DISTINCT FROM true
     OR current_user <> 'postgres' OR session_user <> 'cli_login_postgres'
     OR (SELECT usename FROM pg_stat_activity WHERE pid=pg_backend_pid()) IS DISTINCT FROM session_user
     OR (SELECT datallowconn FROM pg_database WHERE datname=current_database()) IS DISTINCT FROM false
     OR EXISTS (SELECT FROM pg_stat_activity WHERE datname=current_database()
                AND (backend_type='client backend' OR backend_type IS NULL) AND pid<>pg_backend_pid()) THEN
    RAISE EXCEPTION 'offline migration holder only';
  END IF;
  SELECT count(*), max(version) INTO n, tip FROM supabase_migrations.schema_migrations;
  IF n=117 AND tip='20261204103034' THEN
    m := 116;
  ELSIF n=146 AND tip='20261221120000' THEN
    m := 123;
    IF public.get_character_write_state() IS DISTINCT FROM
      '{"paused":true,"contract":"character-web/m252"}'::jsonb THEN
      RAISE EXCEPTION 'M252 must remain paused';
    END IF;
  ELSE
    RAISE EXCEPTION 'incomplete migration history; remain closed';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgfoid = 'private.cx_m252_writer()'::regprocedure
      AND tgname='a_cx_m252_fence' AND tgenabled='O') <> m
     OR (SELECT count(*) FROM cron.job) <> 2
     OR (SELECT count(*) FROM cron.job WHERE NOT active AND username=current_user
        AND jobname IN ('simulated-minute','simulated-history') AND command='SELECT 1') <> 2
     OR EXISTS (SELECT FROM pg_stat_activity WHERE usename='cli_login_postgres' AND pid<>pg_backend_pid())
     OR EXISTS (SELECT FROM pg_locks WHERE database=(SELECT oid FROM pg_database WHERE datname=current_database()) AND NOT granted)
     OR NOT EXISTS (
       SELECT l.pid FROM pg_locks l JOIN pg_class c ON l.relation=c.oid
       WHERE l.database=(SELECT oid FROM pg_database WHERE datname=current_database())
         AND c.relnamespace IN ('auth'::regnamespace,'storage'::regnamespace)
         AND l.granted AND l.mode='ShareLock' AND l.pid=pg_backend_pid()
       GROUP BY l.pid HAVING count(DISTINCT l.relation)=32
     ) THEN
    RAISE EXCEPTION 'gate coverage, holder, waiters or Cron changed; remain closed';
  END IF;
  DROP EVENT TRIGGER cx_m252_new_table;
  FOR t IN SELECT tgrelid::regclass AS rel FROM pg_trigger
    WHERE tgfoid='private.cx_m252_writer()'::regprocedure AND tgname='a_cx_m252_fence'
    ORDER BY tgrelid LOOP
    EXECUTE format('DROP TRIGGER a_cx_m252_fence ON %s', t.rel);
  END LOOP;
  DROP FUNCTION private.cx_m252_install_on_create();
  DROP FUNCTION private.cx_m252_writer();
  -- The initial absence of a database override was checked before installation.
  ALTER DATABASE cgate RESET default_transaction_read_only;
  PERFORM cron.alter_job(jobid, active => true)
    FROM cron.job WHERE NOT active AND username=current_user
      AND jobname IN ('simulated-minute','simulated-history') AND command='SELECT 1';
END $handoff$;
COMMIT;
