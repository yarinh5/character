import { act, renderHook, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { it, expect, vi } from "vitest";
import { useOperatorNewQueue } from "@/hooks/useOperatorNewQueue";

const io = vi.hoisted(() => ({
  on: vi.fn().mockReturnThis(),
  subscribe: vi.fn().mockReturnThis(),
  removeChannel: vi.fn(),
  rpc: vi.fn().mockResolvedValue({ data: [], error: null }),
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
