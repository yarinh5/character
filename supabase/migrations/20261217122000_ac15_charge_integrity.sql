-- Forward correction for the 15-answer acceptance review.
SELECT private.acquire_handling_cutover_barrier();

-- Only the existing definer-owned reply writers may generate response rewards.
-- Manual admin adjustments have their own RPC and ledger event type.
DROP POLICY IF EXISTS "Admins insert score events" ON public.operator_score_events;
REVOKE INSERT ON TABLE public.operator_score_events FROM PUBLIC, anon, authenticated;

-- Keep the upload claim, service-only grants, historical receipts and debit
-- logic intact. Check business access after the relevant locks on both paths.
DO $migration$
DECLARE
  _writer text := pg_get_functiondef(
    'public.finalize_client_media_upload_for_server(uuid,uuid,text,text,bigint,uuid)'::regprocedure
  );
  _replay constant text := 'SELECT * INTO _message';
  _charge constant text := 'IF COALESCE(_balance, 0) < _price THEN';
  _check constant text := $guard$
    PERFORM private.ensure_active_client(_actor_user_id);
    IF private.conversation_deletion_blocks_access(_upload.conversation_id)
       OR NOT EXISTS (
         SELECT 1 FROM public.conversations c
         WHERE c.id = _upload.conversation_id AND c.client_id = _actor_user_id
           AND c.client_hidden_at IS NULL
       ) OR EXISTS (
         SELECT 1 FROM public.client_conversation_deletions d
         WHERE d.client_id = _actor_user_id AND d.conversation_id = _upload.conversation_id
       ) THEN
      RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
    END IF;
    $guard$;
BEGIN
  IF array_length(string_to_array(_writer, _replay), 1) IS DISTINCT FROM 2
     OR array_length(string_to_array(_writer, _charge), 1) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'unexpected_client_media_finalize_contract';
  END IF;
  EXECUTE replace(replace(_writer, _replay, _check || _replay), _charge, _check || _charge);
END;
$migration$;

-- A retry is identified by the admin's intent, not the current owner or
-- reason. A real later transfer to the same worker must still be possible.
CREATE TABLE private.admin_transfer_receipts (
  request_id uuid PRIMARY KEY,
  fingerprint bytea NOT NULL,
  cycle_id uuid NOT NULL REFERENCES public.conversation_handling_cycles(id) ON DELETE CASCADE
);
ALTER TABLE private.admin_transfer_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.admin_transfer_receipts FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.admin_reassign_conversation_once(
  _conversation_id uuid, _operator_id uuid, _reason text, _idempotency_key uuid
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  _admin_id uuid := auth.uid();
  _fingerprint bytea;
  _prior private.admin_transfer_receipts%ROWTYPE;
  _result jsonb;
BEGIN
  PERFORM private.acquire_handling_writer_barrier();
  IF _admin_id IS NULL OR public.is_admin() IS NOT TRUE THEN RAISE EXCEPTION 'admin_required'; END IF;
  IF _idempotency_key IS NULL THEN RAISE EXCEPTION 'admin_transfer_key_required'; END IF;
  IF _operator_id IS NULL THEN RAISE EXCEPTION 'admin_transfer_target_required'; END IF;
  PERFORM private.ensure_recovery_business_open();
  _fingerprint := sha256(convert_to(
    jsonb_build_array(_admin_id, _conversation_id, _operator_id, btrim(_reason))::text, 'UTF8'
  ));
  PERFORM pg_advisory_xact_lock(hashtextextended('admin-transfer:' || _idempotency_key::text, 0));
  PERFORM 1 FROM public.conversations WHERE id = _conversation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'conversation_not_found'; END IF;
  IF private.conversation_deletion_blocks_access(_conversation_id) THEN
    RAISE EXCEPTION 'conversation_access_denied' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO _prior FROM private.admin_transfer_receipts WHERE request_id = _idempotency_key;
  IF FOUND THEN
    IF _prior.fingerprint IS DISTINCT FROM _fingerprint THEN
      RAISE EXCEPTION 'admin_transfer_idempotency_conflict';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.conversation_handling_cycles cycle
      WHERE cycle.id = _prior.cycle_id AND cycle.conversation_id = _conversation_id
        AND cycle.operator_id = _operator_id AND cycle.ended_at IS NULL
    ) THEN
      RAISE EXCEPTION 'admin_transfer_superseded';
    END IF;
    RETURN jsonb_build_object('conversation_id', _conversation_id, 'operator_id', _operator_id,
                              'cycle_id', _prior.cycle_id, 'already_assigned', true);
  END IF;

  _result := public.admin_reassign_conversation(_conversation_id, _operator_id, _reason);
  INSERT INTO private.admin_transfer_receipts (request_id, fingerprint, cycle_id)
  VALUES (_idempotency_key, _fingerprint, (_result->>'cycle_id')::uuid);
  RETURN _result;
END;
$$;
REVOKE ALL ON FUNCTION public.admin_reassign_conversation_once(uuid, uuid, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_reassign_conversation_once(uuid, uuid, text, uuid) TO authenticated;
