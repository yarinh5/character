-- Keep the internal identity projection available to authorized staff through the RPC.
-- Realtime only needs a conversation-scoped signal to refresh that projection.
ALTER PUBLICATION supabase_realtime DROP TABLE public.conversation_presence_states;
REVOKE SELECT ON public.conversation_presence_states FROM authenticated;

CREATE TABLE public.conversation_presence_updates (
  conversation_id uuid PRIMARY KEY REFERENCES public.conversations(id) ON DELETE CASCADE,
  updated_at timestamptz NOT NULL
);
ALTER TABLE public.conversation_presence_updates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.conversation_presence_updates FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.conversation_presence_updates TO authenticated;
CREATE POLICY "Conversation readers receive presence updates"
  ON public.conversation_presence_updates FOR SELECT TO authenticated
  USING (public.can_read_current_conversation(conversation_id));

CREATE FUNCTION private.signal_conversation_presence_update()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public AS $$
DECLARE
  _id uuid := coalesce(NEW.conversation_id, OLD.conversation_id);
BEGIN
  INSERT INTO public.conversation_presence_updates (conversation_id, updated_at)
    SELECT c.id, clock_timestamp() FROM public.conversations c WHERE c.id = _id
    ON CONFLICT (conversation_id) DO UPDATE SET updated_at = excluded.updated_at;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION private.signal_conversation_presence_update() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER signal_conversation_presence_update
  AFTER INSERT OR UPDATE OR DELETE ON public.conversation_presence_states
  FOR EACH ROW EXECUTE FUNCTION private.signal_conversation_presence_update();
ALTER PUBLICATION supabase_realtime ADD TABLE public.conversation_presence_updates;

ALTER TABLE public.invites ADD COLUMN accepted_by uuid REFERENCES auth.users(id) ON DELETE SET NULL;

CREATE FUNCTION public.lookup_operator_invite_account_for_server(_email text)
RETURNS TABLE(user_id uuid, is_admin boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
  SELECT u.id, EXISTS (SELECT FROM public.user_roles r WHERE r.user_id = u.id AND r.role = 'admin')
  FROM auth.users u WHERE lower(u.email) = lower(_email) AND u.deleted_at IS NULL;
$$;
REVOKE ALL ON FUNCTION public.lookup_operator_invite_account_for_server(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.lookup_operator_invite_account_for_server(text) TO service_role;

CREATE FUNCTION public.accept_operator_invite(_token_hash text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
  _actor uuid := auth.uid();
  _invite public.invites%ROWTYPE;
  _operator uuid;
BEGIN
  SELECT * INTO _invite FROM public.invites WHERE token_hash = _token_hash FOR UPDATE;
  IF NOT FOUND OR _actor IS NULL OR NOT EXISTS (
    SELECT FROM auth.users u JOIN public.profiles p ON p.user_id = u.id
    WHERE u.id = _actor AND lower(u.email) = lower(_invite.email)
      AND u.email_confirmed_at IS NOT NULL AND u.deleted_at IS NULL
      AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
  ) OR EXISTS (SELECT FROM public.user_roles r WHERE r.user_id = _actor AND r.role = 'admin') THEN
    RAISE EXCEPTION 'invite_account_ineligible';
  END IF;
  IF _invite.status = 'accepted' AND _invite.accepted_by = _actor THEN RETURN; END IF;
  IF _invite.status <> 'pending' OR _invite.expires_at <= clock_timestamp() THEN
    RAISE EXCEPTION 'invite_not_pending';
  END IF;
  DELETE FROM public.user_roles WHERE user_id = _actor AND role = 'client';
  INSERT INTO public.user_roles(user_id, role) VALUES (_actor, 'operator') ON CONFLICT DO NOTHING;
  INSERT INTO public.operators(user_id,full_name) VALUES (_actor, _invite.full_name)
    ON CONFLICT (user_id) DO NOTHING;
  SELECT id INTO STRICT _operator FROM public.operators
    WHERE user_id = _actor AND is_active AND deleted_at IS NULL FOR UPDATE;
  INSERT INTO public.character_operator_assignments(operator_id, character_id)
    SELECT _operator, ch FROM unnest(_invite.character_ids) ch ON CONFLICT DO NOTHING;
  UPDATE public.invites SET status = 'accepted', accepted_at = clock_timestamp(), accepted_by = _actor
    WHERE id = _invite.id;
  INSERT INTO public.audit_logs(actor_user_id, action, entity_type, entity_id)
    VALUES (_actor, 'invite.accepted', 'invite', _invite.id);
END;
$$;
REVOKE ALL ON FUNCTION public.accept_operator_invite(text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.accept_operator_invite(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_conversation_presence(_conversation_id uuid)
RETURNS TABLE(user_id uuid, role text, display_name text, online_at timestamptz, is_typing boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, private AS $$
BEGIN
  IF private.can_user_read_conversation(_conversation_id, auth.uid()) IS NOT TRUE THEN
    RAISE EXCEPTION 'conversation_read_forbidden';
  END IF;
  IF EXISTS (SELECT 1 FROM public.conversations c
             WHERE c.id = _conversation_id AND c.client_id = auth.uid()) THEN
    RETURN QUERY
      SELECT ch.id, 'character'::text, ch.name, max(p.last_seen_at), bool_or(p.is_typing)
      FROM public.conversation_presence_states p
      JOIN public.conversations c ON c.id = p.conversation_id
      JOIN public.characters ch ON ch.id = c.character_id
      WHERE c.id = _conversation_id AND p.role IN ('operator', 'admin')
        AND p.expires_at > statement_timestamp()
      GROUP BY ch.id, ch.name;
  ELSE
    RETURN QUERY SELECT p.user_id, p.role, p.display_name, p.last_seen_at, p.is_typing
      FROM public.conversation_presence_states p
      WHERE p.conversation_id = _conversation_id AND p.expires_at > statement_timestamp();
  END IF;
END;
$$;
