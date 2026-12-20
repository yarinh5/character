import { act, renderHook, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { it, expect, vi } from "vitest";
import { useOperatorNewQueue } from "@/hooks/useOperatorNewQueue";

const io = vi.hoisted(() => ({
  on: vi.fn().mockReturnThis(),
  subscribe: vi.fn().mockReturnThis(),
  removeChannel: vi.fn(),
  rpc: vi.fn().mockResolvedValue({ data: [], count: 0, error: null }),
}));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { ...io, channel: () => io } }));
it("updates NEW and SLA from an authorized conversation change, never unpublished queue tables", async () => {
  const client = new QueryClient();
  const invalidate = vi.spyOn(client, "invalidateQueries");
  const hook = renderHook(() => useOperatorNewQueue("worker"), {
    wrapper: ({ children }) => (
      <QueryClientProvider client={client}>{children}</QueryClientProvider>
    ),
  });
  expect(io.on.mock.calls.map(([, config]) => config.table)).toEqual(["conversations"]);
  const refresh = io.on.mock.calls[0][2];
  act(() => {
    refresh();
    refresh();
    refresh();
  });
  await waitFor(() =>
    expect(invalidate).toHaveBeenCalledWith({ queryKey: ["operator-new-queue", "worker"] }),
  );
  expect(invalidate).toHaveBeenCalledWith({ queryKey: ["operator-new-sla-summary", "worker"] });
  expect(invalidate).toHaveBeenCalledTimes(2);
  hook.unmount();
  expect(io.removeChannel).toHaveBeenCalledWith(io);
  client.clear();
});

function renderQueue(next: { data: unknown; count: number | null; error: unknown }) {
  const first = Array.from({ length: 1000 }, (_, i) => ({ work_item_id: String(i) }));
  const range = vi.fn().mockResolvedValue(next);
  io.rpc.mockImplementation((name: string, _args: unknown, options: unknown) => {
    if (name !== "get_operator_new_queue") return Promise.resolve({ data: [], error: null });
    expect(options).toEqual({ count: "exact" });
    return { data: first, count: 1505, error: null, range };
  });
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const hook = renderHook(() => useOperatorNewQueue("worker"), {
    wrapper: ({ children }) => (
      <QueryClientProvider client={client}>{children}</QueryClientProvider>
    ),
  });
  return { hook, client, range };
}

it("reads the complete authorized NEW queue beyond the gateway row cap", async () => {
  const data = Array.from({ length: 505 }, (_, i) => ({ work_item_id: String(i + 1000) }));
  const { hook, client, range } = renderQueue({ data, count: 1505, error: null });
  try {
    await waitFor(() => expect(hook.result.current.items).toHaveLength(1505));
    expect(range).toHaveBeenCalledExactlyOnceWith(1000, 1504);
    expect(hook.result.current.items.at(-1)?.work_item_id).toBe("1504");
  } finally {
    hook.unmount();
    client.clear();
  }
});

it.each([
  { data: null, count: null, error: { code: "42501" } },
  { data: [], count: 1505, error: null },
  {
    data: Array.from({ length: 505 }, (_, i) => ({ work_item_id: String(i + 999) })),
    count: 1505,
    error: null,
  },
  { data: [{ work_item_id: "1000" }], count: 1001, error: null },
])("does not publish partial queue pages on failure or drift %#", async (page) => {
  const { hook, client, range } = renderQueue(page);
  try {
    await waitFor(() => expect(hook.result.current.isError).toBe(true));
    expect(hook.result.current.items).toEqual([]);
    expect(range).toHaveBeenCalledTimes(1);
  } finally {
    hook.unmount();
    client.clear();
  }
});
