import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { supabaseAdmin } from "@/integrations/supabase/client.server";
import { logAudit } from "@/lib/audit.server";

async function ensureAdmin(userId: string) {
  const { data } = await supabaseAdmin
    .from("user_roles")
    .select("role")
    .eq("user_id", userId)
    .eq("role", "admin")
    .maybeSingle();
  if (!data) throw new Error("אין הרשאת מנהל");
}

async function getActiveTarget(userId: string) {
  const { data, error } = await supabaseAdmin
    .from("profiles")
    .select("email, display_name, status, deleted_at, pii_archived_at")
    .eq("user_id", userId)
    .maybeSingle();
  if (error) throw new Error(error.message);
  const email = data?.email;
  if (!email) throw new Error("המשתמש לא נמצא");
  if (data.status !== "active" || data.deleted_at || data.pii_archived_at) {
    throw new Error("החשבון אינו פעיל");
  }
  return { ...data, email };
}

export const adminOpenSupportView = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => z.object({ user_id: z.string().uuid() }).parse(d))
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);
    if (data.user_id === context.userId) {
      throw new Error("תצוגת התמיכה מיועדת לחשבון אחר");
    }
    const target = await getActiveTarget(data.user_id);
    const { data: targetAdminRole, error: roleError } = await supabaseAdmin
      .from("user_roles")
      .select("role")
      .eq("user_id", data.user_id)
      .eq("role", "admin")
      .maybeSingle();
    if (roleError) throw new Error(roleError.message);
    if (targetAdminRole) throw new Error("admin_support_target_forbidden");

    const { data: operator, error: operatorError } = await supabaseAdmin
      .from("operators")
      .select("id")
      .eq("user_id", data.user_id)
      .is("deleted_at", null)
      .maybeSingle();
    if (operatorError) throw new Error(operatorError.message);
    const { data: conversations, error } = await context.supabase
      .from("conversations")
      .select("id, status, characters(name)")
      .eq(operator ? "assigned_operator_id" : "client_id", operator?.id ?? data.user_id)
      .order("last_message_at", { ascending: false, nullsFirst: false })
      .limit(10);
    if (error) throw new Error(error.message);
    await logAudit(context.userId, "user.support_viewed", "user", data.user_id, {}, true);
    return {
      email: target.email,
      display_name: target.display_name,
      conversations: conversations ?? [],
    };
  });

export const adminSendPasswordReset = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => z.object({ user_id: z.string().uuid() }).parse(d))
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);
    const target = await getActiveTarget(data.user_id);

    const { data: link, error } = await supabaseAdmin.auth.admin.generateLink({
      type: "recovery",
      email: target.email,
    });
    if (error) throw new Error(error.message);

    await logAudit(context.userId, "user.password_reset_sent", "user", data.user_id, {
      email: target.email,
    });

    return {
      ok: true,
      email: target.email,
      action_link: link?.properties?.action_link ?? null,
    };
  });
