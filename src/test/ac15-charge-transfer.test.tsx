import type { ComponentType, ReactNode } from "react";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { expect, it, vi } from "vitest";

const io = vi.hoisted(() => ({
  rpc: vi.fn(),
  error: vi.fn(),
  invalidateQueries: vi.fn(),
  setQueryData: vi.fn(),
}));

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: object) => ({
    ...options,
    useParams: () => ({ conversationId: "chat" }),
  }),
  Link: ({ children }: { children: ReactNode }) => <>{children}</>,
  useNavigate: () => vi.fn(),
}));
vi.mock("@tanstack/react-query", () => ({
  useQueryClient: () => io,
  useQuery: () => ({
    data: {
      conv: { id: "chat", status: "open", assigned_operator_id: "a" },
      availableOps: [{ id: "b", full_name: "Worker B", availability_status: "available" }],
      notes: [],
      reports: [],
    },
  }),
}));
vi.mock("@/integrations/supabase/client", () => {
  const query = {
    select: () => query,
    eq: () => query,
    order: () => query,
    limit: async () => ({ data: [] }),
  };
  const channel = { on: () => channel, subscribe: () => channel };
  return {
    supabase: { rpc: io.rpc, channel: () => channel, removeChannel: vi.fn(), from: () => query },
  };
});
vi.mock("sonner", () => ({ toast: { error: io.error, success: vi.fn() } }));
vi.mock("@/lib/auth", () => ({ useAuth: () => ({ user: { id: "admin" } }) }));
vi.mock("@/lib/activeConversation", () => ({ useActiveConversation: vi.fn() }));
vi.mock("@/components/admin/AdminLayout", () => ({ StatusBadge: () => null }));
vi.mock("@/components/chat/CustomerInfoPanel", () => ({
  CustomerInfoPanel: () => null,
  useCustomerInfo: vi.fn(),
}));
vi.mock("@/hooks/useMessageAttachmentAccessMap", () => ({
  useMessageAttachmentAccessMap: () => ({}),
}));

import { Route } from "@/routes/admin.conversations.$conversationId";

it("reuses an unconfirmed transfer intent but starts a new one after a superseded handoff", async () => {
  const Page = (Route as unknown as { component: ComponentType }).component;
  Object.defineProperty(HTMLElement.prototype, "scrollTo", { configurable: true, value: vi.fn() });
  Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
    configurable: true,
    value: vi.fn(),
  });
  io.rpc
    .mockResolvedValueOnce({ data: null, status: 0, error: { message: "lost response" } })
    .mockResolvedValueOnce({ data: null, error: { message: "admin_transfer_superseded" } })
    .mockResolvedValue({ data: { conversation_id: "chat", operator_id: "b", cycle_id: "new" } });
  render(<Page />);
  const reason = screen.getByLabelText("סיבת העברת טיפול לעובד אחר");
  const selectWorker = async () => {
    fireEvent.change(reason, { target: { value: "Move to B" } });
    fireEvent.keyDown(screen.getAllByRole("combobox")[0], { key: "Enter" });
    fireEvent.keyDown(await screen.findByRole("option", { name: /Worker B/ }), { key: "Enter" });
  };
  await selectWorker();
  await waitFor(() => expect(io.error).toHaveBeenCalledTimes(1));
  expect(io.rpc).toHaveBeenCalledWith("admin_reassign_conversation_once", {
    _conversation_id: "chat",
    _operator_id: "b",
    _reason: "Move to B",
    _idempotency_key: expect.any(String),
  });
  await selectWorker();
  await waitFor(() => expect(io.error).toHaveBeenCalledTimes(2));
  expect(io.rpc.mock.calls[1]).toEqual(io.rpc.mock.calls[0]);
  expect(io.setQueryData).not.toHaveBeenCalled();
  expect(io.invalidateQueries).toHaveBeenCalledWith({ queryKey: ["admin-conv", "chat"] });
  await selectWorker();
  await waitFor(() => expect(io.setQueryData).toHaveBeenCalledTimes(1));
  expect(io.rpc.mock.calls[2][1]._idempotency_key).not.toBe(
    io.rpc.mock.calls[0][1]._idempotency_key,
  );
  expect(reason).toHaveValue("");
});
