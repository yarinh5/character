import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { supabaseAdmin } from "@/integrations/supabase/client.server";
import { beginAdminAudit, logAudit } from "@/lib/audit.server";
import { resolvePublicPasswordResetRedirect } from "@/lib/authRedirects";

async function ensureAdmin(userId: string) {
  const { data, error } = await supabaseAdmin
    .from("user_roles")
    .select("role")
    .eq("user_id", userId)
    .eq("role", "admin")
    .maybeSingle();
  if (error) throw new Error("בדיקת הרשאה נכשלה");
  if (!data) throw new Error("אין הרשאת מנהל");
}

async function ensureNonAdminTarget(userId: string, denial: string) {
  const { data, error } = await supabaseAdmin
    .from("user_roles")
    .select("role")
    .eq("user_id", userId)
    .eq("role", "admin")
    .maybeSingle();
  if (error) throw new Error(error.message);
  if (data) throw new Error(denial);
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
    await ensureNonAdminTarget(data.user_id, "admin_support_target_forbidden");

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
    await logAudit(context.userId, "user.support_viewed", "user", data.user_id);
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
    await getActiveTarget(data.user_id);
    await ensureNonAdminTarget(data.user_id, "admin_recovery_target_forbidden");
    const { data: authTarget, error: lookupError } = await supabaseAdmin.auth.admin.getUserById(
      data.user_id,
    );
    if (lookupError || authTarget.user?.id !== data.user_id || !authTarget.user.email) {
      throw new Error("כתובת האימייל לשחזור אינה זמינה");
    }
    const redirectTo = resolvePublicPasswordResetRedirect({
      VITE_PASSWORD_RESET_REDIRECT_URL:
        process.env.VITE_PASSWORD_RESET_REDIRECT_URL ??
        import.meta.env.VITE_PASSWORD_RESET_REDIRECT_URL,
      VITE_AUTH_REDIRECT_ALLOWED_ORIGINS:
        process.env.VITE_AUTH_REDIRECT_ALLOWED_ORIGINS ??
        import.meta.env.VITE_AUTH_REDIRECT_ALLOWED_ORIGINS,
    });
    if (!redirectTo) throw new Error("שחזור הסיסמה אינו מוגדר כעת");
    const confirm = await beginAdminAudit(
      context.userId,
      "user.password_reset_sent",
      "user",
      data.user_id,
    );
    const { error } = await supabaseAdmin.auth.resetPasswordForEmail(authTarget.user.email, {
      redirectTo,
    });
    if (error) throw new Error(error.message);
    await confirm();
    return { ok: true };
  });
