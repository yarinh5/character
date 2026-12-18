-- Releasing a window must end its owner's presence in the same transaction.
-- A late release cannot mark a replacement window offline.
CREATE OR REPLACE FUNCTION public.release_operator_work_window()
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp AS $$
DECLARE
  _owner uuid;
BEGIN
  DELETE FROM private.operator_work_windows
  WHERE user_id = auth.uid()
    AND window_token::text = (nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-operator-window')
  RETURNING user_id INTO _owner;
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE public.operators SET presence_status = 'offline'
  WHERE user_id = _owner AND presence_status <> 'offline';
  RETURN true;
END;
$$;

-- PostgREST supplies a per-window header, whereas Postgres Changes evaluates
-- SELECT policies with the subscriber's JWT claims, without HTTP headers.
ALTER TABLE private.operator_work_windows ADD COLUMN auth_session_id text;

CREATE OR REPLACE FUNCTION public.acquire_operator_work_window()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp AS $$
DECLARE
  _user_id uuid := private.active_work_window_user_id();
  _token uuid := gen_random_uuid();
BEGIN
  IF _user_id IS NULL THEN RAISE EXCEPTION 'operator_record_required'; END IF;
  INSERT INTO private.operator_work_windows AS lease (user_id, window_token, expires_at, auth_session_id)
  VALUES (_user_id, _token, clock_timestamp() + interval '90 seconds', nullif(auth.jwt()->>'session_id',''))
  ON CONFLICT (user_id) DO UPDATE
    SET window_token = EXCLUDED.window_token,
        acquisition_order = EXCLUDED.acquisition_order,
        expires_at = EXCLUDED.expires_at,
        auth_session_id = EXCLUDED.auth_session_id
    WHERE lease.acquisition_order < EXCLUDED.acquisition_order;
  IF NOT FOUND THEN RETURN jsonb_build_object('acquired', false); END IF;
  RETURN jsonb_build_object('acquired', true, 'user_id', _user_id, 'window_token', _token);
END;
$$;

CREATE FUNCTION private.current_staff_read_window()
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO pg_catalog, pg_temp AS $$
DECLARE
  _headers jsonb := nullif(current_setting('request.headers', true), '')::jsonb;
  _session text := nullif(auth.jwt()->>'session_id','');
BEGIN
  -- Additional restriction only. Existing client, admin and role gates still apply.
  IF public.is_admin() OR NOT public.is_operator() THEN RETURN true; END IF;
  RETURN EXISTS (
    SELECT FROM private.operator_work_windows w
    WHERE w.user_id = private.active_work_window_user_id()
      AND w.expires_at > statement_timestamp()
      AND w.auth_session_id IS NOT DISTINCT FROM _session
      AND CASE WHEN _headers IS NULL THEN _session IS NOT NULL
               ELSE w.window_token::text = (_headers->>'x-operator-window') END
  );
END;
$$;
REVOKE ALL ON FUNCTION private.current_staff_read_window() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION private.current_staff_read_window() TO authenticated;

DO $reads$
DECLARE
  _relation text;
  _proc regprocedure;
  _before text;
  _after text;
BEGIN
  FOREACH _relation IN ARRAY ARRAY[
    'conversations', 'messages', 'message_attachments', 'internal_notes',
    'customer_info_entries', 'customer_info_shared_updates', 'conversation_locks',
    'operator_point_wallets'
  ] LOOP
    EXECUTE format('CREATE POLICY "Current worker window reads" ON public.%I AS RESTRICTIVE
      FOR SELECT TO authenticated USING ((SELECT private.current_staff_read_window()))', _relation);
  END LOOP;

  -- Keep the canonical deletion, assignment, and recovery predicates intact.
  FOREACH _proc IN ARRAY ARRAY[
    'private.customer_info_visible(uuid,uuid)'::regprocedure,
    'private.can_user_read_conversation(uuid,uuid)'::regprocedure
  ] LOOP
    _before := pg_get_functiondef(_proc);
    _after := replace(_before, 'AND private.recovery_business_open()',
      'AND private.recovery_business_open() AND private.current_staff_read_window()');
    IF _before = _after THEN RAISE EXCEPTION 'unexpected read predicate: %', _proc; END IF;
    EXECUTE _after;
  END LOOP;

  FOREACH _proc IN ARRAY ARRAY[
    'public.get_operator_new_queue()'::regprocedure,
    'public.get_operator_online_candidates(jsonb)'::regprocedure,
    'private.get_operator_online_context(uuid[])'::regprocedure,
    'public.get_operator_conversation_responsibility(uuid)'::regprocedure
  ] LOOP
    _before := pg_get_functiondef(_proc);
    _after := regexp_replace(_before, 'RETURN QUERY',
      E'IF NOT private.current_staff_read_window() THEN RAISE EXCEPTION ''operator_work_window_required'' USING ERRCODE = ''42501''; END IF;\n  RETURN QUERY');
    IF _before = _after THEN RAISE EXCEPTION 'unexpected read routine: %', _proc; END IF;
    EXECUTE _after;
  END LOOP;
END;
$reads$;
