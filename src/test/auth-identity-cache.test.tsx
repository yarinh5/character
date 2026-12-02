import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, render, screen, waitFor } from "@testing-library/react";
import type { Session } from "@supabase/supabase-js";
import { expect, it, vi } from "vitest";
import { AuthProvider, useAuth } from "@/lib/auth";

const io = vi.hoisted(() => ({ subscribe: vi.fn(), role: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    auth: {
      onAuthStateChange: io.subscribe,
      getSession: async () => ({ data: { session: null } }),
    },
    from: () => ({ select: () => ({ eq: io.role }) }),
  },
}));

function Identity() {
  const { user, role } = useAuth();
  return (
    <p>
      {user?.id ?? "guest"}/{role ?? "loading"}
    </p>
  );
}

it("clears cached requests on account change and ignores late role resolution", async () => {
  let emit!: (event: string, session: Session | null) => void;
  io.subscribe.mockImplementation((callback) => {
    emit = callback;
    return { data: { subscription: { unsubscribe: vi.fn() } } };
  });
  let finishFirst!: (value: { data: { role: string }[]; error: null }) => void;
  io.role.mockImplementation((_column, id) =>
    id === "one"
      ? new Promise((resolve) => {
          finishFirst = resolve;
        })
      : Promise.resolve({ data: [{ role: "client" }], error: null }),
  );
  const cache = new QueryClient();
  render(
    <QueryClientProvider client={cache}>
      <AuthProvider>
        <Identity />
      </AuthProvider>
    </QueryClientProvider>,
  );
  await act(async () => emit("SIGNED_IN", { user: { id: "one" } } as Session));
  await waitFor(() => expect(io.role).toHaveBeenCalledWith("user_id", "one"));
  cache.setQueryData(["private-fixture"], "one");
  await act(async () => emit("SIGNED_IN", { user: { id: "two" } } as Session));
  await screen.findByText("two/client");
  expect(cache.getQueryData(["private-fixture"])).toBeUndefined();
  await act(async () => finishFirst({ data: [{ role: "admin" }], error: null }));
  expect(screen.getByText("two/client")).toBeInTheDocument();
  cache.setQueryData(["private-fixture"], "two");
  await act(async () => emit("SIGNED_OUT", null));
  expect(cache.getQueryData(["private-fixture"])).toBeUndefined();
});
