-- Parallel heartbeats previously picked each other's operators with SKIP
-- LOCKED and then waited for their own row in the final presence UPDATE.
-- Keep the stale sweep's conversation-first order. Reserve only our own
-- row before taking any additional nonblocking allocation locks.
DO $migration$
DECLARE
  _heartbeat text := pg_get_functiondef('public.operator_heartbeat()'::regprocedure);
  _allocator text := pg_get_functiondef('private.allocate_new_conversations(integer,uuid)'::regprocedure);
  _allocation constant text := '_allocated_count := private.allocate_new_conversations(50, _operator_id);';
  _reserve constant text := $reserve$PERFORM 1 FROM public.operators
  WHERE id = _operator_id AND user_id = _user_id
    AND is_active IS TRUE AND deleted_at IS NULL
  FOR NO KEY UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'operator_record_required'; END IF;

  $reserve$;
BEGIN
  IF array_length(string_to_array(_heartbeat, _allocation), 1) IS DISTINCT FROM 2
     OR _heartbeat NOT LIKE '%private.return_stale_work_items_to_new(_operator_id);%private.allocate_new_conversations(50, _operator_id);%UPDATE public.operators%'
     OR _allocator NOT LIKE '%FOR UPDATE OF conversation SKIP LOCKED%'
     OR _allocator NOT LIKE '%FOR UPDATE OF operator SKIP LOCKED%' THEN
    RAISE EXCEPTION 'unexpected_heartbeat_allocation_contract';
  END IF;
  EXECUTE replace(_heartbeat, _allocation, _reserve || _allocation);
END;
$migration$;
