import type { ComponentType } from "react";
import { webcrypto } from "node:crypto";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.stubGlobal(
  "ResizeObserver",
  class ResizeObserver {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
);

type TestChannel = {
  name: string;
  on: ReturnType<typeof vi.fn>;
  subscribe: ReturnType<typeof vi.fn>;
};

type TestOperator = {
  id: string;
  user_id: string;
  full_name: string;
  email: string;
  role: "admin" | "operator";
  is_active: boolean;
  availability_status: "available" | "busy" | "offline";
  created_at: string;
  deleted_at: string | null;
  chars: number;
  active: number;
  credit_balance: number;
};

const io = vi.hoisted(() => ({
  auth: {
    sessionUserId: "admin-a" as string | null,
    userId: "admin-a" as string | null,
    role: "admin" as "admin" | "operator" | "client" | null,
    loading: false,
  },
  listOperators: vi.fn(),
  updateOperator: vi.fn(),
  characters: vi.fn(),
  assignments: vi.fn(),
  changeAssignments: vi.fn(),
  createOperator: vi.fn(),
  archiveOperator: vi.fn(),
  restoreOperator: vi.fn(),
  promoteOperator: vi.fn(),
  convertOperator: vi.fn(),
  createInvite: vi.fn(),
  resetPassword: vi.fn(),
  setOperatorPassword: vi.fn(),
  adjustPoints: vi.fn(),
  presence: vi.fn(),
  queue: vi.fn(),
  sla: vi.fn(),
  fetchPerformance: vi.fn(),
  channels: [] as TestChannel[],
  removeChannel: vi.fn(),
  toastSuccess: vi.fn(),
  toastError: vi.fn(),
}));

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: unknown) => options,
}));

vi.mock("@tanstack/react-start", () => ({
  useServerFn: (serverFn: unknown) => serverFn,
}));

vi.mock("@/lib/auth", () => ({
  useAuth: () => ({
    session: io.auth.sessionUserId ? { user: { id: io.auth.sessionUserId } } : null,
    user: io.auth.userId ? { id: io.auth.userId } : null,
    role: io.auth.role,
    loading: io.auth.loading,
  }),
}));

vi.mock("@/lib/admin-operators.functions", () => ({
  adminListOperators: io.listOperators,
  adminUpdateOperator: io.updateOperator,
  adminCreateOperatorUser: io.createOperator,
  adminArchiveOperator: io.archiveOperator,
  adminRestoreOperator: io.restoreOperator,
  adminPromoteClientToOperator: io.promoteOperator,
  adminConvertOperatorToClient: io.convertOperator,
  adminSetOperatorPassword: io.setOperatorPassword,
}));

vi.mock("@/lib/invites.functions", () => ({ adminCreateInvite: io.createInvite }));
vi.mock("@/lib/impersonation.functions", () => ({
  adminSendPasswordReset: io.resetPassword,
}));

vi.mock("@/lib/operatorPerformance", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@/lib/operatorPerformance")>();
  return { ...actual, fetchOperatorPerformance: io.fetchPerformance };
});

vi.mock("sonner", () => ({
  toast: { success: io.toastSuccess, error: io.toastError },
}));

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    rpc: (name: string, args: Record<string, unknown>) => {
      if (name === "get_admin_operator_presence_overview") return io.presence();
      if (name === "get_admin_new_queue_overview") return io.queue();
      if (name === "get_admin_new_sla_summary") return io.sla();
      if (name === "admin_adjust_operator_points") return io.adjustPoints(args);
      if (name === "admin_change_operator_character_assignments") return io.changeAssignments(args);
      throw new Error(`Unexpected RPC: ${name}`);
    },
    channel: (name: string) => {
      const channel = {
        name,
        on: vi.fn(),
        subscribe: vi.fn(),
      } as TestChannel;
      channel.on.mockReturnValue(channel);
      channel.subscribe.mockReturnValue(channel);
      io.channels.push(channel);
      return channel;
    },
    removeChannel: io.removeChannel,
    from: (table: string) => {
      if (table === "characters" || table === "character_operator_assignments") {
        const read = table === "characters" ? io.characters : io.assignments;
        const query = {
          select: () => query,
          order: () => query,
          eq: () => query,
          range: async (from: number, to: number) => {
            const response = await read(from, to);
            return { count: response.data?.length ?? null, ...response };
          },
        };
        return query;
      }
      if (table === "operator_point_wallets") {
        return {
          select: () => ({
            eq: () => ({ maybeSingle: async () => ({ data: null, error: null }) }),
          }),
        };
      }
      if (table === "operator_point_transactions") {
        return {
          select: () => ({
            eq: () => ({ order: () => ({ limit: async () => ({ data: [], error: null }) }) }),
          }),
        };
      }
      throw new Error("Unexpected Supabase table read in this test");
    },
  },
}));

import { Route } from "@/routes/admin.operators";

const Page = (Route as unknown as { component: ComponentType }).component;

const operatorA: TestOperator = {
  id: "operator-a",
  user_id: "user-a",
  full_name: "עובד אלפא",
  email: "alpha@example.test",
  role: "operator" as const,
  is_active: true,
  availability_status: "available" as const,
  created_at: "2026-10-01T00:00:00Z",
  deleted_at: null,
  chars: 2,
  active: 1,
  credit_balance: 25,
};

const operatorB: TestOperator = {
  ...operatorA,
  id: "operator-b",
  user_id: "user-b",
  full_name: "עובד בטא",
  email: "beta@example.test",
  is_active: false,
  availability_status: "offline" as const,
  chars: 0,
  active: 0,
  credit_balance: 0,
};

