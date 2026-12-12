import type { ComponentType } from "react";
import { act, render, waitFor } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";

const io = vi.hoisted(() => ({
  callbacks: [] as Array<() => void>,
  invalidate: vi.fn(),
  removeChannel: vi.fn(),
}));

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: unknown) => options,
  Link: ({ children }: { children: React.ReactNode }) => <span>{children}</span>,
}));

vi.mock("@tanstack/react-query", () => ({
  useQuery: () => ({ data: undefined, isLoading: true, error: null }),
  useQueryClient: () => ({ invalidateQueries: io.invalidate }),
}));

vi.mock("@/components/operator/OperatorLayout", () => ({
  useOperator: () => ({ operator: null, isAdmin: true, walletBalance: null, refresh: vi.fn() }),
  ConversationStatusBadge: () => null,
}));

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    channel: () => {
      const channel = {
        on: (_type: string, _config: unknown, callback: () => void) => {
          io.callbacks.push(callback);
          return channel;
        },
        subscribe: () => channel,
      };
      return channel;
    },
    removeChannel: io.removeChannel,
  },
}));

import { Route } from "@/routes/operator.index";

const Page = (Route as unknown as { component: ComponentType }).component;

beforeEach(() => {
  io.callbacks.length = 0;
  io.invalidate.mockReset();
  io.removeChannel.mockReset();
});

describe("operator dashboard refresh", () => {
  it("coalesces a burst of realtime events into one stats refresh", async () => {
    render(<Page />);
    expect(io.callbacks).toHaveLength(3);

    for (let i = 0; i < 12; i += 1) {
      act(() => io.callbacks[i % 3]());
      await new Promise((resolve) => setTimeout(resolve, 10));
    }

    await waitFor(() => expect(io.invalidate).toHaveBeenCalledTimes(1));
    expect(io.invalidate).toHaveBeenCalledWith({ queryKey: ["operator-stats"] });

    act(() => io.callbacks[0]());
    await waitFor(() => expect(io.invalidate).toHaveBeenCalledTimes(2));
  });
});
