import { beforeEach, describe, expect, it, vi } from "vitest";

const io = vi.hoisted(() => ({
  from: vi.fn(),
  rpc: vi.fn(),
  serviceRpc: vi.fn(),
  createUser: vi.fn(),
  updateUserById: vi.fn(),
  callerRole: vi.fn(),
  resetProfiles: vi.fn(),
  audit: vi.fn(),
  intent: vi.fn(),
  operatorInsert: vi.fn(),
  operatorUpdate: vi.fn(),
  operatorRecord: vi.fn(),
  clientProfileRead: vi.fn(),
  roleDelete: vi.fn(),
  roleInsert: vi.fn(),
  targetRoles: vi.fn(),
  inviteInsert: vi.fn(),
}));

vi.mock("@tanstack/react-start", () => ({
  createServerFn: () => {
    let validator: (value: unknown) => unknown;
    return {
      middleware() {
        return this;
      },
      inputValidator(next: (value: unknown) => unknown) {
        validator = next;
        return this;
      },
      handler(run: (input: { data: unknown; context: unknown }) => Promise<unknown>) {
        return async (input: { data: unknown; context: unknown }) =>
          run({ data: validator(input.data), context: input.context });
      },
    };
  },
}));
vi.mock("@/integrations/supabase/auth-middleware", () => ({ requireSupabaseAuth: {} }));
vi.mock("@/integrations/supabase/client.server", () => ({
  supabaseAdmin: {
    from: io.from,
    rpc: io.serviceRpc,
    auth: { admin: { createUser: io.createUser, updateUserById: io.updateUserById } },
  },
}));
vi.mock("@/lib/audit.server", () => ({ beginAdminAudit: io.intent }));

import {
  adminConvertOperatorToClient,
  adminCreateOperatorUser,
  adminPromoteClientToOperator,
  adminSetOperatorPassword,
  adminUpdateOperator,
} from "@/lib/admin-operators.functions";
import { adminCreateInvite } from "@/lib/invites.functions";

const adminId = "00000000-0000-4000-8000-000000000001";
const userId = "00000000-0000-4000-8000-000000000002";
const operatorId = "00000000-0000-4000-8000-000000000003";
const context = { userId: adminId, supabase: { rpc: io.rpc } };
const create = adminCreateOperatorUser as unknown as (input: unknown) => Promise<unknown>;
const promote = adminPromoteClientToOperator as unknown as (input: unknown) => Promise<unknown>;
const invite = adminCreateInvite as unknown as (input: unknown) => Promise<unknown>;
const convert = adminConvertOperatorToClient as unknown as (input: unknown) => Promise<unknown>;
const update = adminUpdateOperator as unknown as (input: unknown) => Promise<unknown>;
const setPassword = adminSetOperatorPassword as unknown as (input: unknown) => Promise<unknown>;

