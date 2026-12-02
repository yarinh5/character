import { supabaseAdmin } from "@/integrations/supabase/client.server";

export async function logAudit(
  actorUserId: string,
  action: string,
  entityType?: string,
  entityId?: string,
  metadata?: Record<string, unknown>,
  required = false,
) {
  try {
    const { error } = await supabaseAdmin.from("audit_logs").insert({
      actor_user_id: actorUserId,
      action,
      entity_type: entityType ?? null,
      entity_id: entityId ?? null,
      metadata: (metadata as never) ?? {},
    });
    if (error) throw error;
  } catch (e) {
    if (required) throw new Error("audit_write_failed", { cause: e });
    console.error("audit log failed", e);
  }
}
