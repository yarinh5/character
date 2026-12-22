-- The controller must independently fence service ingress and prove recovery.
-- An idle snapshot or read-only default is not an admission barrier.
WITH partitions AS (
  SELECT pg_get_expr(c.relpartbound, c.oid) AS bounds
  FROM pg_catalog.pg_inherits i JOIN pg_catalog.pg_class c ON c.oid=i.inhrelid
  WHERE i.inhparent='realtime.messages'::regclass
), daily AS (
  SELECT (regexp_match(bounds, 'FROM [(]''([^'']+)''[)]'))[1]::timestamptz AS starts,
         (regexp_match(bounds, 'TO [(]''([^'']+)''[)]'))[1]::timestamptz AS ends
  FROM partitions WHERE bounds LIKE 'FOR VALUES FROM%'
)
SELECT pg_backend_pid(), pg_current_xact_id(), session_user, current_user
FROM pg_database d
WHERE d.datname=current_database() AND NOT d.datallowconn
  AND current_database()='cgate' AND inet_server_addr()='127.0.0.1'::inet
  AND private.cx_m252_lab() IS TRUE
  AND (SELECT usename FROM pg_stat_activity WHERE pid=pg_backend_pid())=session_user
  AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname=current_user)
  AND current_setting('TimeZone') IN ('UTC','Etc/UTC')
  AND current_setting('transaction_read_only')='off' AND NOT pg_is_in_recovery()
  AND (SELECT count(*) FROM daily WHERE starts<=clock_timestamp() AND ends>clock_timestamp())=1
  AND NOT EXISTS (SELECT FROM pg_stat_activity WHERE datid=d.oid AND pid<>pg_backend_pid()
                  AND (backend_type='client backend' OR backend_type IS NULL))
  AND NOT EXISTS (SELECT FROM pg_prepared_xacts WHERE database=current_database())
  AND NOT EXISTS (SELECT FROM pg_locks WHERE database=d.oid AND NOT granted)
  AND NOT EXISTS (SELECT FROM cron.job WHERE active)
  AND NOT EXISTS (SELECT FROM cron.job_run_details WHERE end_time IS NULL)
  AND NOT EXISTS (SELECT FROM storage.s3_multipart_uploads)
  AND NOT EXISTS (SELECT FROM public.client_media_uploads
                  WHERE finalized_at IS NULL AND upload_expires_at>clock_timestamp())
  AND (SELECT count(DISTINCT relation) FROM pg_locks l JOIN pg_class c ON l.relation=c.oid
       WHERE l.database=d.oid AND l.pid=pg_backend_pid() AND l.granted AND l.mode='ShareLock'
         AND c.relnamespace IN ('auth'::regnamespace,'storage'::regnamespace))=32
  AND NOT EXISTS (
    SELECT FROM pg_class c WHERE (
      (c.relnamespace IN ('public'::regnamespace,'private'::regnamespace) AND c.relkind IN ('r','p'))
      OR c.oid='auth.users'::regclass
    ) AND NOT EXISTS (
      SELECT FROM pg_trigger g WHERE g.tgrelid=c.oid AND g.tgenabled='O'
        AND g.tgname='a_cx_m252_fence' AND g.tgfoid='private.cx_m252_writer()'::regprocedure
    )
  )
  AND (SELECT count(*) FROM pg_trigger WHERE tgfoid='private.cx_m252_writer()'::regprocedure
       AND tgname='a_cx_m252_fence' AND tgenabled='O')=:guards;
