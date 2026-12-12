import { createServerFn } from "@tanstack/react-start";
import type { SupabaseClient } from "@supabase/supabase-js";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { supabaseAdmin } from "@/integrations/supabase/client.server";
import type { Database } from "@/integrations/supabase/types";
import { beginAdminAudit } from "@/lib/audit.server";

type AppRole = "admin" | "operator" | "client";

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

async function setSingleRole(supabase: SupabaseClient<Database>, userId: string, role: AppRole) {
  const { data, error } = await supabase.rpc("admin_set_user_role", {
    _user_id: userId,
    _new_role: role,
  });
  if (error) throw new Error(error.message);
  if (data !== true) throw new Error("role_change_not_confirmed");
}

async function saveOperatorConfiguration(
  supabase: SupabaseClient<Database>,
  userId: string,
  operation: "create" | "promote" | "update",
  data: {
    full_name: string;
    is_active: boolean;
    availability_status?: Database["public"]["Enums"]["availability_status"];
    character_ids?: string[];
  },
) {
  const { data: operatorId, error } = await supabase.rpc("admin_save_operator_configuration", {
    _user_id: userId,
    _operation: operation,
    _full_name: data.full_name,
    _is_active: data.is_active,
    _availability_status: data.availability_status ?? (data.is_active ? "available" : "offline"),
    _character_ids: data.character_ids ?? null,
  });
  if (error) throw new Error(error.message);
  if (!operatorId) throw new Error("operator_configuration_not_confirmed");
  return operatorId;
}

async function getOperatorAdminContext(operatorId: string) {
  const { data: operator, error } = await supabaseAdmin
    .from("operators")
    .select("id, user_id, deleted_at")
    .eq("id", operatorId)
    .maybeSingle();
  if (error) throw new Error(error.message);
  if (!operator) throw new Error("עובד לא נמצא");

  const { data: roles, error: rolesError } = await supabaseAdmin
    .from("user_roles")
    .select("role")
    .eq("user_id", operator.user_id);
  if (rolesError) throw new Error(rolesError.message);

  return {
    operator,
    isAdminUser: (roles ?? []).some((row) => row.role === "admin"),
    isOperatorUser: (roles ?? []).some((row) => row.role === "operator"),
  };
}

export const adminListOperators = createServerFn({ method: "GET" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) =>
    z
      .object({
        show_archived_only: z.boolean().default(false),
      })
      .parse(d ?? {}),
  )
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);

    let query = supabaseAdmin
      .from("operators")
      .select("id, user_id, full_name, is_active, availability_status, created_at, deleted_at")
      .order("created_at", { ascending: false });

    if (data.show_archived_only) {
      query = query.not("deleted_at", "is", null);
    } else {
      query = query.is("deleted_at", null);
    }

    const { data: ops, error } = await query;
    if (error) throw new Error(error.message);

    const opsList = ops ?? [];
    const ids = opsList.map((operator) => operator.id);
    const userIds = opsList.map((operator) => operator.user_id);

    const [rolesResult, assignsResult, convsResult, profsResult, walletsResult] = await Promise.all(
      [
        userIds.length
          ? supabaseAdmin.from("user_roles").select("user_id, role").in("user_id", userIds)
          : Promise.resolve({ data: [] as { user_id: string; role: AppRole }[], error: null }),
        ids.length
          ? supabaseAdmin
              .from("character_operator_assignments")
              .select("operator_id")
              .in("operator_id", ids)
          : Promise.resolve({ data: [] as { operator_id: string }[], error: null }),
        ids.length
          ? supabaseAdmin
              .from("conversations")
              .select("assigned_operator_id, status")
              .in("assigned_operator_id", ids)
          : Promise.resolve({
              data: [] as { assigned_operator_id: string | null; status: string }[],
              error: null,
            }),
        userIds.length
          ? supabaseAdmin.from("profiles").select("user_id, email").in("user_id", userIds)
          : Promise.resolve({
              data: [] as { user_id: string; email: string | null }[],
              error: null,
            }),
        ids.length
          ? supabaseAdmin
              .from("operator_point_wallets")
              .select("operator_id, balance")
              .in("operator_id", ids)
          : Promise.resolve({
              data: [] as { operator_id: string; balance: number }[],
              error: null,
            }),
      ],
    );
    for (const result of [rolesResult, assignsResult, convsResult, profsResult, walletsResult]) {
      if (result.error) throw new Error(result.error.message);
    }
    const roles = rolesResult.data;
    const assigns = assignsResult.data;
    const convs = convsResult.data;
    const profs = profsResult.data;
    const wallets = walletsResult.data;

    const rolesByUser = new Map<string, Set<AppRole>>();
    (roles ?? []).forEach((row) => {
      const set = rolesByUser.get(row.user_id) ?? new Set<AppRole>();
      set.add(row.role as AppRole);
      rolesByUser.set(row.user_id, set);
    });

    const charsCount = new Map<string, number>();
    (assigns ?? []).forEach((row) =>
      charsCount.set(row.operator_id, (charsCount.get(row.operator_id) ?? 0) + 1),
    );

    const activeCount = new Map<string, number>();
    (convs ?? []).forEach((row) => {
      if (row.status !== "closed" && row.assigned_operator_id) {
        activeCount.set(
          row.assigned_operator_id,
          (activeCount.get(row.assigned_operator_id) ?? 0) + 1,
        );
      }
    });

    const emailMap = new Map<string, string | null>();
    (profs ?? []).forEach((row) => emailMap.set(row.user_id, row.email));
    const walletMap = new Map<string, number>();
    (wallets ?? []).forEach((row) => walletMap.set(row.operator_id, row.balance));

    return opsList
      .filter((operator) => {
        const roles = rolesByUser.get(operator.user_id);
        return roles?.has("operator") || roles?.has("admin");
      })
      .map((operator) => ({
        ...operator,
        email: emailMap.get(operator.user_id) ?? null,
        role: rolesByUser.get(operator.user_id)?.has("admin") ? "admin" : "operator",
        chars: charsCount.get(operator.id) ?? 0,
        active: activeCount.get(operator.id) ?? 0,
        credit_balance: walletMap.get(operator.id) ?? 0,
      }));
  });

