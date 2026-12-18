import type { ComponentType, ReactNode } from "react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, renderHook, screen, waitFor, within } from "@testing-library/react";
import { beforeEach, expect, it, vi } from "vitest";
import { Route } from "@/routes/app.characters";
import { EMPTY_DISCOVERY_FILTERS, useDiscovery } from "@/hooks/useDiscovery";

const io = vi.hoisted(() => ({
  rpc: vi.fn(),
  navigate: vi.fn(),
  pathname: "/app/characters",
  page: vi.fn(),
}));
vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: unknown) => options,
  useRouterState: () => io.pathname,
  useNavigate: () => io.navigate,
  Outlet: () => null,
}));
vi.mock("@/lib/auth", () => ({
  useAuth: () => ({
    role: "client",
    user: { id: "client" },
    session: { user: { id: "client" } },
  }),
}));
vi.mock("@/lib/analyticsEvents", () => ({ trackAnalyticsEvent: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    rpc: io.rpc,
    from(table: string) {
      const query = {
        select: () => query,
        eq: () => query,
        order: () => query,
        range: (start: number, end: number) => io.page(table, start, end),
      };
      return query;
    },
  },
}));

const Page = (Route as unknown as { component: ComponentType }).component;
const base = { favorites_only: false };
const broad = { ...base, suggestions: true };
const card = {
  id: "synthetic",
  name: "דמות לדוגמה",
  cycle_id: "cycle",
  radius_status: "not_selected" as const,
  is_favorite: false,
  is_liked: false,
  interests: ["Music"],
};
const ok = (data: unknown) => ({ data, error: null });
const denied = { data: null, error: { code: "42501", message: "denied" } };
const read = "get_discovery_card";
const options = ["Music", "ארכיטקטורה", "ספרים", "טבע", "ציור", "טיולים"];
const check = (name: string) => screen.getByRole("checkbox", { name });
const button = (name: string) => screen.getByRole("button", { name });
function wrapper() {
  const cache = new QueryClient({ defaultOptions: { queries: { retry: false, retryDelay: 0 } } });
  return ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={cache}>{children}</QueryClientProvider>
  );
}

beforeEach(() => {
  vi.stubGlobal(
    "ResizeObserver",
    class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  );
  io.pathname = "/app/characters";
  io.rpc.mockReset().mockResolvedValue(ok([card]));
  io.page.mockReset().mockImplementation((table, start) => {
    const rows =
      table === "characters"
        ? [{ interests: ["Music", " music "] }, { interests: options.slice(1) }]
        : [];
    // Simulate a server page limit lower than the client's request.
    return { data: rows.slice(start, start + 1), count: rows.length, error: null };
  });
});

it("pages through all choices, applies ANY automatically, and keeps the selection on profile return", async () => {
  const view = render(<Page />, { wrapper: wrapper() });
  await screen.findByRole("checkbox", { name: "טיולים" });
  expect(screen.getAllByRole("checkbox")).toHaveLength(options.length + 1);
  fireEvent.click(check("Music"));
  await waitFor(() =>
    expect(io.rpc).toHaveBeenLastCalledWith(read, {
      _filters: { ...base, interest: "music" },
    }),
  );
  for (const option of options.slice(1)) fireEvent.click(check(option));
  const interests = ["music", "ארכיטקטורה", "טיולים", "טבע", "ספרים", "ציור"].sort();
  await waitFor(() =>
    expect(io.rpc).toHaveBeenLastCalledWith(read, {
      _filters: { ...base, interests, interest_match: "any" },
    }),
  );
  expect(screen.queryByRole("radiogroup")).toBeNull();
  expect(screen.queryByText(/יש לבחור התאמה/)).toBeNull();
  await waitFor(() => expect(button("לפרופיל")).toBeEnabled());
  fireEvent.click(button("לפרופיל"));
  expect(io.navigate).toHaveBeenCalledWith({
    to: "/app/characters/$characterId",
    params: { characterId: card.id },
  });
  io.pathname = "/app/characters/synthetic";
  view.rerender(<Page />);
  io.pathname = "/app/characters";
  view.rerender(<Page />);
  for (const option of options) expect(check(option)).toBeChecked();
  expect(screen.queryByRole("radio")).toBeNull();
  for (const option of options.slice(1)) fireEvent.click(check(option));
  await waitFor(() =>
    expect(io.rpc).toHaveBeenLastCalledWith(read, {
      _filters: { ...base, interest: "music" },
    }),
  );
  fireEvent.click(check("Music"));
  await waitFor(() => expect(io.rpc).toHaveBeenLastCalledWith(read, { _filters: base }));
});

