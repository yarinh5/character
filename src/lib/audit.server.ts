import { supabaseAdmin } from "@/integrations/supabase/client.server";
import type { Json } from "@/integrations/supabase/types";

export async function logAudit(
  actorUserId: string,
  action: string,
  entityType?: string,
  entityId?: string,
  metadata: Record<string, Json | undefined> = {},
) {
  try {
    const { error } = await supabaseAdmin.from("audit_logs").insert({
      actor_user_id: actorUserId,
      action,
      entity_type: entityType ?? null,
      entity_id: entityId ?? null,
      metadata,
    });
    if (error) throw error;
  } catch (e) {
    throw new Error("audit_write_failed", { cause: e });
  }
}

// Provider and multi-request operations cannot share the audit transaction. Keep a durable,
// correlated intent before the first mutation, including when completion cannot be confirmed.
export async function beginAdminAudit(
  actorUserId: string,
  action: string,
  entityType: string,
  entityId?: string,
  metadata: Record<string, Json | undefined> = {},
) {
  const operationId = crypto.randomUUID();
  await logAudit(actorUserId, `${action}.requested`, entityType, entityId, {
    ...metadata,
    operation_id: operationId,
  });
  return (confirmedId = entityId, details: Record<string, Json | undefined> = {}) =>
    logAudit(actorUserId, action, entityType, confirmedId, {
      ...metadata,
      ...details,
      operation_id: operationId,
    });
}
