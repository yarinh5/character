import type { ComponentType } from "react";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { Route as DashboardRoute } from "@/routes/operator.index";
import { Route as SettingsRoute } from "@/routes/operator.settings";

const io = vi.hoisted(() => ({
  user: { id: "worker-user" },
  operator: {
    id: "worker",
    user_id: "worker-user",
    full_name: "Worker",
    availability_status: "available",
  },
  transport: vi.fn(),
  refresh: vi.fn(),
  success: vi.fn(),
  error: vi.fn(),
}));

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: unknown) => options,
  Link: () => null,
}));
vi.mock("@tanstack/react-query", () => ({
  useQuery: () => ({ isLoading: true }),
  useQueryClient: () => ({ invalidateQueries: vi.fn() }),
}));
vi.mock("@/lib/auth", () => ({ useAuth: () => ({ user: io.user, role: "operator" }) }));
vi.mock("@/components/operator/OperatorLayout", () => ({
  useOperator: () => ({ operator: io.operator, refresh: io.refresh, isAdmin: false }),
  ConversationStatusBadge: () => null,
}));
vi.mock("@/components/account/AccountSettingsShared", () => ({
  AccountSummaryCard: () => null,
  AccountSecurityCard: () => null,
}));
vi.mock("@/components/account/NotificationSettingsCard", () => ({
  NotificationSettingsCard: () => null,
}));
vi.mock("sonner", () => ({ toast: { success: io.success, error: io.error } }));
vi.mock("@/integrations/supabase/client", async () => {
  const { PostgrestClient } = await import("@supabase/postgrest-js");
  const rest = new PostgrestClient("https://synthetic.invalid", { fetch: io.transport });
  const channel = { on: () => channel, subscribe: () => channel };
  return {
    supabase: { from: rest.from.bind(rest), channel: () => channel, removeChannel: vi.fn() },
  };
});

const Dashboard = (DashboardRoute as unknown as { component: ComponentType }).component;
const Settings = (SettingsRoute as unknown as { component: ComponentType }).component;
const counts: Record<string, number | null> = {};

beforeEach(() => {
  counts.operators = 1;
  counts.profiles = 1;
  io.transport.mockImplementation(async (url: string, init: RequestInit) => {
    const table = new URL(url).pathname.slice(1);
    if (init.method === "GET") {
      return Response.json(table === "profiles" ? [{ display_name: "Worker" }] : []);
    }
    if (init.method !== "PATCH" || !(table in counts)) throw new Error("Unexpected update");
    const headers = new Headers();
    const count = counts[table];
    if (count !== null && new Headers(init.headers).get("Prefer")?.includes("count=exact")) {
      headers.set("Content-Range", `*/${count}`);
    }
    return new Response(null, { status: 204, headers });
  });
});

async function saveSettings() {
  render(<Settings />);
  await screen.findByText("אין דמויות משויכות");
  fireEvent.change(screen.getByLabelText("שם מלא"), { target: { value: "New name" } });
  fireEvent.click(screen.getByRole("button", { name: "שמירה" }));
}

describe("operator self-update receipts", () => {
  it.each([0, null])("rejects an unconfirmed availability update (count %s)", async (count) => {
    counts.operators = count;
    render(<Dashboard />);
    fireEvent.click(screen.getByRole("button", { name: "עסוק" }));
    await waitFor(() => expect(io.error).toHaveBeenCalledWith("עדכון סטטוס נכשל"));
    expect(io.success).not.toHaveBeenCalled();
    expect(io.refresh).not.toHaveBeenCalled();
  });

  it("confirms availability after one affected row", async () => {
    render(<Dashboard />);
    fireEvent.click(screen.getByRole("button", { name: "עסוק" }));
    await waitFor(() => expect(io.success).toHaveBeenCalledWith("סטטוס עודכן"));
    expect(io.refresh).toHaveBeenCalledTimes(1);
    expect(io.error).not.toHaveBeenCalled();
  });

  it.each(["profiles", "operators"])(
    "rejects settings when %s updates zero rows",
    async (table) => {
      counts[table] = 0;
      await saveSettings();
      await waitFor(() => expect(io.error).toHaveBeenCalledWith("שמירה נכשלה"));
      expect(io.success).not.toHaveBeenCalled();
      expect(io.refresh).not.toHaveBeenCalled();
      expect(screen.getByRole("button", { name: "שמירה" })).toBeEnabled();
    },
  );

  it("confirms settings only after both updates affect a row", async () => {
    await saveSettings();
    await waitFor(() => expect(io.success).toHaveBeenCalledWith("נשמר"));
    expect(io.refresh).toHaveBeenCalledTimes(1);
    expect(io.error).not.toHaveBeenCalled();
    expect(io.transport.mock.calls.filter(([, init]) => init.method === "PATCH")).toHaveLength(2);
  });
});