it("keeps 80+ open and sends a finite upper age only below the endpoint", async () => {
  render(<Page />, { wrapper: wrapper() });
  await screen.findByText(card.name);
  const [lower] = screen.getAllByRole("slider");
  fireEvent.focus(lower);
  fireEvent.keyDown(lower, { key: "ArrowRight" });
  await screen.findByText("גיל 19-80+");
  expect(io.rpc).toHaveBeenLastCalledWith(read, { _filters: { ...base, min_age: 19 } });
});

it("allows the upper thumb to select 79 and restore the open upper age", async () => {
  render(<Page />, { wrapper: wrapper() });
  await screen.findByText(card.name);
  const sliders = screen.getAllByRole("slider");
  expect(sliders).toHaveLength(2);
  const upper = sliders[1];
  fireEvent.focus(upper);
  fireEvent.keyDown(upper, { key: "ArrowLeft" });
  await waitFor(() =>
    expect(io.rpc).toHaveBeenLastCalledWith(read, {
      _filters: { ...base, min_age: 18, max_age: 79 },
    }),
  );
  fireEvent.keyDown(upper, { key: "ArrowRight" });
  await waitFor(() =>
    expect(io.rpc).toHaveBeenLastCalledWith(read, {
      _filters: base,
    }),
  );
});

it("sends zero, one, two, three and four distinct choices without a minimum or cap", async () => {
  render(<Page />, { wrapper: wrapper() });
  await screen.findByRole("checkbox", { name: "ספרים" });
  expect(io.rpc).toHaveBeenLastCalledWith(read, { _filters: base });
  const interests: string[] = [];
  for (const option of options.slice(0, 4)) {
    fireEvent.click(check(option));
    interests.push(option.toLowerCase());
    const selection =
      interests.length === 1
        ? { interest: "music" }
        : { interests: [...interests].sort(), interest_match: "any" };
    await waitFor(() =>
      expect(io.rpc).toHaveBeenLastCalledWith(read, {
        _filters: { ...base, ...selection },
      }),
    );
  }
});

it.each([
  ["הוסף למועדפים", "set_character_favorite", "character_not_available", false],
  ["הוסף למועדפים", "set_character_favorite", "character_not_available", true],
  ["התחל שיחה", "start_or_get_conversation", "character_not_available", false],
  ["אהבתי", "set_character_swipe", "client_account_inactive", false],
] as const)(
  "removes a revoked card after %s (%s, %s, suggestion=%s)",
  async (label, action, message, suggestion) => {
    let revoked = false;
    io.rpc.mockImplementation((name, args) => {
      if (name === action) {
        revoked = true;
        return { data: null, error: { code: "P0001", message } };
      }
      if (revoked) return ok([]);
      if (args._filters.interest) return ok([]);
      return ok([card]);
    });
    render(<Page />, { wrapper: wrapper() });
    await screen.findByText(card.name);
    if (suggestion) {
      fireEvent.click(await screen.findByRole("checkbox", { name: "Music" }));
      await screen.findByText("הצעה מחוץ למסננים שלך");
    }
    await waitFor(() => expect(button(label)).toBeEnabled());
    fireEvent.click(button(label));
    await waitFor(() => expect(revoked).toBe(true));
    await waitFor(() => expect(io.rpc.mock.calls.at(-1)?.[0]).toBe(read));
    expect(screen.queryByText(card.name)).toBeNull();
    expect(io.navigate).not.toHaveBeenCalled();
  },
);

