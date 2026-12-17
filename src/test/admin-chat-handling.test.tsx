import type { ReactNode } from "react";
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { beforeEach, expect, it, vi } from "vitest";
import { getOldestMessageCursor, sortMessagesAsc } from "@/lib/messagePagination";

const io = vi.hoisted(() => ({
  from: vi.fn(),
  channel: vi.fn(),
  rpc: vi.fn(),
  invalidateQueries: vi.fn(),
  setQueryData: vi.fn(),
  error: vi.fn(),
  roleLookup: vi.fn(),
}));
const cid = "00000000-0000-4000-8000-000000000410";
const op = "00000000-0000-4000-8000-000000000411";
const cycle = "00000000-0000-4000-8000-000000000412";
const user = { id: "admin-a" };
type Row = ReturnType<typeof message>;
function message(n: number, created_at: string, overrides = {}) {
  return {
    id: `00000000-0000-4000-8000-${String(9000 - n).padStart(12, "0")}`,
    handling_sequence: n + 1,
    content: `chat row ${n}`,
    created_at,
    sender_type: "client",
    sender_id: "client-a",
    operator_id: null,
    is_read: false,
    ...overrides,
  };
}
const routeData = () => ({
  conv: {
    id: cid,
    client_id: "client-a",
    status: "open",
    assigned_operator_id: null as string | null,
    characters: { name: "דמות" },
    operators: null,
    inactivity_expires_at: new Date(Date.now() + 180_000).toISOString() as string | null,
    late_claim_expires_at: null,
  },
  currentOperator: { id: op, full_name: "Admin", is_active: true } as {
    id: string;
    full_name: string;
    is_active: boolean;
  } | null,
  currentOperatorAssigned: true,
  ownedCycleId: null as string | null,
  client: null,
  cprof: null,
  notes: [],
  reports: [],
  customerInfo: [],
  availableOps: [] as { id: string; full_name: string; availability_status: string }[],
  concurrencyMode: "open",
  lock: null,
});
let details = routeData();
let rows: Row[];
let live: ((event: { eventType: string; new: Row }) => void) | undefined;
let status: ((value: string) => void) | undefined;
let subscribeDetails: (() => void) | undefined;
let requests: { ascending: boolean; filter: string | null }[];
const queryClient = { invalidateQueries: io.invalidateQueries, setQueryData: io.setQueryData };

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: object) => ({
    ...options,
    useParams: () => ({ conversationId: cid }),
  }),
  Link: ({ children }: { children: ReactNode }) => <>{children}</>,
  useNavigate: () => vi.fn(),
}));
vi.mock("@tanstack/react-query", async () => {
  const { useSyncExternalStore } = await import("react");
  return {
    useQuery: () => ({
      data: useSyncExternalStore(
        (cb) => {
          subscribeDetails = cb;
          return () => {
            subscribeDetails = undefined;
          };
        },
        () => details,
      ),
      isLoading: false,
    }),
    useQueryClient: () => queryClient,
  };
});
vi.mock("@/integrations/supabase/client", () => ({
  supabase: { from: io.from, rpc: io.rpc, channel: io.channel, removeChannel: vi.fn() },
}));
vi.mock("@/lib/auth", () => ({ useAuth: () => ({ user }) }));
vi.mock("@/lib/activeConversation", () => ({ useActiveConversation: vi.fn() }));
vi.mock("@/components/admin/AdminLayout", () => ({ StatusBadge: () => null }));
vi.mock("@/components/common/ChatAvatar", () => ({ ChatAvatar: () => null }));
vi.mock("@/hooks/useMessageAttachmentAccessMap", () => ({
  useMessageAttachmentAccessMap: () => ({}),
}));
vi.mock("@/components/chat/StickerPicker", () => ({
  StickerPicker: ({ open, expectedCycleId }: { open: boolean; expectedCycleId: string }) =>
    open ? <output>sticker cycle {expectedCycleId}</output> : null,
}));
vi.mock("@/components/operator/OperatorMediaPicker", () => ({
  OperatorMediaPicker: ({ open, expectedCycleId }: { open: boolean; expectedCycleId: string }) =>
    open ? <output>media cycle {expectedCycleId}</output> : null,
}));
vi.mock("sonner", () => ({ toast: { error: io.error, success: vi.fn() } }));
import { Route } from "@/routes/admin.conversations.$conversationId";
const Page = (Route as unknown as { component: () => ReactNode }).component;