const archivedOperator: TestOperator = {
  ...operatorA,
  id: "operator-archived",
  user_id: "user-archived",
  full_name: "עובד ארכיון",
  email: "archive@example.test",
  deleted_at: "2026-10-20T00:00:00Z",
};

const presenceA = {
  operator_id: operatorA.id,
  presence_status: "online" as const,
  last_seen_at: "2026-11-01T09:00:00Z",
  active_work_item_count: 2,
  eligible_new_queue_count: 3,
  stale_returned_count: 1,
  held_conversations: [],
};

const queueRows = [
  {
    character_id: "character-a",
    character_name: "מאיה",
    new_queue_count: 5,
    waiting_long_count: 2,
    returned_to_queue_count: 1,
  },
];

const slaRows = [
  {
    character_id: "character-a",
    character_name: "מאיה",
    total_new: 5,
    warning_count: 1,
    critical_count: 0,
    oldest_wait_seconds: 120,
    eligible_operator_count: 1,
  },
];

function makeSummary(operator: TestOperator = operatorA, overrides: Record<string, unknown> = {}) {
  const history = [{ month: "2026-10-01", monthLabel: "אוק׳ 26׳", points: 25, scoredMessages: 3 }];
  return {
    operator: {
      id: operator.id,
      full_name: operator.full_name,
      availability_status: operator.availability_status,
      is_active: operator.is_active,
    },
    currentMonthKey: "2026-10-01",
    availablePoints: operator.id === operatorA.id ? 25 : 73,
    currentPoints: 25,
    currentScoredMessages: 3,
    previousMonthPoints: 20,
    monthlyPointChange: 5,
    monthlyMessageChange: 1,
    avgResponseSec: 60,
    assignedCharacters: [],
    monthlyHistory: history,
    chartData: history.map(({ monthLabel, points, scoredMessages }) => ({
      month: monthLabel,
      points,
      scoredMessages,
    })),
    ...overrides,
  };
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

function createQueryClient() {
  return new QueryClient({
    defaultOptions: { queries: { retry: false, gcTime: Infinity, refetchOnWindowFocus: false } },
  });
}

function renderPage(queryClient = createQueryClient()) {
  const view = render(
    <QueryClientProvider client={queryClient}>
      <Page />
    </QueryClientProvider>,
  );
  const rerender = () =>
    view.rerender(
      <QueryClientProvider client={queryClient}>
        <Page />
      </QueryClientProvider>,
    );
  return { ...view, queryClient, rerender };
}

function operatorCard(name: string) {
  return screen.getByRole("article", { name });
}

beforeEach(() => {
  io.auth.sessionUserId = "admin-a";
  io.auth.userId = "admin-a";
  io.auth.role = "admin";
  io.auth.loading = false;
  io.listOperators
    .mockReset()
    .mockImplementation(({ data }: { data: { show_archived_only: boolean } }) =>
      Promise.resolve(data.show_archived_only ? [archivedOperator] : [operatorA, operatorB]),
    );
  io.updateOperator.mockReset().mockResolvedValue({});
  io.characters.mockReset().mockResolvedValue({
    data: [
      { id: "first", name: "אור", is_active: true },
      { id: "second", name: "טל", is_active: true },
      { id: "disabled", name: "רז", is_active: false },
    ],
    error: null,
  });
  io.assignments.mockReset().mockResolvedValue({ data: [], error: null });
  io.changeAssignments.mockReset().mockResolvedValue({ data: 1, error: null });
  io.createOperator.mockReset().mockResolvedValue({});
  io.archiveOperator.mockReset().mockResolvedValue({});
  io.restoreOperator.mockReset().mockResolvedValue({});
  io.promoteOperator.mockReset().mockResolvedValue({});
  io.convertOperator.mockReset().mockResolvedValue({});
  io.createInvite.mockReset().mockResolvedValue({ token: "token" });
  io.resetPassword.mockReset().mockResolvedValue({});
  io.setOperatorPassword.mockReset().mockResolvedValue({});
  io.presence.mockReset().mockResolvedValue({ data: [presenceA], error: null });
  io.queue.mockReset().mockResolvedValue({ data: queueRows, error: null });
  io.sla.mockReset().mockResolvedValue({ data: slaRows, error: null });
  io.fetchPerformance
    .mockReset()
    .mockImplementation((operatorId: string) =>
      Promise.resolve(makeSummary(operatorId === operatorA.id ? operatorA : operatorB)),
    );
  io.channels.length = 0;
  io.removeChannel.mockReset().mockResolvedValue(undefined);
  io.toastSuccess.mockReset();
  io.toastError.mockReset();
});

describe("admin operator workspace", () => {
  it.each(["צור עובד חדש", "הפוך לקוח לעובד", "הזמן עובד"])(
    "defaults to every active character for %s",
    async (entry) => {
      renderPage();
      fireEvent.click(await screen.findByRole("button", { name: entry }));
      const form = within(await screen.findByRole("dialog"));
      const boxes = await form.findAllByRole("checkbox");
      expect(boxes).toHaveLength(2);
      for (const box of boxes) expect(box).toBeChecked();
      expect(form.queryByText("רז")).toBeNull();
    },
  );

  it("keeps a deliberate subset when promoting a worker and never submits empty as all by mistake", async () => {
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "הפוך לקוח לעובד" }));
    const form = within(await screen.findByRole("dialog"));
    const [first, second] = await form.findAllByRole("checkbox");
    fireEvent.change(form.getByLabelText("אימייל של לקוח קיים"), {
      target: { value: "op@example.test" },
    });
    fireEvent.change(form.getByLabelText("שם עובד"), { target: { value: "עובד" } });
    fireEvent.click(first);
    fireEvent.click(second);
    const save = form.getByRole("button", { name: "הפוך לעובד" });
    fireEvent.click(save);
    expect(io.promoteOperator).not.toHaveBeenCalled();
    fireEvent.click(second);
    fireEvent.click(save);
    await waitFor(() =>
      expect(io.promoteOperator).toHaveBeenCalledWith({
        data: expect.objectContaining({ character_ids: ["second"] }),
      }),
    );
  });

  it("retains active choices beyond a capped roster page", async () => {
    io.characters
      .mockResolvedValueOnce({
        data: [{ id: "a", name: "A", is_active: true }],
        count: 2,
        error: null,
      })
      .mockResolvedValueOnce({
        data: [{ id: "b", name: "B", is_active: true }],
        count: 2,
        error: null,
      });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "הפוך לקוח לעובד" }));
    const form = within(await screen.findByRole("dialog"));
    const boxes = await form.findAllByRole("checkbox");
    expect(boxes).toHaveLength(2);
    expect(boxes[1]).toBeChecked();
    expect(io.characters).toHaveBeenLastCalledWith(1, 500);
  });

  it("blocks an incomplete roster instead of silently excluding unseen characters", async () => {
    io.characters
      .mockResolvedValueOnce({
        data: [{ id: "a", name: "A", is_active: true }],
        count: 2,
        error: null,
      })
      .mockResolvedValueOnce({ data: null, count: null, error: new Error("read failed") });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "הפוך לקוח לעובד" }));
    const form = within(await screen.findByRole("dialog"));
    expect(await form.findByRole("alert")).toHaveTextContent("טעינת הדמויות נכשלה");
    expect(form.getByRole("button", { name: "הפוך לעובד" })).toBeDisabled();
    expect(io.promoteOperator).not.toHaveBeenCalled();
  });

  it("preserves the one opt-out when the onboarding selection exceeds 50", async () => {
    const roster = Array.from({ length: 52 }, (_, index) => ({
      id: "id-" + index,
      name: "Character " + index,
      is_active: true,
    }));
    io.characters.mockResolvedValue({ data: roster, error: null });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "הפוך לקוח לעובד" }));
    const form = within(await screen.findByRole("dialog"));
    fireEvent.click((await form.findAllByRole("checkbox"))[51]);
    fireEvent.change(form.getByLabelText("אימייל של לקוח קיים"), {
      target: { value: "op@example.test" },
    });
    fireEvent.change(form.getByLabelText("שם עובד"), { target: { value: "Worker" } });
    const submit = form.getByRole("button", { name: "הפוך לעובד" });
    expect(submit).toBeEnabled();
    fireEvent.click(submit);
    expect(io.promoteOperator).toHaveBeenCalledWith({
      data: expect.objectContaining({
        character_ids: roster
          .slice(0, 51)
          .map(({ id }) => id)
          .sort(),
      }),
    });
  });

  it("sends explicit invite exclusions rather than inferring them at acceptance", async () => {
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "הזמן עובד" }));
    const form = within(await screen.findByRole("dialog"));
    fireEvent.click((await form.findAllByRole("checkbox"))[1]);
    fireEvent.change(form.getByLabelText("אימייל"), { target: { value: "op@example.test" } });
    fireEvent.change(form.getByLabelText("שם מלא"), { target: { value: "Worker" } });
    fireEvent.click(form.getByRole("button", { name: "צור הזמנה" }));
    expect(io.createInvite).toHaveBeenCalledWith({
      data: expect.objectContaining({
        character_ids: ["first"],
        excluded_character_ids: ["second"],
      }),
    });
  });

  it("does not close a manual edit on an unconfirmed write and retries the same delta", async () => {
    io.changeAssignments.mockResolvedValueOnce({ data: null, error: null });
    renderPage();
    fireEvent.click(
      await screen.findByRole("button", { name: `שיוך דמויות עבור ${operatorA.full_name}` }),
    );
    const form = within(await screen.findByRole("dialog"));
    const [first] = await form.findAllByRole("checkbox");
    fireEvent.click(first);
    const save = form.getByRole("button", { name: "שמור" });
    fireEvent.click(save);
    await waitFor(() => expect(io.toastError).toHaveBeenCalledOnce());
    expect(first).toBeChecked();
    expect(io.toastSuccess).not.toHaveBeenCalled();
    fireEvent.click(save);
    await waitFor(() => expect(io.changeAssignments).toHaveBeenCalledTimes(2));
    expect(io.changeAssignments.mock.calls[1]).toEqual(io.changeAssignments.mock.calls[0]);
  });

  it("reads later assignment pages before allowing removals", async () => {
    io.assignments
      .mockResolvedValueOnce({ data: [{ character_id: "first" }], count: 2, error: null })
      .mockResolvedValueOnce({ data: [{ character_id: "second" }], count: 2, error: null });
    renderPage();
    fireEvent.click(
      await screen.findByRole("button", { name: `שיוך דמויות עבור ${operatorA.full_name}` }),
    );
    const form = within(await screen.findByRole("dialog"));
    const [, second] = await form.findAllByRole("checkbox");
    expect(second).toBeChecked();
    expect(io.assignments).toHaveBeenLastCalledWith(1, 500);
    fireEvent.click(second);
    fireEvent.click(form.getByRole("button", { name: "שמור" }));
    expect(io.changeAssignments).toHaveBeenCalledWith({
      _operator_id: operatorA.id,
      _add: [],
      _remove: ["second"],
    });
  });

  it("can restore an excluded pair without enabling inactive characters", async () => {
    renderPage();
    fireEvent.click(
      await screen.findByRole("button", { name: `שיוך דמויות עבור ${operatorA.full_name}` }),
    );
    const form = within(await screen.findByRole("dialog"));
    const boxes = await form.findAllByRole("checkbox");
    expect(boxes[2]).toBeDisabled();
    fireEvent.click(boxes[0]);
    fireEvent.click(form.getByRole("button", { name: "שמור" }));
    await waitFor(() =>
      expect(io.changeAssignments).toHaveBeenCalledWith({
        _operator_id: operatorA.id,
        _add: ["first"],
        _remove: [],
      }),
    );
  });

  it("sends only a single removal from a roster of more than 50, without overwriting worker settings", async () => {
    const chars = Array.from({ length: 52 }, (_, i) => ({
      id: String(i),
      name: "Name " + i,
      is_active: true,
    }));
    io.characters.mockResolvedValue({ data: chars, error: null });
    io.assignments.mockResolvedValue({
      data: chars.map(({ id }) => ({ character_id: id })),
      error: null,
    });
    renderPage();
    fireEvent.click(
      await screen.findByRole("button", { name: `שיוך דמויות עבור ${operatorA.full_name}` }),
    );
    const form = within(await screen.findByRole("dialog"));
    const boxes = await form.findAllByRole("checkbox");
    expect(boxes[51]).toBeChecked();
    fireEvent.click(boxes[51]);
    fireEvent.click(form.getByRole("button", { name: "שמור" }));
    await waitFor(() =>
      expect(io.changeAssignments).toHaveBeenCalledWith({
        _operator_id: operatorA.id,
        _add: [],
        _remove: ["51"],
      }),
    );
    expect(io.updateOperator).not.toHaveBeenCalled();
  });

  it("recovers a manual Point adjustment after a tab reload and starts a new key after confirmation", async ({
    onTestFinished,
  }) => {
    const originalCrypto = globalThis.crypto;
    vi.stubGlobal("crypto", webcrypto);
    onTestFinished(() => {
      vi.stubGlobal("crypto", originalCrypto);
    });
    io.adjustPoints
      .mockReset()
      .mockRejectedValueOnce(new Error("Connection interrupted"))
      .mockImplementation(async ({ _idempotency_key }: { _idempotency_key: string }) => ({
        data: { transaction_id: _idempotency_key },
        error: null,
      }));
    const openDialog = async () =>
      fireEvent.click(
        await screen.findByRole("button", { name: `ניהול נקודות עבור ${operatorA.full_name}` }),
      );
    const firstPage = renderPage();
    await openDialog();
    const enterAdjustment = async () => {
      fireEvent.change(await screen.findByLabelText("כמות לשינוי"), { target: { value: "2.5" } });
      fireEvent.change(screen.getByLabelText("סיבה לפעולה"), {
        target: { value: "Manual correction" },
      });
      fireEvent.click(screen.getByRole("button", { name: "עדכן נקודות" }));
    };
    await enterAdjustment();
    await waitFor(() => expect(io.toastError).toHaveBeenCalled());
    firstPage.unmount();
    renderPage();
    await openDialog();
    await enterAdjustment();
    await waitFor(() => expect(io.toastSuccess).toHaveBeenCalledTimes(1));
    expect(io.adjustPoints.mock.calls[1]).toEqual(io.adjustPoints.mock.calls[0]);
    expect(io.adjustPoints.mock.calls[0][0]).toMatchObject({
      _operator_id: operatorA.id,
      _amount: 2.5,
      _reason: "Manual correction",
      _idempotency_key: expect.any(String),
    });
    await enterAdjustment();
    await waitFor(() => expect(io.toastSuccess).toHaveBeenCalledTimes(2));
    expect(io.adjustPoints.mock.calls[2][0]._idempotency_key).not.toBe(
      io.adjustPoints.mock.calls[0][0]._idempotency_key,
    );
  });

  it("waits for a matching initialized admin identity before starting reads or Realtime", async () => {
    io.auth.loading = true;
    const view = renderPage();

    expect(screen.getByRole("status")).toHaveTextContent("נדרש חיבור מנהל מאומת");
    expect(io.listOperators).not.toHaveBeenCalled();
    expect(io.presence).not.toHaveBeenCalled();
    expect(io.channels).toHaveLength(0);

    io.auth.loading = false;
    io.auth.role = "operator";
    view.rerender();
    expect(io.listOperators).not.toHaveBeenCalled();

    io.auth.role = "admin";
    io.auth.userId = "different-user";
    view.rerender();
    expect(io.listOperators).not.toHaveBeenCalled();

    io.auth.userId = "admin-a";
    view.rerender();
    expect(await screen.findByText(operatorA.full_name)).toBeInTheDocument();
    expect(io.listOperators).toHaveBeenCalledTimes(1);
    expect(io.channels).toHaveLength(2);
    expect(io.channels.every((channel) => channel.name.includes("admin-a"))).toBe(true);
  });

  it("searches the loaded list by name or email, filters activity, resets filters, and preserves archive mode", async () => {
    renderPage();
    await screen.findByText(operatorA.full_name);

    fireEvent.change(screen.getByRole("searchbox", { name: "חיפוש לפי שם או אימייל" }), {
      target: { value: "beta@example.test" },
    });
    expect(screen.queryByText(operatorA.full_name)).not.toBeInTheDocument();
    expect(screen.getByText(operatorB.full_name)).toBeInTheDocument();
    expect(screen.getByText("1 מתוך 2 עובדים ברשימה שנטענה")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "לא פעילים" }));
    expect(screen.getByText(operatorB.full_name)).toBeInTheDocument();
    fireEvent.change(screen.getByRole("searchbox", { name: "חיפוש לפי שם או אימייל" }), {
      target: { value: "לא קיים" },
    });
    expect(screen.getByText("לא נמצאו עובדים התואמים למסננים")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "איפוס מסננים" }));
    expect(screen.getByText(operatorA.full_name)).toBeInTheDocument();
    expect(screen.getByText(operatorB.full_name)).toBeInTheDocument();

    fireEvent.click(screen.getByRole("switch", { name: "הצג עובדים שנמחקו בלבד" }));
    expect(await screen.findByText(archivedOperator.full_name)).toBeInTheDocument();
    expect(io.listOperators).toHaveBeenLastCalledWith({ data: { show_archived_only: true } });
  });

  it("distinguishes a true empty list from filtered no-results", async () => {
    io.listOperators.mockResolvedValue([]);
    renderPage();

    expect(await screen.findByText("אין עובדים עדיין")).toBeInTheDocument();
    expect(screen.queryByText("לא נמצאו עובדים התואמים למסננים")).not.toBeInTheDocument();
  });

  it("shows an initial list error and retries the same identity-scoped read", async () => {
    io.listOperators
      .mockRejectedValueOnce(new Error("private list failure"))
      .mockResolvedValueOnce([operatorA]);
    renderPage();

    const alert = await screen.findByRole("alert", { name: "שגיאת טעינת רשימת העובדים" });
    expect(alert).not.toHaveTextContent("private list failure");
    fireEvent.click(within(alert).getByRole("button", { name: "נסה לטעון שוב" }));
    expect(await screen.findByText(operatorA.full_name)).toBeInTheDocument();
    expect(io.listOperators).toHaveBeenCalledTimes(2);
  });

  it("keeps cached operators visible across a failed refetch and clears the warning after recovery", async () => {
    io.listOperators
      .mockResolvedValueOnce([operatorA])
      .mockRejectedValueOnce(new Error("refresh detail"))
      .mockResolvedValueOnce([{ ...operatorA, full_name: "עובד אלפא מעודכן" }]);
    const { queryClient } = renderPage();
    await screen.findByText(operatorA.full_name);

    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: ["admin-operators"] });
    });
    const alert = await screen.findByRole("alert", { name: "שגיאת רענון רשימת העובדים" });
    expect(screen.getByText(operatorA.full_name)).toBeInTheDocument();
    fireEvent.click(within(alert).getByRole("button", { name: "נסה לרענן שוב" }));

    expect(await screen.findByText("עובד אלפא מעודכן")).toBeInTheDocument();
    expect(
      screen.queryByRole("alert", { name: "שגיאת רענון רשימת העובדים" }),
    ).not.toBeInTheDocument();
  });

  it("keeps healthy monitoring sources visible when one RPC fails", async () => {
    io.presence.mockResolvedValue({ data: null, error: new Error("presence denied") });
    renderPage();

    expect(
      await screen.findByRole("alert", { name: "שגיאת טעינת נוכחות עובדים" }),
    ).toBeInTheDocument();
    expect(screen.getByLabelText("פניות NEW: 5")).toBeInTheDocument();
    expect(screen.getByLabelText("אזהרת SLA: 1")).toBeInTheDocument();
    expect(screen.queryByText("presence denied")).not.toBeInTheDocument();
  });

  it("treats a missing presence row as unavailable instead of offline or zero", async () => {
    io.presence.mockResolvedValue({ data: [], error: null });
    renderPage();
    await screen.findByText(operatorA.full_name);

    const card = operatorCard(operatorA.full_name);
    expect(within(card).getByText("ניטור לא זמין")).toBeInTheDocument();
    expect(within(card).queryByText("מנותק")).not.toBeInTheDocument();
    expect(within(card).queryByText("0 בטיפול")).not.toBeInTheDocument();

    fireEvent.click(
      within(card).getByRole("button", { name: `ניטור עובד: ${operatorA.full_name}` }),
    );
    expect(await screen.findByText("נתוני נוכחות העובד אינם זמינים.")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "נסה לטעון נוכחות שוב" })).toBeEnabled();
  });

  it("keeps cached presence visible after a background failure and retries only that source", async () => {
    io.presence
      .mockResolvedValueOnce({ data: [presenceA], error: null })
      .mockResolvedValueOnce({ data: null, error: new Error("refresh presence") })
      .mockResolvedValueOnce({
        data: [{ ...presenceA, active_work_item_count: 4 }],
        error: null,
      });
    const { queryClient } = renderPage();
    await screen.findByText(operatorA.full_name);

    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: ["admin-operator-presence-overview"] });
    });
    const alert = await screen.findByRole("alert", { name: "שגיאת רענון נוכחות עובדים" });
    expect(within(operatorCard(operatorA.full_name)).getByText("2 בטיפול")).toBeInTheDocument();
    fireEvent.click(within(alert).getByRole("button", { name: "נסה לרענן נוכחות שוב" }));
    expect(
      await within(operatorCard(operatorA.full_name)).findByText("4 בטיפול"),
    ).toBeInTheDocument();
  });

  it("shows a retryable refresh error when cached presence has no selected operator", async () => {
    io.presence
      .mockResolvedValueOnce({ data: [], error: null })
      .mockResolvedValueOnce({ data: null, error: new Error("missing presence refresh") })
      .mockResolvedValueOnce({
        data: [{ ...presenceA, active_work_item_count: 4 }],
        error: null,
      })
      .mockResolvedValueOnce({ data: [], error: null });
    const { queryClient } = renderPage();
    await screen.findByText(operatorA.full_name);
    fireEvent.click(
      within(operatorCard(operatorA.full_name)).getByRole("button", {
        name: `ניטור עובד: ${operatorA.full_name}`,
      }),
    );
    const dialog = screen.getByRole("dialog");
    expect(within(dialog).getByText("נתוני נוכחות העובד אינם זמינים.")).toBeInTheDocument();

    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: ["admin-operator-presence-overview"] });
    });
    const alert = await within(dialog).findByRole("alert", {
      name: "שגיאת רענון נוכחות עובדים",
    });
    expect(alert).not.toHaveTextContent("missing presence refresh");
    expect(within(alert).getByRole("button", { name: "נסה לרענן נוכחות שוב" })).toBeEnabled();

    fireEvent.click(within(alert).getByRole("button", { name: "נסה לרענן נוכחות שוב" }));
    expect(await within(dialog).findByLabelText("שיחות בטיפול: 4")).toBeInTheDocument();
    expect(
      within(dialog).queryByRole("alert", { name: "שגיאת רענון נוכחות עובדים" }),
    ).not.toBeInTheDocument();

    await act(async () => {
      await queryClient.refetchQueries({ queryKey: ["admin-operator-presence-overview"] });
    });
    expect(await within(dialog).findByText("נתוני נוכחות העובד אינם זמינים.")).toBeInTheDocument();
    expect(within(dialog).queryByText("מנותק")).not.toBeInTheDocument();
  });

  it("distinguishes missing, empty, and failed performance reads and supports retry", async () => {
    io.fetchPerformance
      .mockResolvedValueOnce(makeSummary(operatorA, { operator: null }))
      .mockRejectedValueOnce(new Error("private performance failure"))
      .mockResolvedValueOnce(
        makeSummary(operatorB, {
          availablePoints: 0,
          monthlyHistory: [],
          chartData: [],
        }),
      );
    renderPage();
    await screen.findByText(operatorA.full_name);

    fireEvent.click(
      within(operatorCard(operatorA.full_name)).getByRole("button", {
        name: `ביצועי עובד: ${operatorA.full_name}`,
      }),
    );
    expect(await screen.findByText("לא נמצאו נתוני עובד עבור העובד שנבחר.")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "סגור" }));

    fireEvent.click(
      within(operatorCard(operatorB.full_name)).getByRole("button", {
        name: `ביצועי עובד: ${operatorB.full_name}`,
      }),
    );
    const alert = await screen.findByRole("alert", { name: "שגיאת טעינת ביצועי עובד" });
    expect(alert).not.toHaveTextContent("private performance failure");
    fireEvent.click(within(alert).getByRole("button", { name: "נסה לטעון שוב" }));
    expect(await screen.findByText("נקודות זמינות")).toBeInTheDocument();
    expect(screen.getAllByText("אין עדיין נתוני ביצועים")).toHaveLength(2);
  });

  it("does not show operator A while B is selected or after A resolves late", async () => {
    const responseA = deferred<ReturnType<typeof makeSummary>>();
    io.fetchPerformance.mockImplementation((operatorId: string) =>
      operatorId === operatorA.id
        ? responseA.promise
        : Promise.resolve(makeSummary(operatorB, { availablePoints: 73 })),
    );
    renderPage();
    await screen.findByText(operatorA.full_name);

    fireEvent.click(
      within(operatorCard(operatorA.full_name)).getByRole("button", {
        name: `ביצועי עובד: ${operatorA.full_name}`,
      }),
    );
    expect(screen.getByRole("status", { name: "טוען ביצועי עובד" })).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "סגור" }));
    fireEvent.click(
      within(operatorCard(operatorB.full_name)).getByRole("button", {
        name: `ביצועי עובד: ${operatorB.full_name}`,
      }),
    );
    expect(await screen.findByText("73")).toBeInTheDocument();

    await act(async () => responseA.resolve(makeSummary(operatorA, { availablePoints: 999 })));
    expect(screen.getByText("73")).toBeInTheDocument();
    expect(screen.queryByText("999")).not.toBeInTheDocument();
  });

  it("keeps cached performance visible after refresh failure and recovers with retry", async () => {
    io.fetchPerformance
      .mockResolvedValueOnce(makeSummary(operatorA, { availablePoints: 25 }))
      .mockRejectedValueOnce(new Error("refresh performance detail"))
      .mockResolvedValueOnce(makeSummary(operatorA, { availablePoints: 41 }));
    const { queryClient } = renderPage();
    await screen.findByText(operatorA.full_name);
    fireEvent.click(
      within(operatorCard(operatorA.full_name)).getByRole("button", {
        name: `ביצועי עובד: ${operatorA.full_name}`,
      }),
    );
    expect(await screen.findByText("נקודות זמינות")).toBeInTheDocument();
    expect(screen.getAllByText("25").length).toBeGreaterThan(0);

    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: ["admin-operator-performance"] });
    });
    const alert = await screen.findByRole("alert", { name: "שגיאת רענון ביצועי עובד" });
    expect(screen.getAllByText("25").length).toBeGreaterThan(0);
    expect(alert).not.toHaveTextContent("refresh performance detail");
    fireEvent.click(within(alert).getByRole("button", { name: "נסה לרענן שוב" }));
    expect(await screen.findByText("41")).toBeInTheDocument();
  });

  it("shows a retryable refresh error when cached performance has no selected operator", async () => {
    io.fetchPerformance
      .mockResolvedValueOnce(makeSummary(operatorA, { operator: null }))
      .mockRejectedValueOnce(new Error("missing performance refresh"))
      .mockResolvedValueOnce(makeSummary(operatorA, { availablePoints: 41 }))
      .mockResolvedValueOnce(makeSummary(operatorA, { operator: null }));
    const { queryClient } = renderPage();
    await screen.findByText(operatorA.full_name);
    fireEvent.click(
      within(operatorCard(operatorA.full_name)).getByRole("button", {
        name: `ביצועי עובד: ${operatorA.full_name}`,
      }),
    );
    const dialog = screen.getByRole("dialog");
    expect(
      await within(dialog).findByText("לא נמצאו נתוני עובד עבור העובד שנבחר."),
    ).toBeInTheDocument();

    await act(async () => {
      await queryClient.invalidateQueries({ queryKey: ["admin-operator-performance"] });
    });
    const alert = await within(dialog).findByRole("alert", {
      name: "שגיאת רענון ביצועי עובד",
    });
    expect(alert).not.toHaveTextContent("missing performance refresh");
    expect(within(alert).getByRole("button", { name: "נסה לרענן שוב" })).toBeEnabled();

    fireEvent.click(within(alert).getByRole("button", { name: "נסה לרענן שוב" }));
    expect(await within(dialog).findByText("41")).toBeInTheDocument();
    expect(
      within(dialog).queryByRole("alert", { name: "שגיאת רענון ביצועי עובד" }),
    ).not.toBeInTheDocument();

    await act(async () => {
      await queryClient.refetchQueries({ queryKey: ["admin-operator-performance"] });
    });
    expect(
      await within(dialog).findByText("לא נמצאו נתוני עובד עבור העובד שנבחר."),
    ).toBeInTheDocument();
  });

  it("isolates cached and late admin A data across mismatch, role loss, and admin B", async () => {
    const queryClient = createQueryClient();
    queryClient.setQueryData(["admin-operators", "admin-a", false], [operatorA]);
    queryClient.setQueryData(["admin-operator-presence-overview", "admin-a"], [presenceA]);
    const lateOperatorsA = deferred<TestOperator[]>();
    const latePresenceA = deferred<{ data: (typeof presenceA)[]; error: null }>();
    io.listOperators
      .mockReset()
      .mockReturnValueOnce(lateOperatorsA.promise)
      .mockResolvedValueOnce([operatorB]);
    io.presence
      .mockReset()
      .mockReturnValueOnce(latePresenceA.promise)
      .mockResolvedValueOnce({ data: [], error: null });
    const view = renderPage(queryClient);
    expect(await screen.findByText(operatorA.full_name)).toBeInTheDocument();
    const channelA = io.channels[0];
    fireEvent.click(
      within(operatorCard(operatorA.full_name)).getByRole("button", {
        name: `ניטור עובד: ${operatorA.full_name}`,
      }),
    );
    expect(screen.getByRole("dialog")).toHaveTextContent(operatorA.full_name);
    const listCallsForA = io.listOperators.mock.calls.length;
    const presenceCallsForA = io.presence.mock.calls.length;

    io.auth.sessionUserId = "admin-b";
    view.rerender();
    expect(screen.getByRole("status")).toHaveTextContent("נדרש חיבור מנהל מאומת");
    expect(screen.queryByText(operatorA.full_name)).not.toBeInTheDocument();
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
    expect(io.listOperators).toHaveBeenCalledTimes(listCallsForA);
    expect(io.presence).toHaveBeenCalledTimes(presenceCallsForA);
    expect(io.removeChannel).toHaveBeenCalledWith(channelA);

    io.auth.userId = "admin-b";
    io.auth.role = "operator";
    view.rerender();
    expect(io.listOperators).toHaveBeenCalledTimes(listCallsForA);
    expect(io.presence).toHaveBeenCalledTimes(presenceCallsForA);

    io.auth.role = "admin";
    view.rerender();
    expect(await screen.findByText(operatorB.full_name)).toBeInTheDocument();
    expect(screen.queryByText(operatorA.full_name)).not.toBeInTheDocument();
    expect(io.channels.at(-1)?.name).toContain("admin-b");

    await act(async () => {
      lateOperatorsA.resolve([operatorA]);
      latePresenceA.resolve({ data: [presenceA], error: null });
    });
    expect(screen.getByText(operatorB.full_name)).toBeInTheDocument();
    expect(screen.queryByText(operatorA.full_name)).not.toBeInTheDocument();
    expect(screen.queryByText("2 בטיפול")).not.toBeInTheDocument();
  });

  it("hides old data and dialogs on logout, ignores late completion, and cleans Realtime", async () => {
    const latePresence = deferred<{ data: (typeof presenceA)[]; error: null }>();
    io.presence.mockReturnValueOnce(latePresence.promise);
    const view = renderPage();
    await screen.findByText(operatorA.full_name);
    const subscriptions = [...io.channels];

    fireEvent.click(
      within(operatorCard(operatorA.full_name)).getByRole("button", {
        name: `ביצועי עובד: ${operatorA.full_name}`,
      }),
    );
    await screen.findByText(`ביצועי עובד - ${operatorA.full_name}`);
    io.auth.sessionUserId = null;
    io.auth.userId = null;
    io.auth.role = null;
    view.rerender();

    expect(screen.getByRole("status")).toHaveTextContent("נדרש חיבור מנהל מאומת");
    expect(screen.queryByText(operatorA.full_name)).not.toBeInTheDocument();
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
    expect(subscriptions).toHaveLength(2);
    for (const subscription of subscriptions) {
      expect(io.removeChannel).toHaveBeenCalledWith(subscription);
    }
    await act(async () => latePresence.resolve({ data: [presenceA], error: null }));
    expect(screen.queryByText("2 בטיפול")).not.toBeInTheDocument();
  });

  it("listens only to published tables, preserving invalidation prefixes and the active-toggle payload", async () => {
    const { queryClient } = renderPage();
    const invalidate = vi.spyOn(queryClient, "invalidateQueries");
    await screen.findByText(operatorA.full_name);
    const [channel, monitoring] = io.channels;

    expect(channel.on).toHaveBeenCalledTimes(1);
    expect(channel.on).toHaveBeenCalledWith(
      "postgres_changes",
      expect.objectContaining({
        event: "UPDATE",
        schema: "public",
        table: "operator_point_wallets",
      }),
      expect.any(Function),
    );
    expect(channel.on).not.toHaveBeenCalledWith(
      "postgres_changes",
      expect.objectContaining({ table: "operator_point_transactions" }),
      expect.any(Function),
    );
    expect(monitoring.on).toHaveBeenCalledTimes(1);
    expect(monitoring.on).toHaveBeenCalledWith(
      "postgres_changes",
      expect.objectContaining({ table: "conversations" }),
      expect.any(Function),
    );
    const workItemCall = monitoring.on.mock.calls[0];
    (workItemCall[2] as () => void)();
    await waitFor(() =>
      expect(invalidate).toHaveBeenCalledWith({
        queryKey: ["admin-operator-presence-overview"],
      }),
    );

    fireEvent.click(within(operatorCard(operatorA.full_name)).getByRole("switch"));
    await waitFor(() =>
      expect(io.updateOperator).toHaveBeenCalledWith({
        data: {
          operator_id: operatorA.id,
          full_name: operatorA.full_name,
          is_active: false,
          availability_status: "offline",
        },
      }),
    );
  });

  it("exposes contextual accessible names for every operator action", async () => {
    renderPage();
    await screen.findByText(operatorA.full_name);

    const card = operatorCard(operatorA.full_name);
    for (const name of [
      `ניהול נקודות עבור ${operatorA.full_name}`,
      `שיוך דמויות עבור ${operatorA.full_name}`,
      `עריכת ${operatorA.full_name}`,
      `איפוס סיסמה עבור ${operatorA.full_name}`,
      `השבתת ${operatorA.full_name}`,
      `הפיכת ${operatorA.full_name} ללקוח`,
    ]) {
      expect(within(card).getByRole("button", { name })).toBeInTheDocument();
    }

    const actions = within(card).getByRole("button", {
      name: `ניהול נקודות עבור ${operatorA.full_name}`,
    }).parentElement;
    expect(actions).toHaveClass("min-w-0", "max-w-full");
    expect(actions).not.toHaveClass("shrink-0", "whitespace-nowrap");
  });

  it("lets an admin set a matching password without sending a recovery email", async () => {
    io.setOperatorPassword.mockResolvedValue({ ok: true });
    renderPage();
    await screen.findByText(operatorA.full_name);
    fireEvent.click(
      screen.getByRole("button", { name: `איפוס סיסמה עבור ${operatorA.full_name}` }),
    );
    const dialog = within(screen.getByRole("dialog"));
    expect(dialog.getByRole("tab", { name: "איפוס במייל" })).toHaveAttribute(
      "aria-selected",
      "true",
    );
    expect(dialog.queryByLabelText("סיסמה חדשה", { exact: true })).not.toBeInTheDocument();
    fireEvent.mouseDown(dialog.getByRole("tab", { name: "קבע סיסמה" }), { button: 0 });
    const first = dialog.getByLabelText("סיסמה חדשה", { exact: true });
    const confirmation = dialog.getByLabelText("אימות סיסמה");
    expect(first).toHaveAttribute("type", "password");
    fireEvent.change(first, { target: { value: "chosen-password-42" } });
    fireEvent.change(confirmation, { target: { value: "different-password" } });
    fireEvent.click(dialog.getByRole("button", { name: "קבע סיסמה" }));
    expect(io.setOperatorPassword).not.toHaveBeenCalled();
    fireEvent.change(confirmation, { target: { value: "chosen-password-42" } });
    fireEvent.click(dialog.getByRole("button", { name: "קבע סיסמה" }));
    await waitFor(() =>
      expect(io.setOperatorPassword).toHaveBeenCalledExactlyOnceWith({
        data: { operator_id: operatorA.id, password: "chosen-password-42" },
      }),
    );
    expect(io.resetPassword).not.toHaveBeenCalled();
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });

  it("sends only the recovery email and does not require a password", async () => {
    io.resetPassword.mockResolvedValue({ ok: true });
    renderPage();
    await screen.findByText(operatorA.full_name);
    fireEvent.click(
      screen.getByRole("button", { name: `איפוס סיסמה עבור ${operatorA.full_name}` }),
    );
    const dialog = within(screen.getByRole("dialog"));
    expect(dialog.queryByLabelText("סיסמה חדשה", { exact: true })).not.toBeInTheDocument();
    fireEvent.click(dialog.getByRole("button", { name: "שלח קישור איפוס במייל" }));
    expect(io.resetPassword).toHaveBeenCalledExactlyOnceWith({
      data: { user_id: operatorA.user_id },
    });
    expect(io.setOperatorPassword).not.toHaveBeenCalled();
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });
});
