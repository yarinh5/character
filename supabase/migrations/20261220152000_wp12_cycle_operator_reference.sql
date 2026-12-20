-- A stale sweep can finish several cycles while a send references the same
-- operators in another order via analytics_events. Serialize writers, not
-- FK checks: cycle completion can change presence, never either unique key.
DO $migration$
DECLARE
  _definition text := pg_get_functiondef(
    'private.finish_handling_cycle(uuid,uuid,text,timestamp with time zone,uuid)'::regprocedure
  );
  _lock constant text := $pattern$(FROM public\.operators operator\s+WHERE operator\.id = _cycle\.operator_id\s+)FOR UPDATE;$pattern$;
BEGIN
  IF regexp_count(_definition, _lock) IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'unexpected_cycle_operator_lock';
  END IF;

  EXECUTE regexp_replace(_definition, _lock, $replacement$\1FOR NO KEY UPDATE;$replacement$);
END;
$migration$;
