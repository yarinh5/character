-- SELECT only. On the fenced connection, before M224, immediately before
-- M238 and before COMMIT, require exactly one result with can_continue=true.
-- Bind the original table digest from the authenticated preliminary archive,
-- never from a new live sample. The approved source contained one expired row.
-- If absent at the first check, require it to stay absent ("absent" mode).
-- The row is never removed here. The existing notification function may
-- expire it inside the upgrade. Fail closed on drift, even another stale row.
WITH presence AS (
  SELECT count(*) AS total,
         count(*) FILTER (WHERE v.expires_at < statement_timestamp()) AS expired,
         encode(sha256(convert_to(coalesce(string_agg(
           encode(sha256(convert_to(to_jsonb(v)::text, 'UTF8')), 'hex'),
           '' ORDER BY v.user_id, v.conversation_id
         ), ''), 'UTF8')), 'hex') AS digest
  FROM public.user_active_conversations v
)
SELECT total, expired,
       coalesce(
         NOT row_security_active('public.user_active_conversations'::regclass)
         AND current_setting('TimeZone') IN ('UTC', 'Etc/UTC')
         AND :'original_digest' ~ '^[0-9a-f]{64}$'
         AND :'expected' IN ('original-or-absent', 'absent')
         AND (total = 0 OR (
           :'expected' = 'original-or-absent' AND total = 1 AND expired = 1
           AND digest = :'original_digest'
         )), false
       ) AS can_continue
FROM presence;
