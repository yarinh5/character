-- Forward correction for the 15-answer acceptance review.
-- An administrator needs an owned, live, documented takeover, not a worker
-- assignment. Never invoke the open-queue claim path on a catalog read.
CREATE FUNCTION private.assert_admin_media_owner(_conversation_id uuid)
RETURNS TABLE(operator_id uuid, user_id uuid, character_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $$
DECLARE
  _conversation public.conversations%ROWTYPE;
  _cycle_id uuid;
  _authority record;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF auth.uid() IS NULL OR public.is_admin() IS NOT TRUE THEN
    RAISE EXCEPTION 'admin_required';
  END IF;
  SELECT * INTO _conversation FROM public.conversations c
  WHERE c.id = _conversation_id FOR UPDATE;

  SELECT cycle.id INTO _cycle_id
  FROM public.conversation_handling_cycles cycle
  JOIN public.operators o ON o.id = cycle.operator_id
  WHERE cycle.conversation_id = _conversation_id AND cycle.ended_at IS NULL
    AND cycle.operator_id = _conversation.assigned_operator_id
    AND o.user_id = auth.uid() AND o.deleted_at IS NULL;
  IF _cycle_id IS NULL OR private.can_user_read_conversation(_conversation_id, auth.uid()) IS NOT TRUE THEN
    RAISE EXCEPTION 'admin_takeover_required';
  END IF;

  -- The text-send guard verifies profile, transfer evidence, client block,
  -- handling deadline and work item, including the first-message grace period.
  SELECT * INTO STRICT _authority
  FROM private.acquire_operator_send_authority(_conversation_id, _cycle_id);
  IF _authority.concurrency_mode = 'lock' AND EXISTS (
    SELECT 1 FROM public.conversation_locks l
    WHERE l.conversation_id = _conversation_id AND l.released_at IS NULL
      AND l.expires_at > clock_timestamp() AND l.locked_by_operator_id <> _authority.operator_id
    FOR UPDATE
  ) THEN
    RAISE EXCEPTION 'conversation_locked_by_other_operator';
  END IF;
  RETURN QUERY SELECT _authority.operator_id, _authority.user_id, _conversation.character_id;
END;
$$;
REVOKE ALL ON FUNCTION private.assert_admin_media_owner(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Share the existing catalog and reservation logic. Only the admin wrappers
-- select the takeover guard; no caller-controlled role argument on public RPCs.
DO $migration$
DECLARE
  _catalog text := replace(pg_get_functiondef('public.get_operator_media_catalog(uuid)'::regprocedure), chr(13), '');
  _reserve text := replace(pg_get_functiondef('private.reserve_character_media_for_delivery(uuid,uuid,text)'::regprocedure), chr(13), '');
  _admin_reserve text := replace(pg_get_functiondef('public.reserve_admin_character_media_asset(uuid,uuid)'::regprocedure), chr(13), '');
  _release text := replace(pg_get_functiondef('public.release_admin_character_media_reservation(uuid)'::regprocedure), chr(13), '');
  _cancel text := pg_get_functiondef('public.release_character_media_reservation(uuid)'::regprocedure);
  _preview text := replace(pg_get_functiondef('public.resolve_character_media_preview_path_for_server(uuid,text,uuid)'::regprocedure), chr(13), '');
  _guard text;
  _core text;
  _wrapper text;
BEGIN
  _guard := $old$  PERFORM private.assert_operator_work_window();
  SELECT * INTO _guard FROM private.assert_operator_can_view_conversation_media(_conversation_id);$old$;
  _core := replace(_catalog, 'public.get_operator_media_catalog(_conversation_id uuid)',
    'private.conversation_media_catalog(_conversation_id uuid, _admin_media boolean)');
  IF _core = _catalog OR strpos(_core, _guard) = 0 THEN RAISE EXCEPTION 'unexpected_media_catalog'; END IF;
  EXECUTE replace(_core, _guard, $new$  IF _admin_media THEN
    SELECT * INTO _guard FROM private.assert_admin_media_owner(_conversation_id);
  ELSE
    PERFORM private.assert_operator_work_window();
    SELECT * INTO _guard FROM private.assert_operator_can_view_conversation_media(_conversation_id);
  END IF;$new$);

  _wrapper := split_part(_catalog, 'AS $function$', 1);
  IF _wrapper = _catalog THEN RAISE EXCEPTION 'unexpected_catalog_signature'; END IF;
  EXECUTE _wrapper || 'AS $$ BEGIN RETURN QUERY SELECT * FROM private.conversation_media_catalog(_conversation_id, false); END; $$';
  EXECUTE replace(_wrapper, 'public.get_operator_media_catalog', 'public.get_admin_media_catalog')
    || 'AS $$ BEGIN RETURN QUERY SELECT * FROM private.conversation_media_catalog(_conversation_id, true); END; $$';

  _guard := $old$  SELECT * INTO _guard
  FROM private.assert_operator_can_manage_conversation_media(_conversation_id);$old$;
  _core := replace(_reserve, '_intended_access_mode text)', '_intended_access_mode text, _admin_media boolean)');
  IF _core = _reserve OR strpos(_core, _guard) = 0 THEN RAISE EXCEPTION 'unexpected_media_reservation'; END IF;
  EXECUTE replace(_core, _guard, $new$  IF _admin_media THEN
    SELECT * INTO _guard FROM private.assert_admin_media_owner(_conversation_id);
  ELSE
    SELECT * INTO _guard FROM private.assert_operator_can_manage_conversation_media(_conversation_id);
  END IF;$new$);

  _guard := $old$  SELECT * INTO _guard
  FROM private.assert_admin_can_send_conversation_message(_conversation_id);

  SELECT public.reserve_character_media_for_delivery(
    _conversation_id,
    _asset_id,
    'standard'
  ) INTO _result;$old$;
  IF strpos(_admin_reserve, _guard) = 0 THEN RAISE EXCEPTION 'unexpected_admin_reservation'; END IF;
  _admin_reserve := replace(_admin_reserve, _guard, $new$  _result := private.reserve_character_media_for_delivery(_conversation_id, _asset_id, 'standard', true);$new$);
  EXECUTE replace(replace(_admin_reserve, '  _guard RECORD;', ''), '_guard.user_id', 'auth.uid()');

  IF strpos(_release, 'private.assert_admin_can_send_conversation_message(') = 0 THEN
    RAISE EXCEPTION 'unexpected_admin_release';
  END IF;
  EXECUTE replace(_release, 'private.assert_admin_can_send_conversation_message(', 'private.assert_admin_media_owner(');

  -- A record that was never populated cannot be dereferenced, even on
  -- the right side of AND. Only the worker branch populates _guard.
  _guard := 'IF NOT _is_admin AND _guard.operator_id <> _reservation.operator_id THEN';
  IF strpos(_cancel, _guard) = 0 THEN RAISE EXCEPTION 'unexpected_media_cancel'; END IF;
  _cancel := replace(_cancel, '  _guard record;', '  _operator_id uuid;');
  _cancel := replace(_cancel, 'SELECT * INTO _guard', 'SELECT operator_id INTO _operator_id');
  EXECUTE replace(_cancel, _guard, 'IF NOT _is_admin AND _operator_id IS DISTINCT FROM _reservation.operator_id THEN');

  -- The signing service acts for the reservation owner, not auth.uid().
  -- Keep all asset, client, work-item, cycle and expiry predicates.
  _guard := 'AND operator.is_active AND operator.deleted_at IS NULL';
  IF strpos(_preview, _guard) = 0 THEN RAISE EXCEPTION 'unexpected_reserved_preview'; END IF;
  EXECUTE replace(_preview, _guard, $new$AND operator.deleted_at IS NULL
      AND (operator.is_active OR private.has_admin_self_takeover_lease(conversation.id, operator.id, cycle.id))$new$);
END;
$migration$;

REVOKE ALL ON FUNCTION private.conversation_media_catalog(uuid,boolean),
  private.reserve_character_media_for_delivery(uuid,uuid,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.reserve_character_media_for_delivery(
  _conversation_id uuid, _asset_id uuid, _intended_access_mode text
)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$
  SELECT private.reserve_character_media_for_delivery(_conversation_id, _asset_id, _intended_access_mode, false);
$$;
