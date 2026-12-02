import { beforeEach, describe, expect, it, vi } from "vitest";

const io = vi.hoisted(() => ({
  from: vi.fn(),
  role: vi.fn(),
  target: vi.fn(),
  recoveryEmail: vi.fn(),
  getAuthTarget: vi.fn(),
  begin: vi.fn(),
  completed: vi.fn(),
  audit: vi.fn(),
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
        return (input: { data: unknown; context: unknown }) =>
          run({ data: validator(input.data), context: input.context });
      },
    };
  },
}));
vi.mock("@/integrations/supabase/auth-middleware", () => ({ requireSupabaseAuth: {} }));
vi.mock("@/integrations/supabase/client.server", () => ({
  supabaseAdmin: {
    from: io.from,
    auth: { admin: { getUserById: io.getAuthTarget }, resetPasswordForEmail: io.recoveryEmail },
  },
}));
vi.mock("@/lib/audit.server", () => ({ logAudit: io.audit, beginAdminAudit: io.begin }));

import { adminOpenSupportView, adminSendPasswordReset } from "@/lib/impersonation.functions";

type Input = { data: { user_id: string }; context: { userId: string } };
const openView = adminOpenSupportView as unknown as (input: Input) => Promise<unknown>;
const reset = adminSendPasswordReset as unknown as (input: Input) => Promise<unknown>;
const targetId = "00000000-0000-4000-8000-000000000002";
const input = () => ({
  data: { user_id: targetId },
  context: { userId: "admin-a", supabase: { from: io.from } },
});

beforeEach(() => {
  io.role.mockReset().mockResolvedValue({ data: { role: "admin" }, error: null });
  io.target.mockReset().mockResolvedValue({
    data: {
      email: "user@example.test",
      display_name: "User",
      status: "active",
      deleted_at: null,
      pii_archived_at: null,
    },
    error: null,
  });
  io.getAuthTarget.mockReset();
  io.getAuthTarget.mockResolvedValue({
    data: { user: { id: targetId, email: "auth-owner@example.test" } },
    error: null,
  });
  io.recoveryEmail.mockReset().mockResolvedValue({ data: {}, error: null });
  io.begin.mockReset().mockResolvedValue(io.completed);
  io.completed.mockReset();
  vi.stubEnv("VITE_PASSWORD_RESET_REDIRECT_URL", "https://app.example.test/reset-password");
  vi.stubEnv("VITE_AUTH_REDIRECT_ALLOWED_ORIGINS", "https://app.example.test");
  io.audit.mockReset();
  io.from.mockReset().mockImplementation((table: string) => {
    if (table === "user_roles")
      return { select: () => ({ eq: () => ({ eq: () => ({ maybeSingle: io.role }) }) }) };
    if (table === "profiles") return { select: () => ({ eq: () => ({ maybeSingle: io.target }) }) };
    if (table === "operators")
      return {
        select: () => ({
          eq: () => ({ is: () => ({ maybeSingle: async () => ({ data: null, error: null }) }) }),
        }),
      };
    if (table === "conversations")
      return {
        select: () => ({
          eq: () => ({ order: () => ({ limit: async () => ({ data: [], error: null }) }) }),
        }),
      };
    throw new Error(`Unexpected table: ${table}`);
  });
});

