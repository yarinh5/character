import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { beforeEach, describe, expect, it, vi } from "vitest";

const io = vi.hoisted(() => ({
  rpc: vi.fn(),
  invoke: vi.fn(),
  signOut: vi.fn(),
  navigate: vi.fn(),
  success: vi.fn(),
  error: vi.fn(),
  sessionUserId: "client-a" as string | null,
}));

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: Record<string, unknown>) => ({
    ...options,
    useSearch: () => {
      const search = new URLSearchParams(window.location.search);
      return { request: search.get("request"), token: search.get("token") };
    },
  }),
  useNavigate: () => io.navigate,
}));
vi.mock("@/lib/auth", () => ({
  useAuth: () => ({
    loading: false,
    session: io.sessionUserId ? { user: { id: io.sessionUserId } } : null,
    signOut: io.signOut,
  }),
}));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: { rpc: io.rpc, functions: { invoke: io.invoke } },
}));
vi.mock("sonner", () => ({ toast: { success: io.success, error: io.error } }));

import { CancelAccountDeletionPage } from "@/routes/cancel-account-deletion";

const status = {
  id: "00000000-0000-4000-8000-000000000010",
  status: "cancellation_window",
  requested_at: "2026-11-11T08:00:00.000Z",
  confirmed_at: "2026-11-11T08:05:00.000Z",
  cancellation_deadline: "2026-11-18T08:05:00.000Z",
  content_deletion_due_at: "2026-12-11T08:05:00.000Z",
  active_system_completed_at: null,
  failure_code: null,
};

beforeEach(() => {
  io.rpc.mockReset();
  io.invoke.mockReset();
  io.signOut.mockReset().mockResolvedValue(undefined);
  io.navigate.mockReset().mockResolvedValue(undefined);
  io.success.mockReset();
  io.error.mockReset();
  io.sessionUserId = "client-a";
  window.history.replaceState({}, "", "/cancel-account-deletion");
});

describe("account deletion cancellation", () => {
  it("requests a one-time email instead of cancelling from the old session", async () => {
    io.rpc.mockResolvedValueOnce({ data: [status], error: null });
    io.invoke.mockResolvedValueOnce({
      data: { request_id: status.id, delivery_status: "provider_requested" },
      error: null,
    });
    renderPage();

    expect(await screen.findByText("מאושרת — בתוך חלון הביטול")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "שלח קישור לביטול הבקשה" }));

    await waitFor(() =>
      expect(io.invoke).toHaveBeenCalledWith("account-deletion-cancel-request", { body: {} }),
    );
    await waitFor(() => expect(io.signOut).toHaveBeenCalledTimes(1));
    expect(io.navigate).toHaveBeenCalledWith({ to: "/login", replace: true });
    expect(io.success).toHaveBeenCalledWith("בקשת קישור הביטול הועברה לספק הדוא״ל");
  });

  it("consumes the one-time email proof and forces a fresh login after cancellation", async () => {
    window.history.replaceState(
      {},
      "",
      `/cancel-account-deletion?request=${status.id}&token=one-time`,
    );
    io.rpc.mockResolvedValueOnce({ data: [status], error: null });
    io.invoke.mockResolvedValueOnce({
      data: { status: "cancelled", requires_new_login: true },
      error: null,
    });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "אשר ביטול לאחר אימות" }));
    await waitFor(() =>
      expect(io.invoke).toHaveBeenCalledWith("account-deletion-cancel", {
        body: { request_id: status.id, token: "one-time" },
      }),
    );
    await waitFor(() => expect(io.signOut).toHaveBeenCalledTimes(1));
    expect(io.success).toHaveBeenCalledWith("בקשת המחיקה בוטלה. יש להתחבר מחדש כדי להמשיך.");
  });

  it("does not claim success after a partial or malformed server response", async () => {
    io.rpc.mockResolvedValueOnce({ data: [status], error: null });
    io.invoke.mockResolvedValueOnce({ data: { status: "processing" }, error: null });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "שלח קישור לביטול הבקשה" }));
    await waitFor(() => expect(io.error).toHaveBeenCalledWith("ביטול בקשת המחיקה נכשל"));
    expect(io.signOut).not.toHaveBeenCalled();
    expect(screen.getByRole("button", { name: "שלח קישור לביטול הבקשה" })).toBeEnabled();
  });

  it("reads the persisted cancellation after losing the reply without asserting sign-out", async () => {
    window.history.replaceState(
      {},
      "",
      `/cancel-account-deletion?request=${status.id}&token=one-time`,
    );
    io.rpc
      .mockResolvedValueOnce({ data: [status], error: null })
      .mockResolvedValueOnce({ data: [{ ...status, status: "cancelled" }], error: null });
    io.invoke.mockRejectedValueOnce(new TypeError("Failed to fetch"));
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "אשר ביטול לאחר אימות" }));

    expect(await screen.findByText("בוטלה", { exact: true })).toBeInTheDocument();
    expect(io.rpc).toHaveBeenCalledTimes(2);
    expect(io.invoke).toHaveBeenCalledTimes(1);
    expect(io.success).not.toHaveBeenCalled();
    expect(io.error).not.toHaveBeenCalled();
    expect(io.signOut).not.toHaveBeenCalled();
    expect(io.navigate).not.toHaveBeenCalled();
  });

  it("rechecks only status if a partial reply leaves the original proof outcome unknown", async () => {
    window.history.replaceState(
      {},
      "",
      `/cancel-account-deletion?request=${status.id}&token=one-time`,
    );
    io.rpc.mockResolvedValue({ data: [status], error: null });
    io.invoke.mockResolvedValueOnce({ data: { status: "cancelled" }, error: null });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "אשר ביטול לאחר אימות" }));

    expect(await screen.findByRole("alert")).toHaveTextContent("לא התקבל אישור לביטול");
    expect(screen.queryByRole("button", { name: "אשר ביטול לאחר אימות" })).not.toBeInTheDocument();
    const recheck = screen.getByRole("button", { name: "בדיקת מצב הבקשה" });
    await waitFor(() => expect(recheck).toBeEnabled());
    fireEvent.click(recheck);
    await waitFor(() => expect(io.rpc).toHaveBeenCalledTimes(3));
    expect(io.invoke).toHaveBeenCalledTimes(1);
    expect(io.signOut).not.toHaveBeenCalled();
  });

  it("requires authentication before reading or mutating a deletion request", async () => {
    io.sessionUserId = null;
    renderPage();
    expect(screen.getByText(/יש להתחבר מחדש/)).toBeInTheDocument();
    expect(io.rpc).not.toHaveBeenCalled();
  });
});

