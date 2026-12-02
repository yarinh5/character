CREATE OR REPLACE FUNCTION private.create_operator_message_with_scoring(_conversation_id uuid, _operator_id uuid, _user_id uuid, _content text, _score_metadata jsonb)
 RETURNS TABLE(message_id uuid, message jsonb, score_awarded integer, streak_position integer, consecutive_message_limit integer, monthly_points integer, scoring_enabled boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  _content_clean TEXT := btrim(COALESCE(_content, ''));
  _scoring_enabled BOOLEAN;
  _limit INTEGER;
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

  _scoring_enabled := private.setting_bool('scoring_enabled', true);
  _limit := GREATEST(private.setting_int('consecutive_message_limit', 3), 0);

  IF _scoring_enabled AND _limit > 0 THEN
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

-- Keep live cycle intervals ordered even when server wall time moves backwards.
CREATE FUNCTION private.preserve_handling_cycle_time()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF TG_OP = 'INSERT' THEN
    IF NEW.ended_at IS NULL THEN
      -- Both ends of the historical authority interval are inclusive.
      NEW.started_at := GREATEST(NEW.started_at, (
        SELECT max(previous.ended_at) + interval '1 microsecond'
        FROM public.conversation_handling_cycles AS previous
        WHERE previous.conversation_id = NEW.conversation_id
      ));
    END IF;
  ELSIF OLD.ended_at IS NULL AND NEW.ended_at IS NOT NULL THEN
    NEW.ended_at := GREATEST(NEW.ended_at, OLD.started_at, (
      SELECT max(message.created_at)
      FROM public.messages AS message
      WHERE message.handling_cycle_id = OLD.id
        AND message.conversation_id = OLD.conversation_id
        AND message.operator_id = OLD.operator_id
        AND message.handling_effect = 'staff_response'
    ));
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.preserve_handling_cycle_time()
  FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER preserve_handling_cycle_time
  BEFORE INSERT OR UPDATE OF ended_at ON public.conversation_handling_cycles
  FOR EACH ROW
  EXECUTE FUNCTION private.preserve_handling_cycle_time();
