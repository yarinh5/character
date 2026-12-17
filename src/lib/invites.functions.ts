import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { createHash, randomBytes } from "crypto";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { supabaseAdmin } from "@/integrations/supabase/client.server";
import { beginAdminAudit } from "@/lib/audit.server";

async function ensureAdmin(userId: string) {
  const { data } = await supabaseAdmin
    .from("user_roles")
    .select("role")
    .eq("user_id", userId)
    .eq("role", "admin")
    .maybeSingle();
  if (!data) throw new Error("אין הרשאת מנהל");
}

const hash = (t: string) => createHash("sha256").update(t).digest("hex");

export const adminListInvites = createServerFn({ method: "GET" })
  .middleware([requireSupabaseAuth])
  .handler(async ({ context }) => {
    await ensureAdmin(context.userId);
    const { data, error } = await supabaseAdmin
      .from("invites")
      .select("id, email, full_name, character_ids, status, expires_at, accepted_at, created_at")
      .order("created_at", { ascending: false });
    if (error) throw new Error(error.message);
    return data ?? [];
  });

export const adminCreateInvite = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) =>
    z
      .object({
        email: z.string().email().max(255),
        full_name: z.string().trim().min(1).max(120),
        character_ids: z.array(z.string().uuid()).default([]),
        excluded_character_ids: z.array(z.string().uuid()).optional(),
      })
      .parse(d),
  )
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);
    await inviteAccount(data.email);
    const token = randomBytes(24).toString("hex");
    const token_hash = hash(token);

    const confirm = await beginAdminAudit(context.userId, "invite.created", "invite", undefined, {
      email: data.email,
      character_count: data.character_ids.length,
    });
    const { data: row, error } = await supabaseAdmin
      .from("invites")
      .insert({
        email: data.email.toLowerCase(),
        full_name: data.full_name,
        character_ids: data.character_ids,
        ...(data.excluded_character_ids && { excluded_character_ids: data.excluded_character_ids }),
        token_hash,
        invited_by: context.userId,
      })
      .select("id")
      .single();
    if (error) throw new Error(error.message);
    if (!row?.id) throw new Error("invite_creation_not_confirmed");

    await confirm(row.id);

    return { id: row.id, token };
  });

export const adminRevokeInvite = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => z.object({ id: z.string().uuid() }).parse(d))
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);
    const confirm = await beginAdminAudit(context.userId, "invite.revoked", "invite", data.id);
    const { error } = await supabaseAdmin
      .from("invites")
      .update({ status: "revoked" })
      .eq("id", data.id);
    if (error) throw new Error(error.message);
    await confirm();
    return { ok: true };
  });

async function inviteAccount(email: string) {
  const { data, error } = await supabaseAdmin
    .rpc("lookup_operator_invite_account_for_server", {
      _email: email,
    })
    .maybeSingle();
  if (error) throw new Error(error.message);
  if (data?.is_admin) throw new Error("לא ניתן להצטרף כעובד באמצעות חשבון מנהל");
  return data;
}

async function readInvite(token: string) {
  const { data, error } = await supabaseAdmin
    .from("invites")
    .select("email, full_name, status, expires_at, accepted_by")
    .eq("token_hash", hash(token))
    .maybeSingle();
  if (error) throw new Error(error.message);
  if (!data) throw new Error("הזמנה לא נמצאה");
  if (data.status === "accepted" && data.accepted_by) return data;
  if (data.status !== "pending") throw new Error("הזמנה לא תקפה");
  if (new Date(data.expires_at).getTime() <= Date.now()) throw new Error("הזמנה פגה");
  return data;
}

const inviteToken = z.object({ token: z.string().min(10).max(200) });

export const getInviteByToken = createServerFn({ method: "POST" })
  .inputValidator((d) => inviteToken.parse(d))
  .handler(async ({ data }) => {
    const invite = await readInvite(data.token);
    const existing = await inviteAccount(invite.email);
    return { email: invite.email, full_name: invite.full_name, existing_account: !!existing };
  });

export const prepareInviteAccount = createServerFn({ method: "POST" })
  .inputValidator((d) => inviteToken.extend({ password: z.string().min(8).max(128) }).parse(d))
  .handler(async ({ data }) => {
    const invite = await readInvite(data.token);
    if (await inviteAccount(invite.email)) return;
    if (invite.status !== "pending") throw new Error("הזמנה לא תקפה");
    const { error } = await supabaseAdmin.auth.admin.createUser({
      email: invite.email,
      password: data.password,
      email_confirm: true,
      user_metadata: { display_name: invite.full_name },
      app_metadata: { registration_origin: "admin_provisioned" },
    });
    // Two tabs can race account creation. Both must prove ownership in Auth.
    if (error && !(await inviteAccount(invite.email))) throw new Error(error.message);
  });

export const acceptInvite = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => inviteToken.parse(d))
  .handler(async ({ data, context }) => {
    const { error } = await context.supabase.rpc("accept_operator_invite", {
      _token_hash: hash(data.token),
    });
    if (error) throw new Error(error.message);
    return { ok: true };
  });