beforeEach(() => {
  vi.clearAllMocks();
  details = routeData();
  rows = [];
  requests = [];
  status = live = undefined;
  io.roleLookup.mockResolvedValue({ data: [] });
  Object.defineProperty(HTMLElement.prototype, "scrollTo", { configurable: true, value: vi.fn() });
  io.rpc.mockImplementation(async () => ({ data: null, error: null }));
  io.setQueryData.mockImplementation((_key, update) => {
    details = update(details);
    subscribeDetails?.();
  });
  io.channel.mockImplementation(() => {
    let messageChannel = false;
    const channel = {
      on(_kind: string, config: { table: string }, handler: typeof live) {
        if (config.table === "messages") {
          live = handler;
          messageChannel = true;
        }
        return channel;
      },
      subscribe(handler: typeof status) {
        if (messageChannel) status = handler;
        return channel;
      },
    };
    return channel;
  });
  io.from.mockImplementation((table: string) => {
    let ascending = false;
    let filter: string | null = null;
    let afterSequence: number | undefined;
    const query = {
      select: () => query,
      eq: () => query,
      in: () => query,
      order(_column: string, opts: { ascending: boolean }) {
        ascending = opts.ascending;
        return query;
      },
      gt(column: string, value: number) {
        if (column !== "handling_sequence") throw new Error("unexpected replay cursor " + column);
        filter = `${column}.gt.${value}`;
        afterSequence = value;
        return query;
      },
      limit(size: number) {
        requests.push({ ascending, filter });
        const ordered = [...rows].sort((a, b) =>
          afterSequence === undefined
            ? a.created_at.localeCompare(b.created_at) || a.id.localeCompare(b.id)
            : a.handling_sequence - b.handling_sequence,
        );
        const page = ordered.filter(
          (row) => afterSequence === undefined || row.handling_sequence > afterSequence,
        );
        return Promise.resolve({
          data: (ascending ? page : page.reverse()).slice(0, size),
          error: null,
        });
      },
      then(done: (value: { data: unknown[] }) => unknown) {
        return (table === "user_roles" ? io.roleLookup() : Promise.resolve({ data: [] })).then(
          done,
        );
      },
    };
    return query;
  });
});

it("retains the live insert while the opening snapshot's role lookup is pending", async () => {
  let resolveRole!: (value: { data: unknown[] }) => void;
  io.roleLookup.mockImplementation(
    () =>
      new Promise((resolve) => {
        resolveRole = resolve;
      }),
  );
  rows = [message(1, "2026-11-20T12:00:00.123100Z", { operators: { user_id: "previous-actor" } })];
  render(<Page />);
  await waitFor(() => expect(io.roleLookup).toHaveBeenCalled());
  const second = message(2, "2026-11-20T12:00:00.123900Z");
  await act(async () => {
    live?.({ eventType: "INSERT", new: second });
  });
  expect(await screen.findByText(second.content)).toBeVisible();
  await act(async () => resolveRole({ data: [] }));
  expect(screen.getAllByText(second.content)).toHaveLength(1);
  expect(screen.getByText(rows[0].content)).toBeVisible();
});

it("fills the complete reconnect gap across pages, deduplicates a live insert and preserves microsecond order", async () => {
  const timestamp = (n: number) => `2026-11-20T12:00:00.${String(123100 + n).padStart(6, "0")}Z`;
  rows = [message(0, timestamp(0))];
  render(<Page />);
  await screen.findByText("chat row 0");
  await act(async () => {
    status?.("SUBSCRIBED");
  });
  await act(async () => {
    status?.("CHANNEL_ERROR");
  });
  for (let n = 1; n <= 53; n++) rows.push(message(n, timestamp(n)));
  rows[2].created_at = "2026-11-20T11:59:59.999999Z";
  await act(async () => {
    live?.({ eventType: "INSERT", new: rows[53] });
    status?.("SUBSCRIBED");
  });
  await waitFor(() => expect(screen.getAllByText(/^chat row \d+$/)).toHaveLength(54));
  expect(screen.getAllByText(/^chat row \d+$/).map((el) => el.textContent)).toEqual(
    [rows[2], ...rows.filter((_, n) => n !== 2)].map((m) => m.content),
  );
  expect(requests.filter((r) => r.ascending).at(-1)?.filter).toContain(
    `handling_sequence.gt.${rows[50].handling_sequence}`,
  );
  const reverse = sortMessagesAsc([rows[51], rows[50]]);
  expect(getOldestMessageCursor(reverse)).toEqual({
    created_at: rows[50].created_at,
    id: rows[50].id,
  });
});

