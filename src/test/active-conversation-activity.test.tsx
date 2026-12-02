import { act, renderHook } from "@testing-library/react";
import { expect, it, vi } from "vitest";
import { useActiveConversation } from "@/lib/activeConversation";

const executed = vi.hoisted(() => vi.fn());
vi.mock("@/lib/auth", () => ({ useAuth: () => ({ user: { id: "viewer" }, role: "client" }) }));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    rpc: (name: string, args: unknown) => ({
      then(resolve: (value: unknown) => unknown) {
        executed(name, args);
        return Promise.resolve({ data: null, error: null }).then(resolve);
      },
    }),
  },
}));

it("executes the open heartbeat and releases it after the last in-flight touch", async () => {
  vi.useFakeTimers();
  try {
    const view = renderHook(() => useActiveConversation("conversation", "client"));
    await act(() => vi.advanceTimersByTimeAsync(0));
    await act(() => vi.advanceTimersByTimeAsync(25000));
    view.unmount();
    await act(() => vi.advanceTimersByTimeAsync(50000));
    expect(executed.mock.calls).toEqual([
      [
        "touch_active_conversation",
        { _conversation_id: "conversation", _role: "client", _view_id: expect.any(String) },
      ],
      [
        "touch_active_conversation",
        { _conversation_id: "conversation", _role: "client", _view_id: expect.any(String) },
      ],
      [
        "leave_active_conversation",
        { _conversation_id: "conversation", _view_id: expect.any(String) },
      ],
    ]);
    expect(executed.mock.calls[0][1]._view_id).toBe(executed.mock.calls[2][1]._view_id);
  } finally {
    vi.useRealTimers();
  }
});
