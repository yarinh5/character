-- Read-only preview on the pre-M238 Character schema; not a grant.
-- W and C numbers are snapshot-local ordinals by UUID, never authorization IDs.
-- Same eligibility and historical evidence predicates as M238. Check again
-- under a write freeze. Match the approved snapshot by identity, not counts.
-- Compare the two aggregate fingerprints with the offline reference and
-- scripts/m252-rehearsal/assignment-result.sql; do not export individual IDs.
WITH workers AS (
  SELECT op.id
  FROM public.operators op
  JOIN public.profiles p ON p.user_id = op.user_id
  JOIN public.user_roles r ON r.user_id = op.user_id AND r.role = 'operator'
  JOIN auth.users u ON u.id = op.user_id
  WHERE true
    AND op.is_active AND op.deleted_at IS NULL
    AND p.status = 'active' AND p.deleted_at IS NULL AND p.pii_archived_at IS NULL
    AND u.deleted_at IS NULL AND (u.banned_until IS NULL OR u.banned_until <= now())
    AND NOT private.account_deletion_blocks_business_activity(op.user_id)
), prior_choices AS (
  SELECT op.id AS operator_id, c.id AS character_id
  FROM public.audit_logs l
  JOIN public.operators op ON op.id::text = l.entity_id
  JOIN public.characters c ON c.created_at <= l.created_at
  WHERE l.action = 'operator.updated' AND l.metadata->>'assignments_replaced' = 'true'
  UNION ALL
  SELECT op.id, c.id
  FROM public.audit_logs l
  JOIN public.characters c ON c.id::text = l.entity_id
  JOIN public.operators op ON op.created_at <= l.created_at
  WHERE l.action = 'character.created' AND l.metadata->>'assign_active_operators' = 'false'
  UNION ALL
  SELECT op.id, c.id
  FROM public.notifications n
  JOIN public.operators op ON op.id::text = n.metadata->>'operator_id' AND op.user_id = n.user_id
  JOIN public.characters c ON c.id::text = n.metadata->>'character_id'
  WHERE n.type = 'character_assignment'
  UNION ALL
  SELECT h.operator_id, c.character_id
  FROM public.conversation_handling_cycles h JOIN public.conversations c ON c.id = h.conversation_id
  JOIN public.operators op ON op.id = h.operator_id
  JOIN public.characters ch ON ch.id = c.character_id
  UNION ALL
  SELECT op.id, c.id FROM public.invites i
  JOIN public.operators op ON op.user_id = i.accepted_by
  JOIN public.characters c ON c.id = ANY(i.character_ids)
  WHERE i.status = 'accepted'
  UNION ALL
  SELECT op.id, c.id FROM private.admin_operator_provisioning_operations provision
  JOIN public.audit_logs l ON l.action = 'operator.auth_provisioned'
    AND l.metadata->>'operation_id' = provision.id::text
  JOIN public.operators op ON op.id::text = l.metadata->>'operator_id'
  JOIN public.characters c ON c.id = ANY(provision.character_ids)
  WHERE provision.status = 'completed'
), history AS (
  SELECT DISTINCT operator_id, character_id FROM prior_choices
  EXCEPT
  SELECT operator_id, character_id FROM public.character_operator_assignments
), w AS (
  SELECT id, row_number() OVER (ORDER BY id) n FROM workers
), characters AS (
  SELECT id, is_visible, row_number() OVER (ORDER BY id) n
  FROM public.characters WHERE is_active
), pairs AS (
  SELECT w.n wi, c.n ci, c.is_visible,
         a.operator_id IS NOT NULL present, e.operator_id IS NOT NULL excluded
  FROM w CROSS JOIN characters c
  LEFT JOIN public.character_operator_assignments a
    ON a.operator_id = w.id AND a.character_id = c.id
  LEFT JOIN history e ON e.operator_id = w.id AND e.character_id = c.id
), target_set AS (
  SELECT operator_id, character_id FROM public.character_operator_assignments
  UNION
  SELECT w.id, c.id FROM pairs p JOIN w ON w.n = p.wi JOIN characters c ON c.n = p.ci
  WHERE NOT p.present AND NOT p.excluded
)
SELECT (SELECT count(*) FROM workers) eligible,
       (SELECT count(*) FROM characters) active_characters,
       (SELECT count(*) FROM public.character_operator_assignments) existing,
       (SELECT count(*) FROM history) historical_exclusions,
       count(*) FILTER (WHERE present) active_pairs,
       count(*) FILTER (WHERE NOT present AND NOT excluded) new_pairs,
       (SELECT encode(sha256(convert_to(string_agg(
         operator_id::text || ':' || character_id::text, ',' ORDER BY operator_id, character_id
       ), 'UTF8')), 'hex') FROM target_set) AS fingerprint,
       (SELECT encode(sha256(convert_to(string_agg(
         id::text || ':' || is_active::text || ':' || is_visible::text, ',' ORDER BY id
       ), 'UTF8')), 'hex') FROM public.characters) AS visibility,
       jsonb_agg(jsonb_build_array(
         wi, ci, is_visible,
         CASE WHEN present THEN 'existing' WHEN excluded THEN 'excluded' ELSE 'add' END
       ) ORDER BY wi, ci) grid
FROM pairs;
