-- Read-only. Compare to the identity and visibility hashes from the approved
-- pre-M224 forecast. Check on the same transaction before commit and after.
SELECT (SELECT count(*) FROM public.character_operator_assignments) AS total,
       (SELECT encode(sha256(convert_to(string_agg(
         operator_id::text || ':' || character_id::text, ',' ORDER BY operator_id, character_id
       ), 'UTF8')), 'hex') FROM public.character_operator_assignments) AS fingerprint,
       (SELECT encode(sha256(convert_to(string_agg(
         id::text || ':' || is_active::text || ':' || is_visible::text, ',' ORDER BY id
       ), 'UTF8')), 'hex') FROM public.characters) AS visibility;
