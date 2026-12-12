import { beforeEach, describe, expect, it, vi } from "vitest";

const io = vi.hoisted(() => ({
  from: vi.fn(),
  auditInsert: vi.fn(),
  profileUpdate: vi.fn(),
  ban: vi.fn(),
}));
vi.mock("@tanstack/react-start", () => ({
  createServerFn: () => ({
    middleware() {
      return this;
    },
    inputValidator() {
      return this;
    },
    handler(handler: unknown) {
      return handler;
    },
  }),
}));
vi.mock("@/integrations/supabase/auth-middleware", () => ({ requireSupabaseAuth: {} }));
vi.mock("@/integrations/supabase/client.server", () => ({
  supabaseAdmin: { from: io.from, auth: { admin: { updateUserById: io.ban } } },
}));
import { adminArchiveClient } from "@/lib/admin-clients.functions";

const admin = "00000000-0000-4000-8000-000000000001";
const target = "00000000-0000-4000-8000-000000000002";
const archive = () =>
  (adminArchiveClient as unknown as (input: unknown) => Promise<unknown>)({
    context: { userId: admin },
    data: { user_id: target },
  });
let archivedAt: string | null;

beforeEach(() => {
  vi.resetAllMocks();
  archivedAt = null;
  io.auditInsert.mockResolvedValue({ error: null });
  io.ban.mockResolvedValue({
    data: { user: { id: target, banned_until: "2100-01-01T00:00:00Z" } },
    error: null,
  });
  io.profileUpdate.mockImplementation((patch: { deleted_at: string }) => ({
    eq: () => ({
      is: () => {
        archivedAt = patch.deleted_at;
        return { error: null };
      },
    }),
  }));
  io.from.mockImplementation((table: string) => {
    if (table === "audit_logs") return { insert: io.auditInsert };
    if (table === "user_roles")
      return {
        select: () => ({
          eq: () => ({
            eq: () => ({ maybeSingle: async () => ({ data: { role: "admin" }, error: null }) }),
            data: [{ role: "client" }],
            error: null,
          }),
        }),
      };
    if (table === "profiles")
      return {
        select: () => ({
          eq: () => ({
            maybeSingle: async () => ({
              data: {
                user_id: target,
                status: archivedAt ? "archived" : "active",
                deleted_at: archivedAt,
                pii_archived_at: null,
              },
              error: null,
            }),
          }),
        }),
        update: io.profileUpdate,
      };
    if (table === "client_profiles")
      return {
        select: () => ({
          eq: () => ({
            maybeSingle: async () => ({ data: { id: target }, error: null }),
          }),
        }),
      };
    throw new Error("Unexpected table " + table);
  });
});

describe("admin archive and durable audit", () => {
  it("stops before changing the profile or Auth when the audit sink fails", async () => {
    io.auditInsert.mockResolvedValueOnce({ error: { message: "unavailable" } });
    await expect(archive()).rejects.toThrow("audit_write_failed");
    expect(io.profileUpdate).not.toHaveBeenCalled();
    expect(io.ban).not.toHaveBeenCalled();
  });

  it("repairs a failed provider ban after the archive marker was committed", async () => {
    io.ban.mockResolvedValueOnce({ error: { message: "provider offline" } });
    await expect(archive()).rejects.toThrow("provider offline");
    const originalTime = archivedAt;
    expect(originalTime).toBeTruthy();
    expect(io.auditInsert.mock.calls.map(([row]) => row.action)).toEqual([
      "client.archived.requested",
    ]);
    await expect(archive()).resolves.toEqual({ ok: true });
    expect(archivedAt).toBe(originalTime);
    expect(io.profileUpdate).toHaveBeenCalledTimes(1);
    expect(io.ban).toHaveBeenCalledTimes(2);
    const [, retry, completed] = io.auditInsert.mock.calls.map(([row]) => row);
    expect(completed).toMatchObject({
      action: "client.archived",
      actor_user_id: admin,
      entity_id: target,
      metadata: { operation_id: retry.metadata.operation_id },
    });
  });

  it("keeps the durable intent and withholds success if completion cannot be audited", async () => {
    io.auditInsert
      .mockResolvedValueOnce({ error: null })
      .mockRejectedValueOnce(new Error("unavailable"));
    await expect(archive()).rejects.toThrow("audit_write_failed");
    expect(io.ban).toHaveBeenCalledOnce();
    expect(io.auditInsert.mock.calls[0][0].action).toBe("client.archived.requested");
    await expect(archive()).resolves.toEqual({ ok: true });
  });

  it("does not report an archived account as banned without a matching provider receipt", async () => {
    archivedAt = "2026-11-28T00:00:00Z";
    io.ban.mockResolvedValueOnce({ data: { user: { id: target } }, error: null });
    await expect(archive()).rejects.toThrow("auth_ban_state_not_confirmed");
    expect(io.auditInsert.mock.calls.map(([row]) => row.action)).toEqual([
      "client.archived.requested",
    ]);
    await expect(archive()).resolves.toEqual({ ok: true });
    expect(io.profileUpdate).not.toHaveBeenCalled();
  });
});