it.each([
  { code: "P0001", message: "client_account_inactive" },
  { code: "42501", message: "permission denied" },
])("does not retry a confirmed admission denial with a cached card: $message", async (error) => {
  const { result } = renderHook(() => useDiscovery("client"), { wrapper: wrapper() });
  await waitFor(() => expect(result.current.activeCharacter?.id).toBe(card.id));
  io.rpc.mockResolvedValue({ data: null, error });
  await result.current.retry();
  await waitFor(() => expect(result.current.isError).toBe(true));
  expect(io.rpc).toHaveBeenCalledTimes(2);
  expect(result.current.activeCharacter).toBeNull();
});

it.each([true, false])("revisits a cached filter after account denial=%s", async (revoked) => {
  const { result, rerender } = renderHook(
    (interest: string | null) => useDiscovery("client", { ...EMPTY_DISCOVERY_FILTERS, interest }),
    { wrapper: wrapper(), initialProps: null as string | null },
  );
  await waitFor(() => expect(result.current.activeCharacter?.id).toBe(card.id));
  io.rpc.mockResolvedValueOnce(
    revoked
      ? { data: null, error: { code: "P0001", message: "client_account_inactive" } }
      : ok([{ ...card, id: "other" }]),
  );
  rerender("music");
  await waitFor(() =>
    expect(revoked ? result.current.isError : result.current.activeCharacter?.id === "other").toBe(
      true,
    ),
  );
  io.rpc.mockReturnValueOnce(new Promise(() => {}));
  rerender(null);
  expect(result.current.activeCharacter?.id).toBe(revoked ? undefined : card.id);
});

it("rolls back a transient favorite failure without evicting a valid card", async () => {
  const { result } = renderHook(() => useDiscovery("client"), { wrapper: wrapper() });
  await waitFor(() => expect(result.current.activeCharacter?.id).toBe(card.id));
  const error = { message: "Failed to fetch" };
  io.rpc.mockResolvedValueOnce({ data: null, error });
  await expect(result.current.setFavorite(card.id, true)).rejects.toEqual(error);
  await waitFor(() => expect(result.current.isFavoritePending).toBe(false));
  expect(result.current.activeCharacter?.id).toBe(card.id);
  expect(result.current.isFavorite).toBe(false);
  expect(io.rpc).toHaveBeenCalledTimes(2);
});

it("uses one key and swipe snapshot across order, whitespace, case and duplicates", async () => {
  const { result, rerender } = renderHook(
    (interests: string[]) =>
      useDiscovery("client", {
        ...EMPTY_DISCOVERY_FILTERS,
        interests,
      }),
    { wrapper: wrapper(), initialProps: [" Music ", "art", "MUSIC"] },
  );
  await waitFor(() => expect(result.current.activeCharacter?.id).toBe(card.id));
  rerender(["art", "music"]);
  const snapshot = { ...base, interests: ["art", "music"], interest_match: "any" };
  expect(io.rpc.mock.calls).toEqual([[read, { _filters: snapshot }]]);
  await result.current.swipe(result.current.activeCharacter!, "pass");
  expect(io.rpc).toHaveBeenCalledWith("set_character_swipe", {
    _character_id: card.id,
    _cycle_id: card.cycle_id,
    _filters: snapshot,
    _swipe: "pass",
  });
});

