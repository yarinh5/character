-- One server-issued capability per worker, independent of login sessions,
-- conversation ownership, allocation and the existing presence timeout.
CREATE TABLE private.operator_work_windows (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  window_token uuid NOT NULL,
  expires_at timestamptz NOT NULL
);
ALTER TABLE private.operator_work_windows ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.operator_work_windows FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.active_work_window_user_id()
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  _user_id uuid := auth.uid();
BEGIN
  IF _user_id IS NULL OR public.is_operator() IS NOT TRUE OR public.is_admin()
    OR private.current_actor_can_read_chat() IS NOT TRUE
    OR NOT EXISTS (
      SELECT 1 FROM public.operators o
      JOIN public.profiles p ON p.user_id = o.user_id
      WHERE o.user_id = _user_id AND o.is_active AND o.deleted_at IS NULL
        AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
    )
  THEN RETURN NULL; END IF;
  RETURN _user_id;
END;
$$;
REVOKE ALL ON FUNCTION private.active_work_window_user_id() FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.acquire_operator_work_window()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  _user_id uuid := private.active_work_window_user_id();
  _token uuid := gen_random_uuid();
BEGIN
  IF _user_id IS NULL THEN RAISE EXCEPTION 'operator_record_required'; END IF;
  INSERT INTO private.operator_work_windows AS lease (user_id, window_token, expires_at)
  VALUES (_user_id, _token, clock_timestamp() + interval '90 seconds')
  ON CONFLICT (user_id) DO UPDATE
    SET window_token = EXCLUDED.window_token, expires_at = clock_timestamp() + interval '90 seconds'
    WHERE lease.expires_at <= clock_timestamp();
  IF NOT FOUND THEN RETURN jsonb_build_object('acquired', false); END IF;
  RETURN jsonb_build_object('acquired', true, 'user_id', _user_id, 'window_token', _token);
END;
$$;

