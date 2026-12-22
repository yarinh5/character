-- Observation only: zero activity is not evidence of a write freeze.
-- Use on the approved hosted M223 target, never to switch a gate or a job.
-- Include existing clients, independent Storage writers and external jobs
-- in the operational checks; not all of them are visible to PostgreSQL.
with message_partitions as (
  select pg_get_expr(c.relpartbound, c.oid) as bounds
  from pg_catalog.pg_inherits i
  join pg_catalog.pg_class c on c.oid = i.inhrelid
  where i.inhparent = 'realtime.messages'::regclass
), daily as (
  select (regexp_match(bounds, 'FROM [(]''([^'']+)''[)]'))[1]::timestamptz as starts,
         (regexp_match(bounds, 'TO [(]''([^'']+)''[)]'))[1]::timestamptz as ends
  from message_partitions where bounds like 'FOR VALUES FROM%'
)
select
  now() at time zone 'UTC' as observed_utc,
  (select count(*) from auth.sessions where not_after is null or not_after>now()) as sessions_not_past_expiry,
  (select count(*) from realtime.subscription) as realtime_subscriptions,
  (select count(*) from daily where starts <= now() and now() < ends) as current_realtime_partitions,
  (select max(ends) at time zone 'UTC' from daily) as realtime_upper_bound_utc,
  (select count(*) from message_partitions where bounds = 'DEFAULT') as default_partitions,
  (select count(*) from pg_stat_activity where datname=current_database() and backend_type='client backend' and pid<>pg_backend_pid() and xact_start is not null) as other_open_tx,
  (select count(*) from pg_prepared_xacts where database=current_database()) as prepared_tx,
  (select count(*) from pg_locks where not granted and database=(select oid from pg_database where datname=current_database())) as waiting_locks,
  (select count(*) from cron.job where active) as enabled_jobs,
  (select count(*) from cron.job_run_details where end_time is null and status in ('starting','running','connecting','sending')) as running_jobs,
  (select count(*) from storage.s3_multipart_uploads) as multipart_uploads,
  (select count(*) from public.conversation_handling_cycles where ended_at is null) as active_cycles,
  (select count(*) from public.operators where last_seen_at>now()-interval '5 minutes') as recent_operators,
  (select count(*) from public.messages where created_at >now()-interval '24 hours') as messages_24h,
  (select count(*) from public.credit_transactions where created_at>now()-interval '24 hours') as credits_24h,
  (select count(*) from auth.users where last_sign_in_at>now()-interval '24 hours') as auth_24h,
  (select count(*) from public.client_media_uploads where finalized_at is null and upload_expires_at>now()) as open_upload_intents,
  -- These are activity indicators, not an inventory of outstanding signed URLs.
  (select count(*) from storage.objects where greatest(created_at, updated_at) > now() - interval '2 hours') as objects_touched_2h,
  (select count(*) from public.client_media_uploads where created_at > now() - interval '2 hours') as client_intents_2h,
  (select count(*) from public.character_media_assets where created_at > now() - interval '2 hours') as character_rows_2h,
  (select count(*) from public.stickers where created_at > now() - interval '2 hours') as sticker_rows_2h,
  (select count(*) from pg_class c where c.relkind in ('r','p') and c.relnamespace in ('public'::regnamespace,'private'::regnamespace) and not exists(select from pg_depend d where d.classid='pg_class'::regclass and d.objid=c.oid and d.deptype='e')) as target_relations,
  (select count(*) from pg_trigger where tgname in ('guard_planned_maintenance','a_cx_freeze','a_cx_m252_fence')) as guard_triggers,
  to_regprocedure('private.set_planned_maintenance(boolean)') is not null as has_pause,
  private.recovery_business_open() as recovery_open,
  (select count(*) from pg_stat_activity where usename like 'cli\_login\_%' escape '\') as cli_sessions;