beforeEach(() => {
  vi.clearAllMocks();
  io.rpc.mockImplementation(async (name: string) => ({
    data:
      name === "admin_save_operator_configuration" || name === "finish_operator_provisioning"
        ? operatorId
        : true,
    error: null,
  }));
  io.serviceRpc.mockImplementation(async (name: string) => ({
    data:
      name === "begin_operator_provisioning_for_server"
        ? true
        : io.createUser.mock.calls.length
          ? userId
          : null,
    error: null,
  }));
  io.intent.mockResolvedValue(io.audit);
  io.audit.mockResolvedValue(undefined);
  io.createUser.mockResolvedValue({ data: { user: { id: userId } }, error: null });
  io.updateUserById.mockResolvedValue({ data: { user: { id: userId } }, error: null });
  io.callerRole.mockReturnValue({ role: "admin" });
  io.resetProfiles.mockReturnValue(
    [adminId, userId].map((id) => ({
      user_id: id,
      status: "active",
      deleted_at: null,
      pii_archived_at: null,
    })),
  );
  io.operatorInsert.mockReturnValue({
    select: () => ({ single: async () => ({ data: { id: operatorId }, error: null }) }),
  });
  io.operatorUpdate.mockReturnValue({
    eq: () => ({
      data: null,
      error: null,
      select: () => ({ single: async () => ({ data: { id: operatorId }, error: null }) }),
    }),
  });
  io.operatorRecord.mockReturnValue({ id: operatorId, user_id: userId, deleted_at: null });
  io.clientProfileRead.mockReturnValue({
    eq: () => ({ maybeSingle: async () => ({ data: null, error: null }) }),
  });
  io.roleDelete.mockReturnValue({ eq: () => ({ error: null }) });
  io.roleInsert.mockResolvedValue({ error: null });
  io.targetRoles.mockReturnValue([{ role: "client" }]);
  io.from.mockImplementation((table: string) => {
    if (table === "invites") return { insert: io.inviteInsert };
    if (table === "user_roles")
      return {
        select: () => ({
          eq: () => ({
            eq: () => ({ maybeSingle: async () => ({ data: io.callerRole(), error: null }) }),
            data: io.targetRoles(),
            error: null,
          }),
        }),
        delete: io.roleDelete,
        insert: io.roleInsert,
      };
    if (table === "profiles")
      return {
        select: () => ({
          eq: () => ({ maybeSingle: async () => ({ data: { user_id: userId }, error: null }) }),
          in: async () => ({ data: io.resetProfiles(), error: null }),
        }),
        update: () => ({ eq: async () => ({ error: null }) }),
      };
    if (table === "operators")
      return {
        select: (fields: string) => ({
          eq: () => ({
            maybeSingle: async () => ({
              data: fields.includes("user_id")
                ? fields.includes("deleted_at")
                  ? io.operatorRecord()
                  : { id: operatorId, user_id: userId }
                : { id: operatorId },
              error: null,
            }),
          }),
        }),
        insert: io.operatorInsert,
        update: io.operatorUpdate,
      };
    if (table === "character_operator_assignments")
      return { select: () => ({ eq: async () => ({ data: [], error: null }) }) };
    if (table === "client_profiles")
      return { select: io.clientProfileRead, insert: vi.fn().mockResolvedValue({ error: null }) };
    throw new Error(`Unexpected table: ${table}`);
  });
});

describe("admin sets an operator's password", () => {
  const password = "  chosen-password-42  ";
  const request = { data: { operator_id: operatorId, password }, context };

  it("writes an audit intent before changing the exact chosen password and never logs it", async () => {
    io.targetRoles.mockReturnValue([{ role: "operator" }]);
    await expect(setPassword(request)).resolves.toEqual({ ok: true });
    expect(io.updateUserById).toHaveBeenCalledExactlyOnceWith(userId, { password });
    expect(io.intent).toHaveBeenCalledExactlyOnceWith(
      adminId,
      "operator.password_set",
      "operator",
      operatorId,
      { user_id: userId },
    );
    expect(io.audit).toHaveBeenCalledExactlyOnceWith();
    expect(io.intent.mock.invocationCallOrder[0]).toBeLessThan(
      io.updateUserById.mock.invocationCallOrder[0],
    );
    expect(io.audit.mock.invocationCallOrder[0]).toBeGreaterThan(
      io.updateUserById.mock.invocationCallOrder[0],
    );
  });

  it.each(["", "short", "a".repeat(129)])(
    "rejects passwords outside the existing policy",
    async (invalid) => {
      await expect(
        setPassword({ ...request, data: { ...request.data, password: invalid } }),
      ).rejects.toThrow();
      expect(io.updateUserById).not.toHaveBeenCalled();
    },
  );

  it.each([
    ["no caller role", () => io.callerRole.mockReturnValue(null)],
    [
      "inactive caller",
      () => io.resetProfiles.mockReturnValue([{ user_id: userId, status: "active" }]),
    ],
    [
      "archived operator",
      () =>
        io.operatorRecord.mockReturnValue({
          id: operatorId,
          user_id: userId,
          deleted_at: "archived",
        }),
    ],
    [
      "admin target",
      () => io.targetRoles.mockReturnValue([{ role: "operator" }, { role: "admin" }]),
    ],
    ["client target", () => io.targetRoles.mockReturnValue([{ role: "client" }])],
    [
      "archived profile",
      () =>
        io.resetProfiles.mockReturnValue([
          { user_id: adminId, status: "active", deleted_at: null, pii_archived_at: null },
          { user_id: userId, status: "active", deleted_at: null, pii_archived_at: "archived" },
        ]),
    ],
  ])("does not reset for %s", async (_name, configure) => {
    io.targetRoles.mockReturnValue([{ role: "operator" }]);
    configure();
    await expect(setPassword(request)).rejects.toThrow();
    expect(io.intent).not.toHaveBeenCalled();
    expect(io.updateUserById).not.toHaveBeenCalled();
  });

  it("does not reset if audit intent fails", async () => {
    io.targetRoles.mockReturnValue([{ role: "operator" }]);
    io.intent.mockRejectedValueOnce(new Error("audit_write_failed"));
    await expect(setPassword(request)).rejects.toThrow("audit_write_failed");
    expect(io.updateUserById).not.toHaveBeenCalled();
  });

  it("does not confirm or expose provider details when the password change fails", async () => {
    io.targetRoles.mockReturnValue([{ role: "operator" }]);
    io.updateUserById.mockResolvedValueOnce({ data: { user: null }, error: { message: password } });
    await expect(setPassword(request)).rejects.toThrow("לא ניתן לעדכן את סיסמת העובד");
    expect(io.audit).not.toHaveBeenCalled();
  });
});

