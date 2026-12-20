-- Notification bodies stay behind the existing inbox RLS. Fan-out rows must
-- not share the serial Postgres Changes queue with conversation messages.
CREATE POLICY "Receive own private inbox signals"
ON realtime.messages FOR SELECT TO authenticated
USING (
  extension = 'broadcast'
  AND topic = (SELECT realtime.topic())
  AND topic = 'notif-' || (SELECT auth.uid())::text
);

-- A bounded leading signal for worker queue bursts, never a copy of the inbox.
CREATE TABLE private.queue_notification_signals (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  sent_at timestamptz NOT NULL
);
ALTER TABLE private.queue_notification_signals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.queue_notification_signals FROM PUBLIC, anon, authenticated;

CREATE FUNCTION private.broadcast_notification_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  recipient record;
BEGIN
  -- A bulk mark-read needs just one invalidation per affected account.
  FOR recipient IN
    SELECT user_id, bool_and(type IN ('new_message','new_available')
      AND coalesce(link LIKE '/operator/chat/%',false)) AS queue_only
    FROM changed_notifications GROUP BY user_id
  LOOP
    IF TG_OP = 'INSERT' AND recipient.queue_only THEN
      IF EXISTS (SELECT FROM private.queue_notification_signals
          WHERE user_id = recipient.user_id AND sent_at > clock_timestamp() - interval '2 seconds') THEN
        CONTINUE;
      END IF;
      -- Never wait on another fan-out transaction holding recipients in a
      -- different order. A racing writer sends a redundant hint on contention.
      IF pg_try_advisory_xact_lock(724701, hashtext(recipient.user_id::text)) THEN
        INSERT INTO private.queue_notification_signals(user_id,sent_at)
        SELECT id,clock_timestamp() FROM auth.users WHERE id = recipient.user_id
        ON CONFLICT (user_id) DO UPDATE SET sent_at = EXCLUDED.sent_at;
      END IF;
      PERFORM realtime.send('{}'::jsonb, 'QUEUE', 'notif-' || recipient.user_id::text, true);
    ELSE
      PERFORM realtime.send('{}'::jsonb, TG_OP, 'notif-' || recipient.user_id::text, true);
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION private.broadcast_notification_change() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER notification_insert_signal
AFTER INSERT ON public.notifications
REFERENCING NEW TABLE AS changed_notifications
FOR EACH STATEMENT EXECUTE FUNCTION private.broadcast_notification_change();
CREATE TRIGGER notification_update_signal
AFTER UPDATE ON public.notifications
REFERENCING NEW TABLE AS changed_notifications
FOR EACH STATEMENT EXECUTE FUNCTION private.broadcast_notification_change();

ALTER PUBLICATION supabase_realtime DROP TABLE public.notifications;

-- Both semantic-key indexes are partial. The lookup key is already nonempty,
-- but PostgreSQL cannot infer the index predicate from equality to a parameter.
-- Match it in both the initial lookup and the ON CONFLICT fallback.
DO $migration$
DECLARE
  _proc regprocedure;
  _alias text;
  _definition text;
  _lookup text;
  _predicate text;
BEGIN
  FOR _proc, _alias IN VALUES
    ('public.create_notification(uuid,text,text,text,text,uuid,jsonb,integer)'::regprocedure, 'notification'),
    ('private.create_analytics_event(text,uuid,public.app_role,uuid,uuid,uuid,jsonb,integer)'::regprocedure, 'event')
  LOOP
    _definition := pg_get_functiondef(_proc);
    _lookup := format($q$AND %I.metadata ->> 'dedupe_key' = _dedupe_key$q$, _alias);
    _predicate := format($q$AND NULLIF(%I.metadata ->> 'dedupe_key', '') IS NOT NULL$q$, _alias);
    IF array_length(string_to_array(_definition, _lookup), 1) IS DISTINCT FROM 3 THEN
      RAISE EXCEPTION 'unexpected semantic-key lookup in %', _proc;
    END IF;
    EXECUTE replace(_definition, _lookup, _predicate || E'\n      ' || _lookup);
  END LOOP;
END;
$migration$;
