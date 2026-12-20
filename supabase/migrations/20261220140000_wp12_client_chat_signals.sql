-- Private hint for the owning client only. Staff still use Postgres Changes
-- with row-level access checked at delivery. Never publish content or media.
CREATE POLICY "Receive own client conversation signals"
ON realtime.messages FOR SELECT TO authenticated
USING (
  extension = 'broadcast'
  AND topic = (SELECT realtime.topic())
  AND EXISTS (
    SELECT 1 FROM public.conversations c
    WHERE c.id = CASE WHEN topic ~ '^client-chat:[0-9a-f-]{36}:[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      THEN split_part(topic, ':', 3)::uuid END
      AND c.client_id = (SELECT auth.uid())
      AND topic = 'client-chat:' || c.client_id::text || ':' || c.id::text
  )
);

CREATE FUNCTION private.signal_client_chat_message()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  _client uuid;
BEGIN
  SELECT client_id INTO _client FROM public.conversations WHERE id = NEW.conversation_id;
  IF _client IS NOT NULL AND private.recovery_business_open()
     AND NOT private.account_deletion_blocks_business_activity(_client)
     AND NOT private.conversation_deletion_blocks_access(NEW.conversation_id) THEN
    PERFORM realtime.send(
      jsonb_build_object('id', NEW.id), TG_OP,
      'client-chat:' || _client::text || ':' || NEW.conversation_id::text, true
    );
  END IF;
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION private.signal_client_chat_message() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER signal_client_chat_message
AFTER INSERT OR UPDATE ON public.messages
FOR EACH ROW EXECUTE FUNCTION private.signal_client_chat_message();