describe("operator role transitions", () => {
  it("creates an operator through the authenticated transaction without a duplicate insert", async () => {
    await expect(
      create({
        data: {
          email: "operator@example.test",
          password: "password123",
          full_name: "Operator",
          operation_id: "00000000-0000-4000-8000-000000000004",
        },
        context,
      }),
    ).resolves.toEqual({ user_id: userId, operator_id: operatorId });
    expect(io.rpc).toHaveBeenCalledExactlyOnceWith("finish_operator_provisioning", {
      _operation_id: "00000000-0000-4000-8000-000000000004",
    });
    expect(io.serviceRpc).toHaveBeenCalledWith(
      "begin_operator_provisioning_for_server",
      expect.objectContaining({ _actor: adminId, _email: "operator@example.test" }),
    );
    expect(io.createUser).toHaveBeenCalledWith(
      expect.objectContaining({
        app_metadata: expect.objectContaining({
          provisioning_operation_id: "00000000-0000-4000-8000-000000000004",
        }),
      }),
    );
    expect(io.operatorInsert).not.toHaveBeenCalled();
    expect(io.roleDelete).not.toHaveBeenCalled();
  });

  it("resumes the marked Auth user when configuration fails after provisioning", async () => {
    const request = {
      data: {
        email: "operator@example.test",
        password: "password123",
        full_name: "Operator",
        operation_id: "00000000-0000-4000-8000-000000000004",
      },
      context,
    };
    io.rpc.mockResolvedValueOnce({ data: null, error: { message: "configuration_unavailable" } });
    await expect(create(request)).rejects.toThrow("configuration_unavailable");
    await expect(create(request)).resolves.toEqual({ user_id: userId, operator_id: operatorId });
    expect(io.createUser).toHaveBeenCalledTimes(1);
    expect(io.rpc).toHaveBeenCalledTimes(2);
  });

  it("passes a 51-character onboarding roster through both server boundaries", async () => {
    const ids = Array.from(
      { length: 51 },
      (_, index) => "14150000-0000-4000-8000-" + String(index + 101).padStart(12, "0"),
    );
    const data = { email: "operator@example.test", full_name: "Worker", character_ids: ids };
    await promote({ data, context });
    expect(io.rpc).toHaveBeenCalledWith(
      "admin_save_operator_configuration",
      expect.objectContaining({ _character_ids: ids }),
    );
    await create({
      data: {
        ...data,
        password: "synthetic",
        operation_id: "14150000-0000-4000-8000-000000000004",
      },
      context,
    });
    expect(io.serviceRpc).toHaveBeenCalledWith(
      "begin_operator_provisioning_for_server",
      expect.objectContaining({ _character_ids: ids }),
    );
  });

  it("writes the explicit invite exclusions even with no selected characters", async () => {
    io.serviceRpc.mockReturnValueOnce({ maybeSingle: async () => ({ data: null, error: null }) });
    io.inviteInsert.mockReturnValueOnce({
      select: () => ({ single: async () => ({ data: { id: "invitation" }, error: null }) }),
    });
    const ids = Array.from(
      { length: 52 },
      (_, index) => "14150000-0000-4000-8000-" + String(index + 101).padStart(12, "0"),
    );
    const data = {
      email: "invite@example.test",
      full_name: "Worker",
      character_ids: [],
      excluded_character_ids: ids,
    };
    await invite({ data, context });
    expect(io.inviteInsert).toHaveBeenCalledExactlyOnceWith(expect.objectContaining(data));
    expect(io.audit).toHaveBeenCalledExactlyOnceWith("invitation");
  });

  it("does not confirm an invite without its insert receipt", async () => {
    io.serviceRpc.mockReturnValueOnce({ maybeSingle: async () => ({ data: null, error: null }) });
    io.inviteInsert.mockReturnValueOnce({
      select: () => ({ single: async () => ({ data: {}, error: null }) }),
    });
    await expect(
      invite({
        data: {
          email: "invite@example.test",
          full_name: "Worker",
          excluded_character_ids: [userId],
        },
        context,
      }),
    ).rejects.toThrow("invite_creation_not_confirmed");
    expect(io.audit).not.toHaveBeenCalled();
  });

  it("promotes a client through the authenticated transaction", async () => {
    await expect(
      promote({ data: { email: "client@example.test", full_name: "Operator" }, context }),
    ).resolves.toEqual({ user_id: userId, operator_id: operatorId });
    expect(io.rpc).toHaveBeenCalledExactlyOnceWith("admin_save_operator_configuration", {
      _user_id: userId,
      _operation: "promote",
      _full_name: "Operator",
      _is_active: true,
      _availability_status: "available",
      _character_ids: [],
    });
    expect(io.roleDelete).not.toHaveBeenCalled();
  });

  it("does not promote another admin through the client-only action", async () => {
    io.targetRoles.mockReturnValue([{ role: "admin" }]);
    await expect(
      promote({ data: { email: "admin@example.test", full_name: "Admin" }, context }),
    ).rejects.toThrow("client");
    expect(io.rpc).not.toHaveBeenCalled();
  });

  it("does not promote a target with conflicting role rows", async () => {
    io.targetRoles.mockReturnValue([{ role: "client" }, { role: "admin" }]);
    await expect(
      promote({ data: { email: "admin@example.test", full_name: "Admin" }, context }),
    ).rejects.toThrow("client_role_required");
    expect(io.rpc).not.toHaveBeenCalled();
  });

  it("converts an operator through the authenticated transaction", async () => {
    await expect(convert({ data: { operator_id: operatorId }, context })).resolves.toEqual({
      ok: true,
    });
    expect(io.rpc).toHaveBeenCalledWith("admin_set_user_role", {
      _user_id: userId,
      _new_role: "client",
    });
    expect(io.roleDelete).not.toHaveBeenCalled();
    expect(io.operatorUpdate).not.toHaveBeenCalled();
    expect(io.clientProfileRead).not.toHaveBeenCalled();
  });

  it("stops after a rejected role transaction", async () => {
    io.rpc.mockResolvedValue({ data: null, error: { message: "role rejected" } });
    await expect(convert({ data: { operator_id: operatorId }, context })).rejects.toThrow(
      "role rejected",
    );
    expect(io.audit).not.toHaveBeenCalled();
  });

  it("does not treat an unconfirmed role transaction as success", async () => {
    io.rpc.mockResolvedValue({ data: false, error: null });
    await expect(convert({ data: { operator_id: operatorId }, context })).rejects.toThrow(
      "role_change_not_confirmed",
    );
    expect(io.audit).not.toHaveBeenCalled();
  });

  it("does not reactivate an archived operator through ordinary update", async () => {
    io.operatorRecord.mockReturnValue({
      id: operatorId,
      user_id: userId,
      deleted_at: "2026-11-26T00:00:00Z",
    });
    await expect(
      update({
        data: {
          operator_id: operatorId,
          full_name: "Operator",
          is_active: true,
          availability_status: "available",
        },
        context,
      }),
    ).rejects.toThrow("archived");
    expect(io.operatorUpdate).not.toHaveBeenCalled();
    expect(io.audit).not.toHaveBeenCalled();
  });

  it("still updates an active operator", async () => {
    await expect(
      update({
        data: {
          operator_id: operatorId,
          full_name: "Operator",
          is_active: true,
          availability_status: "available",
        },
        context,
      }),
    ).resolves.toEqual({ ok: true });
    expect(io.rpc).toHaveBeenCalledWith("admin_save_operator_configuration", {
      _user_id: userId,
      _operation: "update",
      _full_name: "Operator",
      _is_active: true,
      _availability_status: "available",
      _character_ids: null,
    });
    expect(io.operatorUpdate).not.toHaveBeenCalled();
    expect(io.audit).not.toHaveBeenCalled();
  });
});
