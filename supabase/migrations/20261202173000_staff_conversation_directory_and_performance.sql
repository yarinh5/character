-- Return only identifiers visible to this caller. The routes hydrate the resulting
-- page through the same RLS-protected projections used for a direct conversation.
CREATE FUNCTION public.get_staff_conversation_directory_page(
  _operator_view boolean, _search text DEFAULT '', _status text DEFAULT NULL,
  _character_id uuid DEFAULT NULL, _before_unread boolean DEFAULT false,
  _before_activity timestamptz DEFAULT NULL, _before_id uuid DEFAULT NULL
)
RETURNS TABLE (conversation_id uuid, last_message_at timestamptz, has_unread boolean)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  term text := lower(btrim(coalesce(_search, '')));
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501'; END IF;
  IF _operator_view IS TRUE THEN
    RETURN QUERY
    SELECT c.id, c.last_message_at, flags.unread
      FROM public.conversations c
      JOIN LATERAL public.get_operator_online_context(ARRAY[c.id]) ctx ON ctx.conversation_id = c.id
      LEFT JOIN public.profiles p ON p.user_id = c.client_id
      CROSS JOIN LATERAL (
        SELECT EXISTS (
          SELECT 1 FROM public.get_my_conversation_unread_counts(ARRAY[c.id]) u
          WHERE u.unread_count > 0
        ) AS unread
      ) flags
      WHERE (_status IS NULL OR c.status::text = _status)
        AND (_character_id IS NULL OR c.character_id = _character_id)
        AND (term = '' OR strpos(lower(p.display_name), term) > 0
          OR strpos(lower(ctx.client_city), term) > 0 OR ctx.client_age::text = term)
        AND (_before_id IS NULL OR
          (flags.unread, coalesce(c.last_message_at, '-infinity'::timestamptz), c.id) <
          (_before_unread, coalesce(_before_activity, '-infinity'::timestamptz), _before_id))
      ORDER BY flags.unread DESC, c.last_message_at DESC NULLS LAST, c.id DESC
      LIMIT 51;
  ELSE
    IF NOT public.is_admin() THEN RAISE EXCEPTION 'admin_required' USING ERRCODE = '42501'; END IF;
    RETURN QUERY
    SELECT c.id, c.last_message_at, false
      FROM public.conversations c
      LEFT JOIN public.profiles p ON p.user_id = c.client_id
      LEFT JOIN public.characters ch ON ch.id = c.character_id
      WHERE (_status IS NULL OR c.status::text = _status)
        AND (_character_id IS NULL OR c.character_id = _character_id)
        AND (term = '' OR strpos(lower(ch.name), term) > 0
          OR strpos(lower(p.display_name), term) > 0 OR strpos(lower(p.email), term) > 0
          OR strpos(lower(c.last_message_preview), term) > 0 OR EXISTS (
            SELECT 1 FROM public.character_operator_assignments a
            JOIN public.operators o ON o.id = a.operator_id AND o.is_active
            WHERE a.character_id = c.character_id AND strpos(lower(o.full_name), term) > 0
          ))
        AND (_before_id IS NULL OR
          (coalesce(c.last_message_at, '-infinity'::timestamptz), c.id) <
          (coalesce(_before_activity, '-infinity'::timestamptz), _before_id))
      ORDER BY c.last_message_at DESC NULLS LAST, c.id DESC
      LIMIT 51;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.get_staff_conversation_directory_page(boolean,text,text,uuid,boolean,timestamptz,uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_staff_conversation_directory_page(boolean,text,text,uuid,boolean,timestamptz,uuid)
  TO authenticated;

-- A positive ledger credit and a scored reply are different facts. Aggregate
-- each source independently to avoid multiplying counts or dropping legacy scores.
CREATE FUNCTION public.get_operator_performance_months(_operator_id uuid, _from_month date)
RETURNS TABLE (month date, points numeric, scored_messages bigint)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = '' AS $$
  WITH credits AS (
    SELECT date_trunc('month', t.created_at AT TIME ZONE 'UTC')::date AS month,
           sum(greatest(t.amount, 0)) AS points
    FROM public.operator_point_transactions t
    WHERE t.operator_id = _operator_id AND t.created_at >= (_from_month::timestamp AT TIME ZONE 'UTC')
    GROUP BY 1
  ), replies AS (
    SELECT e.period_month AS month, count(*) AS scored_messages
    FROM public.operator_score_events e
    WHERE e.operator_id = _operator_id AND e.period_month >= _from_month
      AND e.points > 0 AND e.reason IN ('operator_message', 'operator_sticker')
    GROUP BY 1
  )
  SELECT coalesce(c.month, r.month), coalesce(c.points, 0), coalesce(r.scored_messages, 0)
  FROM credits c FULL JOIN replies r USING (month) ORDER BY 1;
$$;
REVOKE ALL ON FUNCTION public.get_operator_performance_months(uuid,date) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_operator_performance_months(uuid,date) TO authenticated;