it("separates a broader card from empty favorites, likes in its own cycle and stops on exhaustion", async () => {
  io.rpc
    .mockResolvedValueOnce(ok([card]))
    .mockResolvedValueOnce(ok([]))
    .mockResolvedValueOnce(ok([card]))
    .mockResolvedValueOnce(ok({ first_like: true }))
    .mockResolvedValueOnce(ok([]));
  render(<Page />, { wrapper: wrapper() });
  await screen.findByText(card.name);
  fireEvent.click(check("מועדפים בלבד"));
  await screen.findByText("הצעה מחוץ למסננים שלך");
  expect(check("מועדפים בלבד")).toBeChecked();
  expect(button("הוסף למועדפים")).toBeEnabled();
  expect(screen.queryByText("הדמות שמורה במועדפים")).toBeNull();
  fireEvent.click(button("אהבתי"));
  await screen.findByText("אין הצעות נוספות כרגע");
  expect(io.rpc.mock.calls).toEqual([
    [read, { _filters: base }],
    [read, { _filters: { ...base, favorites_only: true } }],
    [read, { _filters: broad }],
    [
      "set_character_swipe",
      {
        _character_id: card.id,
        _cycle_id: card.cycle_id,
        _filters: broad,
        _swipe: "like",
      },
    ],
    [read, { _filters: broad }],
  ]);
  fireEvent.click(button("איפוס מסננים"));
  expect(check("מועדפים בלבד")).not.toBeChecked();
  await waitFor(() => expect(io.rpc).toHaveBeenLastCalledWith(read, { _filters: base }));
});

it("broadens all soft filters once without applying the radius to the suggestion deck", async () => {
  io.rpc.mockResolvedValue(ok([]));
  const { result } = renderHook(
    () =>
      useDiscovery("client", {
        ...EMPTY_DISCOVERY_FILTERS,
        min_age: 20,
        max_age: 35,
        city_id: "city",
        favorites_only: true,
        max_distance_km: 12,
        interests: ["missing", "absent"],
      }),
    { wrapper: wrapper() },
  );
  await waitFor(() => expect(result.current.isEmpty).toBe(true));
  expect(io.rpc.mock.calls).toEqual([
    [
      read,
      {
        _filters: {
          min_age: 20,
          max_age: 35,
          city_id: "city",
          favorites_only: true,
          max_distance_km: 12,
          interests: ["absent", "missing"],
          interest_match: "any",
        },
      },
    ],
    [read, { _filters: broad, _suggestion_radius_km: 12 }],
  ]);
});

it.each([true, false])(
  "never displays cycle hints or a previous-views selector (legacy flag %s)",
  async (recycled) => {
    io.rpc.mockResolvedValue(ok([{ ...card, is_recycled: recycled, cycle_number: 928 }]));
    render(<Page />, { wrapper: wrapper() });
    await screen.findByText(card.name);
    expect(screen.queryByText(/מחזור|928|נצפו בעבר|צפיות קודמות/)).toBeNull();
    expect(screen.queryByRole("combobox", { name: "הצגה" })).toBeNull();
  },
);

it.each([
  ["outside", "מחוץ לטווח המרחק שנבחר"],
  ["unknown", "המרחק אינו ידוע"],
  ["within", null],
] as const)(
  "labels %s distance on the suggested card without disclosing a distance",
  async (status, label) => {
    io.rpc
      .mockResolvedValueOnce(ok([card]))
      .mockResolvedValueOnce(ok([]))
      .mockResolvedValueOnce(ok([{ ...card, radius_status: status }]));
    render(<Page />, { wrapper: wrapper() });
    await screen.findByText(card.name);
    const distance = screen.getByRole("spinbutton");
    fireEvent.change(distance, { target: { value: "12" } });
    await screen.findByText("הצעה מחוץ למסננים שלך");
    const surface = within(
      screen.getByRole("heading", { name: card.name }).closest<HTMLElement>(".touch-pan-y")!,
    );
    if (label) expect(surface.getByText(label)).toBeVisible();
    if (status !== "outside") expect(surface.queryByText(/מחוץ לטווח/)).toBeNull();
    if (status !== "unknown") expect(surface.queryByText(/המרחק אינו ידוע/)).toBeNull();
    expect(surface.queryByText(/ק״מ|km/i)).toBeNull();
    expect(screen.queryByText(/צפיות קודמות|מחזור/)).toBeNull();
    expect(distance).toHaveValue(12);
    expect(io.rpc).toHaveBeenLastCalledWith(read, { _filters: broad, _suggestion_radius_km: 12 });
  },
);

