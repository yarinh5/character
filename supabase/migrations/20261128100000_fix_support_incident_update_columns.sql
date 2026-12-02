CREATE OR REPLACE FUNCTION public.admin_update_support_incident(
  _incident_id UUID,
  _expected_version INTEGER,
  _status TEXT,
  _owner_admin_id UUID,
  _action TEXT DEFAULT NULL
)
RETURNS TABLE (id UUID, status TEXT, version INTEGER, acknowledged_at TIMESTAMPTZ, resolved_at TIMESTAMPTZ)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private
AS $$
DECLARE _actor UUID := auth.uid(); _updated public.support_incidents%ROWTYPE;
BEGIN
  IF _actor IS NULL OR public.is_admin() IS NOT TRUE THEN RAISE EXCEPTION 'admin_required'; END IF;
  IF _status NOT IN ('open', 'acknowledged', 'resolved') THEN RAISE EXCEPTION 'invalid_incident_status'; END IF;
  IF _owner_admin_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _owner_admin_id AND role = 'admin') THEN RAISE EXCEPTION 'owner_must_be_admin'; END IF;
  IF _action IS NOT NULL AND char_length(btrim(_action)) NOT BETWEEN 2 AND 1000 THEN RAISE EXCEPTION 'invalid_incident_action'; END IF;
  UPDATE public.support_incidents SET status = _status, owner_admin_id = _owner_admin_id,
    acknowledged_at = CASE WHEN _status IN ('acknowledged', 'resolved') THEN COALESCE(support_incidents.acknowledged_at, clock_timestamp()) ELSE support_incidents.acknowledged_at END,
    resolved_at = CASE WHEN _status = 'resolved' THEN COALESCE(support_incidents.resolved_at, clock_timestamp()) ELSE NULL END,
    version = support_incidents.version + 1, updated_at = clock_timestamp()
  WHERE support_incidents.id = _incident_id AND support_incidents.version = _expected_version
  RETURNING * INTO _updated;
  IF _updated.id IS NULL THEN RAISE EXCEPTION 'expected_version_mismatch'; END IF;
  IF _action IS NOT NULL THEN INSERT INTO public.support_incident_actions (incident_id, actor_admin_id, action) VALUES (_incident_id, _actor, btrim(_action)); END IF;
  INSERT INTO public.audit_logs (actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (_actor, 'support.incident.updated', 'support_incident', _incident_id::text,
    jsonb_build_object('status', _status, 'owner_admin_id', _owner_admin_id, 'version', _updated.version));
  RETURN QUERY SELECT _updated.id, _updated.status, _updated.version, _updated.acknowledged_at, _updated.resolved_at;
END;
$$;