it("lets an admin without a worker profile take over from another worker and binds sends to the receipt", async () => {
  details = {
    ...details,
    currentOperator: null,
    currentOperatorAssigned: false,
    conv: { ...details.conv, assigned_operator_id: "previous-worker", inactivity_expires_at: null },
  };
  io.rpc.mockImplementation(async (name: string) => {
    if (name === "admin_take_conversation")
      return {
        data: {
          conversation_id: cid,
          operator_id: op,
          operator_name: "Admin",
          cycle_id: cycle,
          inactivity_expires_at: null,
          late_claim_expires_at: new Date(Date.now() + 180_000).toISOString(),
        },
        error: null,
      };
    if (name === "send_operator_message")
      return {
        data: {
          cycle_id: cycle,
          message: {
            ...message(1, "2026-11-20T12:00:00Z"),
            content: "שלום",
            sender_type: "operator",
          },
        },
        error: null,
      };
    return { data: null, error: null };
  });
  render(<Page />);
  expect(screen.getByRole("button", { name: "שליחת הודעה" })).toBeDisabled();
  expect(screen.getByPlaceholderText("לדוגמה: העברה לפי החלטת מנהל")).toHaveValue("");
  expect(screen.getByRole("button", { name: "בחירת מדיה" })).toBeDisabled();
  const takeover = screen.getByRole("button", { name: "לקיחת טיפול" });
  expect(takeover).toBeEnabled();
  fireEvent.click(takeover);
  await waitFor(() =>
    expect(io.rpc).toHaveBeenCalledWith("admin_take_conversation", {
      _conversation_id: cid,
    }),
  );
  fireEvent.change(screen.getByPlaceholderText("כתוב בשם דמות..."), { target: { value: "שלום" } });
  fireEvent.click(screen.getByRole("button", { name: "שליחת הודעה" }));
  await waitFor(() =>
    expect(io.rpc).toHaveBeenCalledWith("send_operator_message", {
      _conversation_id: cid,
      _content: "שלום",
      _expected_cycle_id: cycle,
      _idempotency_key: expect.any(String),
    }),
  );
  const media = screen.getByRole("button", { name: "בחירת מדיה" });
  expect(media).toBeEnabled();
  fireEvent.click(media);
  expect(screen.getByText(`media cycle ${cycle}`)).toBeVisible();
  expect(screen.getByRole("button", { name: "בחירת סטיקר" })).toBeDisabled();
  await act(async () => {
    details = { ...details, ownedCycleId: null };
    subscribeDetails?.();
  });
  expect(screen.getByRole("button", { name: "שליחת הודעה" })).toBeDisabled();
  expect(screen.getByRole("button", { name: "בחירת מדיה" })).toBeDisabled();
  expect(screen.queryByText(`media cycle ${cycle}`)).toBeNull();
  expect(screen.queryByText(`sticker cycle ${cycle}`)).toBeNull();
});

it("keeps sending disabled if the server refuses takeover by an unassigned admin", async () => {
  details = { ...details, currentOperatorAssigned: false };
  io.rpc.mockImplementation(async (name: string) => ({
    data: null,
    error: name === "admin_take_conversation" ? { message: "admin_required" } : null,
  }));
  render(<Page />);
  fireEvent.click(screen.getByRole("button", { name: "לקיחת טיפול" }));
  await waitFor(() =>
    expect(io.error).toHaveBeenCalledWith(expect.stringContaining("admin_required")),
  );
  expect(screen.getByRole("button", { name: "שליחת הודעה" })).toBeDisabled();
  expect(io.setQueryData).not.toHaveBeenCalled();
});

it("does not take a closed conversation", () => {
  details = { ...details, conv: { ...details.conv, status: "closed" } };
  render(<Page />);
  expect(screen.getByRole("button", { name: "לקיחת טיפול" })).toBeDisabled();
  expect(io.rpc.mock.calls.some(([name]) => name === "admin_take_conversation")).toBe(false);
});

it("keeps the existing media controls for a currently assigned admin", () => {
  details = {
    ...details,
    conv: { ...details.conv, assigned_operator_id: op },
    ownedCycleId: cycle,
    availableOps: [{ id: op, full_name: "Admin", availability_status: "available" }],
  };
  render(<Page />);
  fireEvent.click(screen.getByRole("button", { name: "בחירת מדיה" }));
  fireEvent.click(screen.getByRole("button", { name: "בחירת סטיקר" }));
  expect(screen.getByText(`media cycle ${cycle}`)).toBeVisible();
  expect(screen.getByText(`sticker cycle ${cycle}`)).toBeVisible();
});