CREATE FUNCTION public.release_operator_work_window()
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  DELETE FROM private.operator_work_windows
  WHERE user_id = auth.uid()
    AND window_token::text = (nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-operator-window');
  RETURN FOUND;
END;
$$;
REVOKE ALL ON FUNCTION public.acquire_operator_work_window(), public.release_operator_work_window()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.acquire_operator_work_window(), public.release_operator_work_window()
  TO authenticated;

-- Keep this row locked until the protected write commits. A new owner cannot
-- take over while the previous owner's authorized transaction is in flight.
CREATE FUNCTION private.operator_work_window_allowed()
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  _expires_at timestamptz;
  _user_id uuid;
BEGIN
  -- This is an additional restriction, not authorization. Non-workers keep
  -- the original RPC/RLS decision (including its denial reason).
  IF public.is_admin() IS TRUE OR public.is_operator() IS NOT TRUE THEN RETURN true; END IF;
  _user_id := private.active_work_window_user_id();
  IF _user_id IS NULL THEN RETURN false; END IF;
  SELECT expires_at INTO _expires_at
  FROM private.operator_work_windows
  WHERE user_id = _user_id
    AND window_token::text = (nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-operator-window')
  FOR SHARE;
  RETURN FOUND AND _expires_at > clock_timestamp();
END;
$$;
REVOKE ALL ON FUNCTION private.operator_work_window_allowed() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION private.operator_work_window_allowed() TO authenticated;

-- Policies must filter rows even when evaluated before another policy. Only
-- protected RPCs translate a failed predicate into an explicit denial.
CREATE FUNCTION private.assert_operator_work_window()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF private.operator_work_window_allowed() IS TRUE THEN RETURN; END IF;
  IF private.active_work_window_user_id() IS NULL THEN
    RAISE EXCEPTION 'operator_record_required';
  END IF;
  RAISE EXCEPTION 'operator_work_window_required' USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION private.assert_operator_work_window() FROM PUBLIC, anon, authenticated, service_role;

-- Take the exclusive lock before checking time; never renew an expired token.
-- The original heartbeat and this renewal commit or roll back together.
CREATE FUNCTION private.renew_operator_work_window()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF auth.uid() IS NULL OR public.is_admin() IS TRUE THEN RETURN; END IF;
  -- The older heartbeat checks the operator row but not role revocation.
  IF public.is_operator() IS NOT TRUE THEN RAISE EXCEPTION 'operator_record_required'; END IF;
  PERFORM 1 FROM private.operator_work_windows WHERE user_id = auth.uid() FOR UPDATE;
  PERFORM private.assert_operator_work_window();
  UPDATE private.operator_work_windows SET expires_at = clock_timestamp() + interval '90 seconds'
  WHERE user_id = auth.uid();
END;
$$;
REVOKE ALL ON FUNCTION private.renew_operator_work_window() FROM PUBLIC, anon, authenticated, service_role;

-- Keep the existing bodies, signature grants and authority checks. Insert only
-- at the named PL/pgSQL entry points, after the writer barrier where required.
DO $migration$
DECLARE
  _target regprocedure;
  _body text;
  _definition text;
  _anchor text;
  _guard text;
  _barrier constant text := 'PERFORM private.acquire_handling_writer_barrier();';
BEGIN
  FOREACH _target IN ARRAY ARRAY[
    'public.set_conversation_presence(uuid,text,text,boolean,boolean)'::regprocedure,
    'public.set_conversation_presence(uuid,text,text,boolean,boolean,uuid)'::regprocedure,
    'public.touch_active_conversation(uuid,text)'::regprocedure,
    'public.touch_active_conversation(uuid,text,uuid)'::regprocedure,
    'public.leave_active_conversation(uuid,uuid)'::regprocedure,
    'public.mark_conversation_read(uuid,text)'::regprocedure,
    'public.mark_conversation_read(uuid,text,uuid)'::regprocedure,
    -- Claims, cycle release, all operator send modes (including retry), and media release.
    'private.assert_operator_can_send_base(uuid)'::regprocedure,
    -- Notes, customer info and conversation status.
    'private.assert_conversation_content_writer(uuid)'::regprocedure,
    'private.assert_operator_can_manage_conversation_media(uuid,boolean)'::regprocedure,
    -- The catalog also expires reservations.
    'public.get_operator_media_catalog(uuid)'::regprocedure,
    'public.operator_heartbeat()'::regprocedure,
    'public.acquire_conversation_lock(uuid)'::regprocedure,
    'public.release_conversation_lock(uuid)'::regprocedure,
    'public.expire_conversation_lock(uuid)'::regprocedure,
    'public.block_client_for_operator(uuid,text,text,uuid,text)'::regprocedure,
    'public.unblock_client_for_operator(uuid)'::regprocedure,
    'public.report_client_as_operator(uuid,text,text,uuid,text)'::regprocedure,
    'public.submit_operator_chat_report(uuid,uuid,text,text,uuid)'::regprocedure
  ] LOOP
    SELECT p.prosrc, pg_get_functiondef(p.oid) INTO STRICT _body, _definition
    FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
    WHERE p.oid = _target AND l.lanname = 'plpgsql' AND p.prosecdef;

    _anchor := CASE WHEN _target IN (
      'private.assert_operator_can_send_base(uuid)'::regprocedure,
      'private.assert_conversation_content_writer(uuid)'::regprocedure,
      'public.operator_heartbeat()'::regprocedure,
      'public.submit_operator_chat_report(uuid,uuid,text,text,uuid)'::regprocedure
    ) THEN _barrier ELSE 'BEGIN' END;
    IF strpos(_body, _anchor) = 0 OR strpos(_definition, _body) = 0
      OR (_anchor = _barrier AND _body !~ 'BEGIN[[:space:]]+PERFORM private\.acquire_handling_writer_barrier\(\);')
      OR (_anchor = 'BEGIN' AND strpos(_body, _barrier) > 0)
    THEN RAISE EXCEPTION 'unexpected_work_window_guard_target: %', _target; END IF;

    _guard := CASE
      WHEN _target = 'public.operator_heartbeat()'::regprocedure
        THEN 'PERFORM private.renew_operator_work_window();'
      ELSE 'PERFORM private.assert_operator_work_window();'
    END;
    EXECUTE overlay(_definition PLACING E'\n  ' || _guard
      FROM strpos(_definition, _body) + strpos(_body, _anchor) - 1 + length(_anchor) FOR 0);
  END LOOP;
END;
$migration$;

-- The legacy one-argument entry point is SQL, not PL/pgSQL.
CREATE OR REPLACE FUNCTION public.leave_active_conversation(_conversation_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM private.assert_operator_work_window();
  DELETE FROM public.user_active_conversations
  WHERE user_id = auth.uid() AND conversation_id = _conversation_id;
END;
$$;

-- Restrictive policies add a condition to existing direct grants, never an
-- alternative way to update the row. No SELECT or service workflows change.
CREATE POLICY operator_window_settings ON public.operators AS RESTRICTIVE FOR UPDATE TO authenticated
  USING ((SELECT private.operator_work_window_allowed()))
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_display_name ON public.profiles AS RESTRICTIVE FOR UPDATE TO authenticated
  USING ((SELECT private.operator_work_window_allowed()))
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_lock_create ON public.conversation_locks AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_lock_update ON public.conversation_locks AS RESTRICTIVE FOR UPDATE TO authenticated
  USING ((SELECT private.operator_work_window_allowed()))
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_read_create ON public.conversation_read_states AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_read_update ON public.conversation_read_states AS RESTRICTIVE FOR UPDATE TO authenticated
  USING ((SELECT private.operator_work_window_allowed()))
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_notify_read ON public.notifications AS RESTRICTIVE FOR UPDATE TO authenticated
  USING ((SELECT private.operator_work_window_allowed()))
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_notify_create ON public.notification_settings AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
CREATE POLICY operator_window_notify_update ON public.notification_settings AS RESTRICTIVE FOR UPDATE TO authenticated
  USING ((SELECT private.operator_work_window_allowed()))
  WITH CHECK ((SELECT private.operator_work_window_allowed()));
