-- A lock write also writes analytics with FKs to the conversation and
-- operator. Serialize with sends/handovers on the parent, never a child
-- lock first. A UI action must not sweep unrelated chats.
CREATE FUNCTION private.expire_chat_lock_for_writer(_conversation_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $function$
BEGIN
  PERFORM 1 FROM public.conversations WHERE id = _conversation_id FOR UPDATE;
  UPDATE public.conversation_locks
  SET released_at = clock_timestamp(), released_by_user_id = NULL, release_reason = 'timeout'
  WHERE conversation_id = _conversation_id AND released_at IS NULL AND expires_at <= clock_timestamp();
  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION private.expire_chat_lock_for_writer(uuid) FROM PUBLIC, anon, authenticated;

-- Keep the service sweep, process candidates in a stable order and
-- recheck expiry after waiting for any concurrent renewal.
CREATE OR REPLACE FUNCTION public.cleanup_expired_conversation_locks()
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $function$
DECLARE
  _id uuid;
  _count integer := 0;
BEGIN
  FOR _id IN
    SELECT conversation_id FROM public.conversation_locks
    WHERE released_at IS NULL AND expires_at <= clock_timestamp()
    ORDER BY conversation_id
  LOOP
    IF private.expire_chat_lock_for_writer(_id) THEN
      _count := _count + 1;
    END IF;
  END LOOP;
  RETURN _count;
END;
$function$;

DO $migration$
DECLARE
  _release text := pg_get_functiondef('public.release_conversation_lock(uuid)'::regprocedure);
  _expire text := pg_get_functiondef('public.expire_conversation_lock(uuid)'::regprocedure);
  _send text := pg_get_functiondef('private.assert_operator_can_send_conversation_message(uuid)'::regprocedure);
  _media text := replace(pg_get_functiondef('private.assert_operator_can_manage_conversation_media(uuid,boolean)'::regprocedure), E'\r\n', E'\n');
  _scoped constant text := 'PERFORM private.expire_chat_lock_for_writer(_conversation_id);';
  _access constant text := 'IF NOT private.can_user_read_conversation(_conversation_id, auth.uid())';
  _before_media constant text := E'IF _manage_conversation_lock THEN\n    PERFORM public.cleanup_expired_conversation_locks();\n  END IF;';
  _media_lock constant text := 'IF _concurrency_mode = ''lock'' THEN';
  _open text := replace(pg_get_functiondef('public.acquire_conversation_lock(uuid)'::regprocedure), E'\r\n', E'\n');
  _incoming text := replace(pg_get_functiondef('private.upsert_conversation_work_item_from_client_message()'::regprocedure), E'\r\n', E'\n');
  _sweep constant text := 'PERFORM public.cleanup_expired_conversation_locks();';
  _parent constant text := 'WHERE id = _conversation_id;';
  _lock_read constant text := E'SELECT *\n  INTO _lock\n  FROM public.conversation_locks';
  _insert constant text := 'INSERT INTO public.conversation_work_items (';
BEGIN
  IF array_length(string_to_array(_open, _sweep), 1) IS DISTINCT FROM 2
     OR array_length(string_to_array(_open, _parent), 1) IS DISTINCT FROM 2
     OR array_length(string_to_array(_open, _lock_read), 1) IS DISTINCT FROM 2
     OR _open NOT LIKE '%private.assert_operator_work_window();%INTO _conversation%WHERE id = _conversation_id;%operator_not_assigned_to_character%INTO _lock%'
     OR array_length(string_to_array(_incoming, _insert), 1) IS DISTINCT FROM 2
     OR _incoming NOT LIKE '%INTO _active_operator_id, _active_started_at%cycle.ended_at IS NULL%INSERT INTO public.conversation_work_items (%' THEN
    RAISE EXCEPTION 'unexpected_conversation_ownership_contract';
  END IF;

  IF array_length(string_to_array(_release, _sweep), 1) IS DISTINCT FROM 2
     OR array_length(string_to_array(_expire, _access), 1) IS DISTINCT FROM 2
     OR array_length(string_to_array(_send, _sweep), 1) IS DISTINCT FROM 2
     OR array_length(string_to_array(_media, _before_media), 1) IS DISTINCT FROM 2
     OR array_length(string_to_array(_media, _media_lock), 1) IS DISTINCT FROM 2
     OR _media NOT LIKE '%INTO _conversation%FOR UPDATE;%operator_not_assigned_to_character%IF _concurrency_mode = ''lock'' THEN%' THEN
    RAISE EXCEPTION 'unexpected_conversation_lock_writer_contract';
  END IF;

  EXECUTE replace(_release, _sweep, _scoped);
  EXECUTE replace(_expire, _access, E'PERFORM 1 FROM public.conversations WHERE id = _conversation_id FOR UPDATE;\n  ' || _access);
  EXECUTE replace(_send, _sweep, _scoped);
  _media := replace(_media, _before_media, '');
  EXECUTE replace(_media, _media_lock, 'IF _manage_conversation_lock THEN ' || _scoped || E' END IF;\n\n  ' || _media_lock);

  _open := replace(_open, _sweep, '');
  _open := replace(_open, _parent, 'WHERE id = _conversation_id FOR UPDATE;');
  EXECUTE replace(_open, _lock_read, _scoped || E'\n  _now := clock_timestamp();\n  ' || _lock_read);

  -- The message preparation trigger already holds the conversation lock.
  -- A legacy answered conversation can still point to its last closed cycle.
  -- Only repair that pointer when a new client request actually arrives.
  EXECUTE replace(_incoming, _insert, $sql$IF _active_operator_id IS NULL AND _conversation.assigned_operator_id IS NOT NULL THEN
    UPDATE public.conversations c
    SET assigned_operator_id = NULL, late_claim_expires_at = NULL, updated_at = clock_timestamp()
    WHERE c.id = _conversation.id
      AND c.assigned_operator_id = _conversation.assigned_operator_id
      AND NOT EXISTS (
        SELECT 1 FROM public.conversation_work_items w
        WHERE w.conversation_id = c.id AND w.status IN ('assigned', 'in_progress')
      )
      AND (
        SELECT h.operator_id = c.assigned_operator_id AND h.ended_at IS NOT NULL
          AND w.status = 'closed' AND w.conversation_id = c.id
        FROM public.conversation_handling_cycles h
        LEFT JOIN public.conversation_work_items w ON w.id = h.work_item_id
        WHERE h.conversation_id = c.id
        ORDER BY h.started_at DESC, h.id DESC
        LIMIT 1
      );
  END IF;

  $sql$ || _insert);
END;
$migration$;