function renderPage() {
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry: false }, mutations: { retry: false } },
  });
  return render(
    <QueryClientProvider client={queryClient}>
      <CancelAccountDeletionPage />
    </QueryClientProvider>,
  );
}

describe("account deletion verification recovery", () => {
  const action = "שלח קישור אימות חדש להמשך המחיקה";
  const cancelAction = "שלח קישור לביטול הבקשה";
  const recoverable = {
    ...status,
    cancellation_deadline: new Date(Date.now() + 60 * 60 * 1000).toISOString(),
    failure_code: "auth_session_revocation_failed",
  };
  const confirmation = { request: recoverable, delivery_status: "provider_requested" };

  it("explicitly requests a fresh verification link for the existing deletion", async () => {
    io.rpc.mockResolvedValue({ data: [recoverable], error: null });
    io.invoke.mockResolvedValueOnce({ data: confirmation, error: null });
    renderPage();

    const recover = await screen.findByRole("button", { name: action });
    expect(screen.getByRole("button", { name: cancelAction })).toBeEnabled();
    expect(io.invoke).not.toHaveBeenCalled();
    fireEvent.click(recover);

    expect(io.invoke).toHaveBeenCalledExactlyOnceWith("account-deletion-request", {
      body: { resume_request_id: status.id },
    });
    await waitFor(() =>
      expect(io.success).toHaveBeenCalledWith("בקשת קישור האימות הועברה לספק הדוא״ל"),
    );
    expect(io.signOut).not.toHaveBeenCalled();
  });

  it.each([
    ["healthy", { failure_code: null }],
    ["different failure", { failure_code: "AUTH_SESSION_REVOCATION_FAILED" }],
    ["expired", { cancellation_deadline: new Date(Date.now() - 60_000).toISOString() }],
    ["malformed", { cancellation_deadline: "not-a-date" }],
    ["missing deadline", { cancellation_deadline: null }],
    ["terminal", { status: "cancelled" }],
  ])("does not offer recovery for %s status", async (_name, overrides) => {
    const loadedStatus = { ...recoverable, ...overrides };
    io.rpc.mockResolvedValue({ data: [loadedStatus], error: null });
    renderPage();

    if (loadedStatus.status === "cancelled") {
      expect(await screen.findByText("בוטלה", { exact: true })).toBeInTheDocument();
    } else {
      expect(await screen.findByRole("button", { name: cancelAction })).toBeEnabled();
    }
    expect(screen.queryByRole("button", { name: action })).not.toBeInTheDocument();
    expect(io.invoke).not.toHaveBeenCalled();
  });

  it("does not offer recovery with cancellation proof or after its uncertain submission", async () => {
    window.history.replaceState(
      {},
      "",
      `/cancel-account-deletion?request=${status.id}&token=one-time`,
    );
    io.rpc.mockResolvedValue({ data: [recoverable], error: null });
    io.invoke.mockRejectedValueOnce(new TypeError("Failed to fetch"));
    const queryClient = new QueryClient();
    const page = () => (
      <QueryClientProvider client={queryClient}>
        <CancelAccountDeletionPage />
      </QueryClientProvider>
    );
    const { rerender } = render(page());

    const cancel = await screen.findByRole("button", { name: "אשר ביטול לאחר אימות" });
    expect(screen.queryByRole("button", { name: action })).not.toBeInTheDocument();
    fireEvent.click(cancel);
    await screen.findByRole("button", { name: "בדיקת מצב הבקשה" });

    window.history.replaceState({}, "", "/cancel-account-deletion");
    rerender(page());
    expect(screen.queryByRole("button", { name: action })).not.toBeInTheDocument();
    expect(io.invoke).toHaveBeenCalledTimes(1);
  });

  it.each([
    ["no response body", null],
    ["no delivery acknowledgment", { request: recoverable }],
    ["no request", { delivery_status: "provider_requested" }],
    ["a different request", { ...confirmation, request: { ...recoverable, id: "other" } }],
    ["a different state", { ...confirmation, request: { ...recoverable, status: "cancelled" } }],
  ])("does not confirm recovery with %s", async (_name, data) => {
    io.rpc.mockResolvedValue({ data: [recoverable], error: null });
    io.invoke.mockResolvedValueOnce({ data, error: null });
    renderPage();

    fireEvent.click(await screen.findByRole("button", { name: action }));
    await waitFor(() => expect(io.error).toHaveBeenCalledTimes(1));
    expect(io.success).not.toHaveBeenCalled();
    expect(await screen.findByRole("button", { name: cancelAction })).toBeEnabled();
  });

  it.each([action, cancelAction])(
    "prevents parallel submissions after clicking %s",
    async (name) => {
      io.rpc.mockResolvedValue({ data: [recoverable], error: null });
      let finish!: (value: { data: null; error: Error }) => void;
      io.invoke.mockReturnValueOnce(new Promise((resolve) => (finish = resolve)));
      renderPage();

      const recover = await screen.findByRole("button", { name: action });
      const cancel = screen.getByRole("button", { name: cancelAction });
      fireEvent.click(name === action ? recover : cancel);
      expect(recover).toBeDisabled();
      expect(cancel).toBeDisabled();
      fireEvent.click(recover);
      fireEvent.click(cancel);
      expect(io.invoke).toHaveBeenCalledTimes(1);

      finish({ data: null, error: new Error("not confirmed") });
      await waitFor(() => expect(recover).toBeEnabled());
      expect(cancel).toBeEnabled();
    },
  );

  it("ignores recovery feedback after switching identities", async () => {
    io.rpc
      .mockResolvedValueOnce({ data: [recoverable], error: null })
      .mockResolvedValueOnce({ data: [], error: null });
    let finish!: (value: { data: typeof confirmation; error: null }) => void;
    io.invoke.mockReturnValueOnce(new Promise((resolve) => (finish = resolve)));
    const queryClient = new QueryClient();
    const page = () => (
      <QueryClientProvider client={queryClient}>
        <CancelAccountDeletionPage />
      </QueryClientProvider>
    );
    const { rerender } = render(page());
    fireEvent.click(await screen.findByRole("button", { name: action }));

    io.sessionUserId = "client-b";
    rerender(page());
    expect(await screen.findByText("לא נמצאה בקשת מחיקה לחשבון זה.")).toBeInTheDocument();
    finish({ data: confirmation, error: null });
    await Promise.resolve();
    expect(io.success).not.toHaveBeenCalled();
    expect(io.error).not.toHaveBeenCalled();
  });
});