it("rechecks the radius for the same suggestion and swipes only its broad snapshot", async () => {
  io.rpc.mockImplementation((name, args) => {
    if (name !== read) return ok({});
    if (!args._filters.suggestions) return ok([]);
    return ok([
      { ...card, radius_status: args._suggestion_radius_km === 2 ? "outside" : "within" },
    ]);
  });
  const { result, rerender } = renderHook(
    (radius: number) =>
      useDiscovery("client", { ...EMPTY_DISCOVERY_FILTERS, max_distance_km: radius }),
    { wrapper: wrapper(), initialProps: 2 },
  );
  await waitFor(() => expect(result.current.activeCharacter?.radius_status).toBe("outside"));
  rerender(15);
  await waitFor(() => expect(result.current.activeCharacter?.radius_status).toBe("within"));
  await result.current.swipe(result.current.activeCharacter!, "pass");
  expect(io.rpc).toHaveBeenCalledWith("set_character_swipe", {
    _character_id: card.id,
    _cycle_id: card.cycle_id,
    _filters: broad,
    _swipe: "pass",
  });
  expect(io.rpc).toHaveBeenLastCalledWith(read, { _filters: broad, _suggestion_radius_km: 15 });
});

it.each(["exact", "suggestion"])("does not treat a failed %s read as empty", async (stage) => {
  if (stage === "suggestion") io.rpc.mockResolvedValueOnce(ok([]));
  io.rpc.mockResolvedValue(denied);
  const { result } = renderHook(
    () =>
      useDiscovery("client", {
        ...EMPTY_DISCOVERY_FILTERS,
        city_id: "unknown",
      }),
    { wrapper: wrapper() },
  );
  await waitFor(() => expect(result.current.isError).toBe(true));
  expect(result.current.isEmpty).toBe(false);
  expect(io.rpc.mock.calls.some(([, args]) => args._filters.suggestions)).toBe(
    stage === "suggestion",
  );
});

it("reevaluates favorites-only after removing its last match", async () => {
  io.rpc
    .mockResolvedValueOnce(ok([{ ...card, is_favorite: true }]))
    .mockResolvedValueOnce(ok({ is_favorite: false }))
    .mockResolvedValueOnce(ok([]))
    .mockResolvedValueOnce(ok([card]));
  const { result } = renderHook(
    () =>
      useDiscovery("client", {
        ...EMPTY_DISCOVERY_FILTERS,
        favorites_only: true,
      }),
    { wrapper: wrapper() },
  );
  await waitFor(() => expect(result.current.isFavorite).toBe(true));
  await result.current.setFavorite(card.id, false);
  await waitFor(() => expect(result.current.activeCharacter?.filtersSnapshot).toEqual(broad));
  expect(result.current.isFavorite).toBe(false);
});

it("does not broaden malformed RPC results", async () => {
  io.rpc.mockResolvedValue(ok([null]));
  const { result } = renderHook(
    () =>
      useDiscovery("client", {
        ...EMPTY_DISCOVERY_FILTERS,
        favorites_only: true,
      }),
    { wrapper: wrapper() },
  );
  await waitFor(() => expect(result.current.isError).toBe(true));
  expect(io.rpc.mock.calls.every(([, args]) => args._filters.favorites_only)).toBe(true);
});

it("shows an options page failure instead of an incomplete list and can retry", async () => {
  io.page
    .mockResolvedValueOnce({ ...ok([]), count: 0 })
    .mockResolvedValueOnce({ ...ok([{ interests: ["Music"] }]), count: 2 })
    .mockResolvedValueOnce(denied);
  render(<Page />, { wrapper: wrapper() });
  expect(await screen.findByRole("alert")).toHaveTextContent("טעינת הערים ותחומי העניין נכשלה");
  expect(screen.queryByRole("checkbox", { name: "Music" })).toBeNull();
  fireEvent.click(button("נסה שוב"));
  expect(await screen.findByRole("checkbox", { name: "טיולים" })).not.toBeChecked();
  expect(screen.queryByRole("alert")).toBeNull();
});