export const adminCreateOperatorUser = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) =>
    z
      .object({
        email: z.string().email().max(255),
        password: z.string().min(8).max(128),
        full_name: z.string().trim().min(1).max(120),
        is_active: z.boolean().default(true),
        character_ids: z.array(z.string().uuid()).max(50).default([]),
        operation_id: z.string().uuid(),
      })
      .parse(d),
  )
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);

    const characterIds = [...data.character_ids].sort();
    const { data: begun, error: beginError } = await supabaseAdmin.rpc(
      "begin_operator_provisioning_for_server",
      {
        _operation_id: data.operation_id,
        _actor: context.userId,
        _email: data.email.toLowerCase(),
        _full_name: data.full_name,
        _is_active: data.is_active,
        _character_ids: characterIds,
      },
    );
    if (beginError) throw new Error(beginError.message);
    if (begun !== true) throw new Error("operator_provisioning_intent_not_confirmed");

    const findProvisionedUser = async () => {
      const { data: userId, error } = await supabaseAdmin.rpc(
        "find_operator_provisioned_auth_for_server",
        { _operation_id: data.operation_id },
      );
      if (error) throw new Error(error.message);
      return userId;
    };
    let userId = await findProvisionedUser();
    if (!userId) {
      const { error } = await supabaseAdmin.auth.admin.createUser({
        email: data.email.toLowerCase(),
        password: data.password,
        email_confirm: true,
        user_metadata: { display_name: data.full_name },
        app_metadata: {
          registration_origin: "admin_provisioned",
          provisioning_operation_id: data.operation_id,
        },
      });
      userId = await findProvisionedUser();
      if (!userId) throw new Error(error?.message ?? "provisioned_auth_user_not_confirmed");
    }
    const { data: operatorId, error: finishError } = await context.supabase.rpc(
      "finish_operator_provisioning",
      { _operation_id: data.operation_id },
    );
    if (finishError) throw new Error(finishError.message);
    if (!operatorId) throw new Error("operator_configuration_not_confirmed");
    return { user_id: userId, operator_id: operatorId };
  });

export const adminPromoteClientToOperator = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) =>
    z
      .object({
        email: z.string().email().max(255),
        full_name: z.string().trim().min(1).max(120),
        is_active: z.boolean().default(true),
        character_ids: z.array(z.string().uuid()).max(50).default([]),
      })
      .parse(d),
  )
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);

    const { data: profile, error: profileError } = await supabaseAdmin
      .from("profiles")
      .select("user_id")
      .eq("email", data.email.toLowerCase())
      .maybeSingle();
    if (profileError) throw new Error(profileError.message);
    if (!profile) throw new Error("לא נמצא משתמש רשום עם האימייל הזה");
    if (profile.user_id === context.userId) throw new Error("לא ניתן לשנות את התפקיד של עצמך מכאן");

    const { data: roles, error: rolesError } = await supabaseAdmin
      .from("user_roles")
      .select("role")
      .eq("user_id", profile.user_id);
    if (rolesError) throw new Error(rolesError.message);
    if (roles?.length !== 1 || roles[0].role !== "client") {
      throw new Error("client_role_required");
    }

    const operatorId = await saveOperatorConfiguration(
      context.supabase,
      profile.user_id,
      "promote",
      data,
    );
    return { user_id: profile.user_id, operator_id: operatorId };
  });

