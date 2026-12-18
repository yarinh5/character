-- Switch both award paths between sends. Existing message order, award events,
-- point balances and idempotency receipts are not rewritten.
SELECT private.acquire_handling_cutover_barrier();

-- The send already holds the conversation lock. Use the immutable ownership
-- recorded on the reply, not the current assignee or a wall-clock comparison.
CREATE OR REPLACE FUNCTION private.operator_reply_streak_position(
  _conversation_id uuid,
  _reply_sequence bigint
)
RETURNS integer
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT count(*)::integer
  FROM public.messages AS current_reply
  JOIN public.messages AS reply
    ON reply.conversation_id = current_reply.conversation_id
    AND reply.operator_id = current_reply.operator_id
    -- Unbound legacy rows can only match other unbound rows.
    AND reply.handling_cycle_id IS NOT DISTINCT FROM current_reply.handling_cycle_id
  WHERE current_reply.conversation_id = _conversation_id
    AND current_reply.handling_sequence = _reply_sequence
    AND current_reply.sender_type = 'operator'::public.sender_type
    AND reply.sender_type = 'operator'::public.sender_type
    AND reply.handling_sequence <= _reply_sequence
    -- Both paid gift routes persist a client message once, as do text and media.
    AND reply.handling_sequence > COALESCE((
      SELECT max(client.handling_sequence)
      FROM public.messages AS client
      WHERE client.conversation_id = _conversation_id
        AND client.sender_type = 'client'::public.sender_type
        AND client.handling_sequence < _reply_sequence
    ), 0);
$$;

-- Keep the existing scoring switch, admin exclusion, and ledger writers.
-- Both paths use three slots even if the legacy setting has drifted.
CREATE OR REPLACE FUNCTION private.create_operator_message_with_scoring(_conversation_id uuid, _operator_id uuid, _user_id uuid, _content text, _score_metadata jsonb)
 RETURNS TABLE(message_id uuid, message jsonb, score_awarded integer, streak_position integer, consecutive_message_limit integer, monthly_points integer, scoring_enabled boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  _content_clean TEXT := btrim(COALESCE(_content, ''));
  _scoring_enabled BOOLEAN;
  _limit CONSTANT INTEGER := 3;
  _period_month DATE := date_trunc('month', clock_timestamp())::DATE;
  _streak_position INTEGER := 0;
  _score_awarded INTEGER := 0;
  _monthly_points INTEGER := 0;
  _message public.messages%ROWTYPE;
  _cycle_started_at TIMESTAMPTZ;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF char_length(_content_clean) = 0 OR char_length(_content_clean) > 2000 THEN
    RAISE EXCEPTION 'invalid_message_content';
  END IF;

  -- The send route already holds the conversation lock and validates the cycle.
  -- A wall-clock step backwards must not predate that established authority.
  SELECT cycle.started_at INTO _cycle_started_at
  FROM public.conversation_handling_cycles AS cycle
  WHERE cycle.conversation_id = _conversation_id
    AND cycle.operator_id = _operator_id
    AND cycle.ended_at IS NULL;

  INSERT INTO public.messages (conversation_id, sender_type, sender_id, operator_id, content, created_at)
  VALUES (
    _conversation_id,
    'operator'::public.sender_type,
    _user_id,
    _operator_id,
    _content_clean,
    GREATEST(clock_timestamp(), _cycle_started_at)
  )
  RETURNING * INTO _message;

  _scoring_enabled := private.setting_bool('scoring_enabled', true) AND NOT EXISTS (
    SELECT 1 FROM public.user_roles role WHERE role.user_id = _user_id AND role.role = 'admin'
  );

  IF _scoring_enabled THEN
    _streak_position := private.operator_reply_streak_position(_message.conversation_id, _message.handling_sequence);

    IF _streak_position BETWEEN 1 AND _limit THEN
      _score_awarded := 1;

      INSERT INTO public.operator_score_events (
        operator_id,
        user_id,
        conversation_id,
        message_id,
        points,
        period_month,
        streak_position,
        limit_applied,
        reason,
        metadata
      )
      VALUES (
        _operator_id,
        _user_id,
        _conversation_id,
        _message.id,
        _score_awarded,
        _period_month,
        _streak_position,
        _limit,
        'operator_message',
        COALESCE(_score_metadata, '{}'::JSONB)
      );
    END IF;

    INSERT INTO public.operator_monthly_scores (operator_id, period_month, points, message_count)
    VALUES (_operator_id, _period_month, _score_awarded, 1)
    ON CONFLICT (operator_id, period_month)
    DO UPDATE SET
      points = public.operator_monthly_scores.points + EXCLUDED.points,
      message_count = public.operator_monthly_scores.message_count + EXCLUDED.message_count,
      updated_at = clock_timestamp()
    RETURNING points INTO _monthly_points;
  END IF;

  RETURN QUERY
  SELECT
    _message.id,
    to_jsonb(_message),
    _score_awarded,
    _streak_position,
    _limit,
    _monthly_points,
    _scoring_enabled;
END;
$function$;

CREATE OR REPLACE FUNCTION private.record_operator_sticker_score_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  _message public.messages%rowtype;
  _operator public.operators%rowtype;
  _streak_position integer;
  _limit CONSTANT integer := 3;
  _period_month date := date_trunc('month', clock_timestamp())::date;
  _points integer := 0;
BEGIN
  SELECT * INTO _message FROM public.messages message WHERE message.id = NEW.message_id;
  IF NOT FOUND OR _message.sender_type <> 'operator'::public.sender_type
    OR _message.operator_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT * INTO _operator FROM public.operators operator WHERE operator.id = _message.operator_id;
  IF NOT FOUND OR EXISTS (
    SELECT 1 FROM public.user_roles role
    WHERE role.user_id = _operator.user_id AND role.role = 'admin'
  ) OR EXISTS (
    SELECT 1 FROM public.operator_score_events event WHERE event.message_id = _message.id
  ) THEN
    RETURN NEW;
  END IF;

  IF private.setting_bool('scoring_enabled', true) IS NOT TRUE THEN
    RETURN NEW;
  END IF;

  _streak_position := private.operator_reply_streak_position(_message.conversation_id, _message.handling_sequence);

  IF _streak_position BETWEEN 1 AND _limit THEN
    _points := 1;
    INSERT INTO public.operator_score_events (
      operator_id, user_id, conversation_id, message_id, points,
      period_month, streak_position, limit_applied, reason, metadata
    ) VALUES (
      _operator.id, _operator.user_id, _message.conversation_id, _message.id, _points,
      _period_month, _streak_position, _limit, 'operator_sticker',
      jsonb_build_object('source', 'send_operator_sticker_message', 'sticker_id', NEW.sticker_id)
    );
  END IF;

  INSERT INTO public.operator_monthly_scores (operator_id, period_month, points, message_count)
  VALUES (_operator.id, _period_month, _points, 1)
  ON CONFLICT (operator_id, period_month)
  DO UPDATE SET points = public.operator_monthly_scores.points + EXCLUDED.points,
                message_count = public.operator_monthly_scores.message_count + 1,
                updated_at = clock_timestamp();
  RETURN NEW;
END;
$$;
