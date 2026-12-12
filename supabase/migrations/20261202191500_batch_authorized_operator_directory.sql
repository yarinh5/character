-- Reuse the authorized ONLINE and unread projections once per bounded batch.
-- A per-conversation call repeats role, account, recovery, and visibility checks
-- hundreds of times before filtering or rendering a single directory page.
CREATE OR REPLACE FUNCTION public.get_staff_conversation_directory_page(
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
    WITH candidates AS MATERIALIZED (
      SELECT c.id, c.client_id, c.last_message_at,
             (row_number() OVER (ORDER BY c.id) - 1) / 300 AS batch
      FROM public.conversations c
      WHERE (_status IS NULL OR c.status::text = _status)
        AND (_character_id IS NULL OR c.character_id = _character_id)
    ), batches AS MATERIALIZED (
      SELECT array_agg(candidate.id) AS ids FROM candidates candidate GROUP BY candidate.batch
    ), online AS MATERIALIZED (
      SELECT ctx.conversation_id, ctx.client_age, ctx.client_city
      FROM batches b CROSS JOIN LATERAL public.get_operator_online_context(b.ids) ctx
    ), read_flags AS MATERIALIZED (
      SELECT u.conversation_id, u.unread_count > 0 AS has_unread
      FROM batches b CROSS JOIN LATERAL public.get_my_conversation_unread_counts(b.ids) u
    ), matching_names AS MATERIALIZED (
      SELECT p.user_id FROM public.profiles p
      WHERE term <> '' AND strpos(lower(p.display_name), term) > 0
        AND p.user_id IN (SELECT candidate.client_id FROM candidates candidate)
    )
    SELECT c.id, c.last_message_at, coalesce(u.has_unread, false)
    FROM candidates c JOIN online ctx ON ctx.conversation_id = c.id
    LEFT JOIN read_flags u ON u.conversation_id = c.id
    LEFT JOIN matching_names n ON n.user_id = c.client_id
    WHERE (term = '' OR n.user_id IS NOT NULL
      OR strpos(lower(ctx.client_city), term) > 0 OR ctx.client_age::text = term)
      AND (_before_id IS NULL OR
        (coalesce(u.has_unread, false), coalesce(c.last_message_at, '-infinity'::timestamptz), c.id) <
        (_before_unread, coalesce(_before_activity, '-infinity'::timestamptz), _before_id))
    ORDER BY coalesce(u.has_unread, false) DESC, c.last_message_at DESC NULLS LAST, c.id DESC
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