export const adminUpdateOperator = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) =>
    z
      .object({
        operator_id: z.string().uuid(),
        full_name: z.string().trim().min(1).max(120),
        is_active: z.boolean(),
        availability_status: z.enum(["available", "busy", "offline"]),
        character_ids: z.array(z.string().uuid()).max(50).optional(),
      })
      .parse(d),
  )
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);

    const { operator, isAdminUser } = await getOperatorAdminContext(data.operator_id);
    if (operator.deleted_at) throw new Error("archived_operator_update_forbidden");
    if (!data.is_active && (operator.user_id === context.userId || isAdminUser)) {
      throw new Error("לא ניתן להשבית חשבון אדמין");
    }

    await saveOperatorConfiguration(context.supabase, operator.user_id, "update", data);
    return { ok: true };
  });

export const adminSetOperatorPassword = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) =>
    z.object({ operator_id: z.string().uuid(), password: z.string().min(8).max(128) }).parse(d),
  )
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);
    const { operator, isAdminUser, isOperatorUser } = await getOperatorAdminContext(
      data.operator_id,
    );
    if (
      operator.deleted_at ||
      operator.user_id === context.userId ||
      isAdminUser ||
      !isOperatorUser
    ) {
      throw new Error("אפשר לקבוע סיסמה רק לחשבון עובד שאינו אדמין ולא הועבר לארכיון");
    }

    const { data: profiles, error } = await supabaseAdmin
      .from("profiles")
      .select("user_id, status, deleted_at, pii_archived_at")
      .in("user_id", [context.userId, operator.user_id]);
    if (error) throw new Error("בדיקת מצב החשבונות נכשלה");
    const active = (id: string) =>
      profiles?.some(
        (profile) =>
          profile.user_id === id &&
          profile.status === "active" &&
          !profile.deleted_at &&
          !profile.pii_archived_at,
      );
    if (!active(context.userId) || !active(operator.user_id)) {
      throw new Error("רק אדמין פעיל יכול לקבוע סיסמה לחשבון עובד פעיל");
    }

    const confirm = await beginAdminAudit(
      context.userId,
      "operator.password_set",
      "operator",
      operator.id,
      { user_id: operator.user_id },
    );
    const result = await supabaseAdmin.auth.admin
      .updateUserById(operator.user_id, { password: data.password })
      .catch(() => null);
    if (result?.error || result?.data.user?.id !== operator.user_id) {
      throw new Error("לא ניתן לעדכן את סיסמת העובד. ודא שהיא עומדת בדרישות הסיסמה.");
    }
    await confirm().catch(() => {
      throw new Error("הסיסמה עודכנה, אך השלמת הרישום ביומן הפעולות לא אושרה");
    });
    return { ok: true };
  });

export const adminConvertOperatorToClient = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => z.object({ operator_id: z.string().uuid() }).parse(d))
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);

    const { operator, isAdminUser } = await getOperatorAdminContext(data.operator_id);
    if (operator.user_id === context.userId)
      throw new Error("לא ניתן לשנות את התפקיד של עצמך מכאן");
    if (isAdminUser) throw new Error("לא ניתן להפוך אדמין ללקוח מעמוד העובדים");

    // admin_set_user_role records the role transition in the same transaction.
    await setSingleRole(context.supabase, operator.user_id, "client");

    return { ok: true };
  });

export const adminArchiveOperator = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => z.object({ operator_id: z.string().uuid() }).parse(d))
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);

    const { operator, isAdminUser } = await getOperatorAdminContext(data.operator_id);
    if (operator.user_id === context.userId)
      throw new Error("לא ניתן למחוק את רשומת העובד של עצמך מכאן");
    if (isAdminUser) throw new Error("לא ניתן למחוק או לארכב חשבון אדמין");

    const confirm = await beginAdminAudit(
      context.userId,
      "operator.archived",
      "operator",
      operator.id,
      { user_id: operator.user_id },
    );
    const { error } = await supabaseAdmin
      .from("operators")
      .update({
        is_active: false,
        availability_status: "offline",
        deleted_at: new Date().toISOString(),
      })
      .eq("id", operator.id);
    if (error) throw new Error(error.message);

    await confirm();

    return { ok: true };
  });

export const adminRestoreOperator = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => z.object({ operator_id: z.string().uuid() }).parse(d))
  .handler(async ({ data, context }) => {
    await ensureAdmin(context.userId);

    const { operator } = await getOperatorAdminContext(data.operator_id);

    const confirm = await beginAdminAudit(
      context.userId,
      "operator.restored",
      "operator",
      operator.id,
      { user_id: operator.user_id, restored_as_active: false },
    );
    const { error } = await supabaseAdmin
      .from("operators")
      .update({
        deleted_at: null,
        is_active: false,
        availability_status: "offline",
      })
      .eq("id", operator.id);
    if (error) throw new Error(error.message);

    await confirm();

    return { ok: true };
  });