describe("admin user link generation", () => {
  it.each([
    ["blocked", { status: "blocked", deleted_at: null, pii_archived_at: null }],
    ["archived", { status: "active", deleted_at: "2026-11-26T00:00:00Z", pii_archived_at: null }],
    [
      "PII archived",
      { status: "active", deleted_at: null, pii_archived_at: "2026-11-26T00:00:00Z" },
    ],
  ])("does not create links for a %s user", async (_case, state) => {
    io.target.mockResolvedValue({ data: { email: "user@example.test", ...state }, error: null });
    await expect(openView(input())).rejects.toThrow();
    await expect(reset(input())).rejects.toThrow();
    expect(io.recoveryEmail).not.toHaveBeenCalled();
    expect(io.audit).not.toHaveBeenCalled();
  });

  it("does not mask a failed profile lookup as a missing user", async () => {
    io.target.mockResolvedValue({ data: null, error: { message: "db unavailable" } });
    await expect(openView(input())).rejects.toThrow("db unavailable");
    await expect(reset(input())).rejects.toThrow("db unavailable");
    expect(io.recoveryEmail).not.toHaveBeenCalled();
  });

  it("opens an audited support view under the admin's identity", async () => {
    io.role.mockResolvedValueOnce({ data: { role: "admin" }, error: null });
    io.role.mockResolvedValueOnce({ data: null, error: null });
    await expect(openView(input())).resolves.toEqual({
      email: "user@example.test",
      display_name: "User",
      conversations: [],
    });
    expect(io.audit).toHaveBeenCalledWith("admin-a", "user.support_viewed", "user", targetId);
    expect(io.recoveryEmail).not.toHaveBeenCalled();
  });

  it("sends recovery only to the Auth owner's address and returns a status", async () => {
    io.role
      .mockResolvedValueOnce({ data: { role: "admin" }, error: null })
      .mockResolvedValueOnce({ data: null, error: null });
    await expect(reset(input())).resolves.toEqual({ ok: true });
    expect(io.getAuthTarget).toHaveBeenCalledWith(targetId);
    expect(io.recoveryEmail).toHaveBeenCalledWith("auth-owner@example.test", {
      redirectTo: "https://app.example.test/reset-password",
    });
    expect(io.completed).toHaveBeenCalledOnce();
  });

  it("rejects an admin target before contacting the recovery provider", async () => {
    await expect(reset(input())).rejects.toThrow("admin_recovery_target_forbidden");
    expect(io.getAuthTarget).not.toHaveBeenCalled();
    expect(io.recoveryEmail).not.toHaveBeenCalled();
  });

  it("does not send a recovery email when its audit intent fails", async () => {
    io.role
      .mockResolvedValueOnce({ data: { role: "admin" }, error: null })
      .mockResolvedValueOnce({ data: null, error: null });
    io.begin.mockRejectedValueOnce(new Error("audit_write_failed"));
    await expect(reset(input())).rejects.toThrow("audit_write_failed");
    expect(io.recoveryEmail).not.toHaveBeenCalled();
  });

  it("does not report a rejected delivery as sent", async () => {
    io.role
      .mockResolvedValueOnce({ data: { role: "admin" }, error: null })
      .mockResolvedValueOnce({ data: null, error: null });
    io.recoveryEmail.mockResolvedValueOnce({ error: { message: "provider unavailable" } });
    await expect(reset(input())).rejects.toThrow("provider unavailable");
    expect(io.completed).not.toHaveBeenCalled();
  });

  it("withholds support data when the audit write fails", async () => {
    io.role
      .mockResolvedValueOnce({ data: { role: "admin" }, error: null })
      .mockResolvedValueOnce({ data: null, error: null });
    io.audit.mockRejectedValueOnce(new Error("audit_write_failed"));
    await expect(openView(input())).rejects.toThrow("audit_write_failed");
    expect(io.recoveryEmail).not.toHaveBeenCalled();
  });

  it("does not issue an impersonation link for another admin", async () => {
    await expect(openView(input())).rejects.toThrow("admin");
    expect(io.recoveryEmail).not.toHaveBeenCalled();
    expect(io.audit).not.toHaveBeenCalled();
  });

  it("fails closed when the target admin-role lookup fails", async () => {
    io.role.mockResolvedValueOnce({ data: { role: "admin" }, error: null });
    io.role.mockResolvedValueOnce({ data: null, error: { message: "role lookup failed" } });
    await expect(openView(input())).rejects.toThrow("role lookup failed");
    expect(io.recoveryEmail).not.toHaveBeenCalled();
    expect(io.audit).not.toHaveBeenCalled();
  });
});
