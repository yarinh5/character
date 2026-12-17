import type { ReactNode } from "react";
import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { beforeEach, expect, it, vi } from "vitest";
import { TooltipProvider } from "@/components/ui/tooltip";
import { OperatorChatPage } from "@/routes/operator.chat.$conversationId";
import { Route as AdminRoute } from "@/routes/admin.conversations.$conversationId";

const io = vi.hoisted(() => ({
  conversation: "one",
  client: "customer",
  responsibility: "mine",
  checking: false,
  readState: "allowed",
  generation: 1,
  user: { id: "staff-b" },
  operator: { id: "b", user_id: "staff-b", full_name: "B", is_active: true, deleted_at: null },
  refresh: vi.fn(),
  rpc: vi.fn(),
  info: vi.fn(),
  shared: vi.fn(),
  success: vi.fn(),
  picker: vi.fn(),
}));
const original = {
  id: "latest",
  is_shared: false,
  conversation_id: "one",
  client_id: "customer",
  content: "recorded by A",
  created_at: "2026-12-15T11:00:00Z",
  updated_at: "2026-12-15T11:00:00Z",
  version: 3,
  updated_by: null,
  operator_id: "a",
  created_by_user_id: "staff-a",
  operators: { full_name: "Author A" },
};
const sharedEntry = {
  ...original,
  id: "shared",
  conversation_id: null,
  content: "all characters",
  version: 7,
};
const entries = [
  { ...original, id: "other", conversation_id: "two", content: "another character" },
  { ...original, id: "legacy", conversation_id: null, content: "legacy" },
  original,
  { ...original, id: "older", content: "earlier detail" },
];
const conversation = () => ({
  id: io.conversation,
  client_id: io.client,
  status: "open",
  character_id: "character",
  characters: { name: "Character" },
  assigned_operator_id: "b",
  inactivity_expires_at: new Date(Date.now() + 120_000).toISOString(),
});
let onInfo: () => void;
let onShared: () => void;
let sharedSubscription: { event: string; filter: string };
let onAccessChange: () => void;
let onInfoStatus: (status: string) => void;
let subscription: { event: string; filter: string };
vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    rpc: io.rpc,
    from(table: string) {
      const query = {
        select: () => query,
        eq: () => query,
        order: () => query,
        in: () => query,
        limit: () => query,
        maybeSingle: async () => ({ data: table === "conversations" ? conversation() : {} }),
        then(resolve: (result: unknown) => void) {
          if (table === "customer_info_entries") return Promise.resolve(io.info()).then(resolve);
          return resolve({ data: table === "operators" ? [io.operator] : [] });
        },
      };
      return query;
    },
    channel() {
      let customer = false;
      const channel = {
        on(_: string, config: typeof subscription & { table: string }, cb: () => void) {
          if (config.table === "customer_info_entries") {
            customer = true;
            subscription = config;
            onInfo = cb;
          }
          if (config.table === "customer_info_shared_updates") {
            sharedSubscription = config;
            onShared = cb;
          }
          if (config.table === "user_conversation_access_versions") onAccessChange = cb;
          return channel;
        },
        subscribe(cb: (status: string) => void) {
          if (customer) onInfoStatus = cb;
          return channel;
        },
      };
      return channel;
    },
    removeChannel: vi.fn(),
  },
}));
vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: object) => ({
    ...options,
    useParams: () => ({ conversationId: io.conversation }),
  }),
  Link: ({ children }: { children: ReactNode }) => children,
  useNavigate: () => vi.fn(),
}));
vi.mock("@tanstack/react-query", () => ({
  useQueryClient: () => ({ invalidateQueries: vi.fn() }),
  useQuery: () => ({
    data: {
      conv: conversation(),
      currentOperator: io.operator,
      customerInfo: entries,
      ownedCycleId: "cycle",
      availableOps: [io.operator],
      notes: [],
      reports: [],
      concurrencyMode: "open",
    },
  }),
}));
vi.mock("@/lib/auth", () => ({ useAuth: () => ({ user: io.user }) }));
vi.mock("@/lib/activeConversation", () => ({ useActiveConversation: vi.fn() }));
vi.mock("@/lib/conversationPresence", () => ({
  useConversationPresence: () => ({ activeUsers: [], typingUsers: [] }),
}));
vi.mock("@/components/operator/OperatorLayout", () => ({
  ConversationStatusBadge: () => null,
  useOperator: () => ({ operator: io.operator, isAdmin: false }),
}));
vi.mock("@/components/admin/AdminLayout", () => ({ StatusBadge: () => null }));
vi.mock("@/components/chat/StickerPicker", () => ({ StickerPicker: () => null }));
vi.mock("@/components/operator/OperatorMediaPicker", () => ({
  OperatorMediaPicker: ({ characterId }: { characterId?: string }) => {
    io.picker(characterId);
    return null;
  },
}));
vi.mock("@/components/operator/OperatorNewQueueList", () => ({
  OperatorNewQueuePanel: () => null,
}));
vi.mock("@/hooks/useOperatorNewQueue", () => ({ useOperatorNewQueue: () => ({ items: [] }) }));
vi.mock("@/hooks/useMessageAttachmentAccessMap", () => ({
  useMessageAttachmentAccessMap: () => ({}),
}));
vi.mock("@/hooks/useConversationReadAccess", () => ({
  useConversationReadAccess: () => ({
    state: io.readState,
    generation: io.generation,
    suspend: io.refresh,
  }),
}));
vi.mock("@/hooks/useStickerSend", () => ({
  useOperatorSendOwnership: () => ({
    responsibility: io.responsibility,
    responsibilityCycleId: "cycle",
    checkingResponsibility: io.checking,
    refreshResponsibility: io.refresh,
    sendScope: { generation: 1, invalidate: io.refresh },
  }),
}));
vi.mock("sonner", () => ({ toast: { error: vi.fn(), success: io.success } }));

const Admin = (AdminRoute as unknown as { component: () => ReactNode }).component;
const operatorPage = () => (
  <TooltipProvider>
    <OperatorChatPage />
  </TooltipProvider>
);
const edit = () => screen.getByRole("button", { name: "עריכת מידע לקוח" });
const editor = () => screen.getByRole("textbox", { name: "עריכת מידע לקוח" });
const save = () => screen.getByRole("button", { name: "שמירת שינויים" });
const change = (value: string) => fireEvent.change(editor(), { target: { value } });

beforeEach(() => {
  Object.defineProperty(HTMLElement.prototype, "scrollTo", { configurable: true, value: vi.fn() });
  io.client = "customer";
  io.conversation = "one";
  io.responsibility = "mine";
  io.checking = false;
  io.readState = "allowed";
  io.generation = 1;
  io.operator.is_active = true;
  io.info.mockReset().mockReturnValue({ data: entries, error: null });
  io.shared.mockReset().mockReturnValue({ data: [], error: null });
  io.rpc
    .mockReset()
    .mockImplementation((name: string) =>
      name === "get_operator_conversation_client_profile"
        ? { maybeSingle: async () => ({ data: null }) }
        : Promise.resolve(
            name === "get_shared_customer_info" ? io.shared() : { data: null, error: null },
          ),
    );
});

it("temporarily hides a draft on recheck, restores only for the same grant and clears on revocation", async () => {
  const view = render(operatorPage());
  await screen.findByText(original.content);
  fireEvent.click(edit());
  change("private draft");
  io.readState = "checking";
  view.rerender(operatorPage());
  expect(screen.queryByDisplayValue("private draft")).not.toBeInTheDocument();
  io.readState = "allowed";
  view.rerender(operatorPage());
  await screen.findByDisplayValue("private draft");
  io.readState = "denied";
  io.generation++;
  view.rerender(operatorPage());
  io.readState = "allowed";
  view.rerender(operatorPage());
  await screen.findByText(original.content);
  expect(screen.queryByDisplayValue("private draft")).not.toBeInTheDocument();
});

it("empties both admin boxes and drafts on loss of the access channel, then reauthorizes", async () => {
  io.shared.mockReturnValue({ data: [sharedEntry], error: null });
  render(<Admin />);
  await screen.findByText(original.content);
  fireEvent.click(edit());
  change("private draft");
  act(() => onInfoStatus("CHANNEL_ERROR"));
  expect(screen.queryByDisplayValue("private draft")).not.toBeInTheDocument();
  expect(screen.queryByText(sharedEntry.content)).not.toBeInTheDocument();
  expect(screen.queryByText(original.content)).not.toBeInTheDocument();
  act(() => onInfoStatus("SUBSCRIBED"));
  await screen.findByText(sharedEntry.content);
  expect(screen.queryByDisplayValue("private draft")).not.toBeInTheDocument();
});

it.each(["operator", "admin"])(
  "%s edits only the latest same-conversation detail in place",
  async (role) => {
    render(role === "operator" ? operatorPage() : <Admin />);
    await screen.findByText(original.content);
    expect(screen.queryByText("another character")).not.toBeInTheDocument();
    expect(screen.queryByText("legacy")).not.toBeInTheDocument();
    expect(screen.getByText("earlier detail")).toBeVisible();
    fireEvent.click(edit());
    expect(editor()).toHaveValue(original.content);
    expect(editor()).toHaveAttribute("maxlength", "2000");
    change("   ");
    expect(save()).toBeDisabled();
    change("  edited by B  ");
    io.info.mockReturnValue({
      data: [
        {
          ...original,
          version: 4,
          updated_by: "staff-b",
          updated_at: "2026-12-16T11:00:00Z",
          content: "edited by B",
        },
      ],
    });
    io.rpc.mockClear().mockResolvedValueOnce({ data: "latest", error: null });
    fireEvent.click(save());
    await screen.findByText("edited by B");
    expect(io.rpc.mock.calls).toEqual([
      [
        "update_customer_info_entry",
        {
          _conversation_id: "one",
          _entry_id: "latest",
          _expected_version: 3,
          _content: "edited by B",
        },
      ],
      ["get_shared_customer_info", { _conversation_id: "one" }],
    ]);
    expect(screen.getByText(/Author A/)).toBeVisible();
    expect(screen.getByText(/נערך.*B/)).toBeVisible();
  },
);

it("keeps both the desktop card and the mobile sheet read-only after transfer", async () => {
  const view = render(operatorPage());
  await screen.findByText(original.content);
  fireEvent.click(edit());
  change("private draft");
  io.responsibility = "other";
  view.rerender(operatorPage());
  expect(screen.queryByDisplayValue("private draft")).not.toBeInTheDocument();
  expect(screen.queryByRole("button", { name: "עריכת מידע לקוח" })).toBeNull();
  fireEvent.click(screen.getByRole("button", { name: "פתיחת פרטי הלקוח והערות" }));
  const sheet = within(await screen.findByRole("dialog"));
  expect(sheet.getByText(original.content)).toBeVisible();
  expect(sheet.queryByRole("button", { name: "עריכת מידע לקוח" })).toBeNull();
  expect(sheet.queryByRole("button", { name: "שמור מידע" })).toBeNull();
});

it("never silently rebases an edit when a realtime update wins", async () => {
  render(operatorPage());
  await screen.findByText(original.content);
  expect(subscription).toMatchObject({ event: "*", filter: "conversation_id=eq.one" });
  fireEvent.click(edit());
  change("local draft");
  io.info.mockReturnValue({ data: [{ ...original, content: "changed elsewhere", version: 4 }] });
  await act(async () => onInfo());
  expect(screen.getByText("changed elsewhere")).toBeVisible();
  expect(screen.getByRole("alert")).toHaveTextContent("המידע השתנה");
  expect(editor()).toHaveValue("local draft");
  expect(save()).toBeDisabled();
  fireEvent.click(screen.getByRole("button", { name: "טעינת הגרסה העדכנית" }));
  expect(editor()).toHaveValue("changed elsewhere");
});

it("refreshes a server conflict and never applies the old draft to a new last entry", async () => {
  render(operatorPage());
  await screen.findByText(original.content);
  fireEvent.click(edit());
  change("draft for old entry");
  io.info.mockReturnValue({ data: [{ ...original, id: "new", content: "new detail" }, original] });
  io.rpc.mockResolvedValueOnce({ error: { message: "customer_info_conflict" } });
  fireEvent.click(save());
  await screen.findByText("new detail");
  expect(save()).toBeDisabled();
  expect(editor()).toHaveValue("draft for old entry");
  fireEvent.click(screen.getByRole("button", { name: "ביטול עריכה" }));
  fireEvent.click(edit());
  expect(editor()).toHaveValue("new detail");
});

it("ignores an old customer's pending save and late refresh after navigation", async () => {
  const view = render(operatorPage());
  await screen.findByText(original.content);
  fireEvent.click(edit());
  change("unsaved");
  let resolveRead!: (value: unknown) => void;
  let resolveWrite!: (value: unknown) => void;
  io.info.mockReturnValueOnce(
    new Promise((resolve) => {
      resolveRead = resolve;
    }),
  );
  await act(async () => {
    onInfo();
  });
  io.rpc.mockReturnValueOnce(
    new Promise((resolve) => {
      resolveWrite = resolve;
    }),
  );
  fireEvent.click(save());
  io.client = "next-customer";
  io.conversation = "next";
  io.info.mockReturnValue({
    data: [{ ...original, conversation_id: "next", client_id: "next-customer", content: "fresh" }],
  });
  view.rerender(operatorPage());
  expect(screen.queryByText(original.content)).not.toBeInTheDocument();
  expect(screen.queryByDisplayValue("unsaved")).not.toBeInTheDocument();
  await screen.findByText("fresh");
  fireEvent.click(edit());
  change("new draft");
  await act(async () => {
    resolveRead({ data: entries });
    resolveWrite({ data: "latest", error: null });
  });
  expect(editor()).toHaveValue("new draft");
  expect(screen.queryByText(original.content)).not.toBeInTheDocument();
  expect(io.success).not.toHaveBeenCalled();
});

it.each(["operator", "admin"])("keeps %s add separate from editing", async (role) => {
  render(role === "operator" ? operatorPage() : <Admin />);
  await screen.findByText(original.content);
  fireEvent.change(screen.getByRole("textbox", { name: "מידע לקוח חדש" }), {
    target: { value: "new addition" },
  });
  fireEvent.click(edit());
  fireEvent.click(screen.getByRole("button", { name: "ביטול עריכה" }));
  io.rpc.mockClear().mockResolvedValueOnce({ data: "id", error: null });
  await act(async () => {
    fireEvent.click(screen.getByRole("button", { name: "שמור מידע" }));
  });
  expect(io.rpc.mock.calls).toEqual([
    [
      role === "operator" ? "add_operator_customer_info" : "admin_add_customer_info_entry",
      { _conversation_id: "one", _content: "new addition" },
    ],
    ["get_shared_customer_info", { _conversation_id: "one" }],
  ]);
});

it("drops staff text and drafts when a content-free invalidation revokes access", async () => {
  render(<Admin />);
  await screen.findByText(original.content);
  fireEvent.click(edit());
  change("do not restore");
  io.info.mockReturnValue({ data: [] });
  await act(async () => {
    onAccessChange();
  });
  expect(screen.queryByDisplayValue("do not restore")).not.toBeInTheDocument();
  expect(screen.queryByText(original.content)).not.toBeInTheDocument();
  expect(screen.queryByRole("button", { name: "עריכת מידע לקוח" })).toBeNull();
});

it("does not allow an inactive admin profile to edit", async () => {
  io.operator.is_active = false;
  render(<Admin />);
  await screen.findByText(original.content);
  expect(screen.queryByRole("button", { name: "עריכת מידע לקוח" })).toBeNull();
  expect(screen.queryByRole("button", { name: "שמור מידע" })).toBeNull();
});

it("blocks saves while ownership is being checked and ignores a superseded response", async () => {
  const view = render(operatorPage());
  await screen.findByText(original.content);
  fireEvent.click(edit());
  change("pending edit");
  io.checking = true;
  view.rerender(operatorPage());
  expect(save()).toBeDisabled();
  io.checking = false;
  view.rerender(operatorPage());
  expect(editor()).toHaveValue("pending edit");
  let complete!: (value: unknown) => void;
  io.rpc.mockReturnValueOnce(
    new Promise((resolve) => {
      complete = resolve;
    }),
  );
  fireEvent.click(save());
  io.info.mockReturnValue({ data: [] });
  await act(async () => {
    onAccessChange();
  });
  await act(async () => {
    complete({ data: "latest", error: null });
  });
  expect(io.success).not.toHaveBeenCalled();
  expect(screen.queryByDisplayValue("pending edit")).not.toBeInTheDocument();
});

it.each(["operator", "admin"])(
  "passes the current character to the %s media picker",
  async (role) => {
    render(role === "operator" ? operatorPage() : <Admin />);
    await screen.findByText(original.content);
    expect(io.picker).toHaveBeenCalledWith("character");
  },
);

const sharedEdit = () => screen.getByRole("button", { name: "עריכת מידע משותף" });
const sharedSave = () => screen.getByRole("button", { name: "שמירת מידע משותף" });
const sharedInput = () => screen.getByRole("textbox", { name: /מידע משותף/ });

it.each(["operator", "admin"])(
  "%s saves a colleague's shared text without touching the scoped draft",
  async (role) => {
    io.shared.mockReturnValue({ data: [sharedEntry] });
    render(role === "operator" ? operatorPage() : <Admin />);
    await screen.findByText(sharedEntry.content);
    expect(io.rpc).toHaveBeenCalledWith("get_shared_customer_info", { _conversation_id: "one" });
    fireEvent.click(edit());
    change("scoped draft");
    fireEvent.click(sharedEdit());
    expect(sharedInput()).toHaveValue(sharedEntry.content);
    fireEvent.change(sharedInput(), { target: { value: "  new shared  " } });
    io.shared.mockReturnValue({ data: [{ ...sharedEntry, content: "new shared", version: 8 }] });
    io.rpc.mockClear().mockResolvedValueOnce({ data: sharedEntry.id, error: null });
    fireEvent.click(sharedSave());
    await screen.findByText("new shared");
    expect(io.rpc.mock.calls).toEqual([
      [
        "save_shared_customer_info",
        {
          _conversation_id: "one",
          _content: "new shared",
          _entry_id: "shared",
          _expected_version: 7,
        },
      ],
      ["get_shared_customer_info", { _conversation_id: "one" }],
    ]);
    expect(editor()).toHaveValue("scoped draft");
    expect(save()).toBeEnabled();
  },
);

it("protects the first shared save from another conversation creating the row", async () => {
  render(operatorPage());
  await screen.findByText(original.content);
  fireEvent.change(sharedInput(), { target: { value: "proposed shared" } });
  io.shared.mockReturnValue({ data: [sharedEntry] });
  io.rpc.mockResolvedValueOnce({ error: { message: "customer_info_conflict" } });
  fireEvent.click(sharedSave());
  await screen.findByText(sharedEntry.content);
  expect(io.rpc).toHaveBeenCalledWith("save_shared_customer_info", {
    _conversation_id: "one",
    _content: "proposed shared",
    _expected_version: 0,
  });
  expect(sharedInput()).toHaveValue("proposed shared");
  expect(sharedSave()).toBeDisabled();
  expect(screen.getByRole("alert")).toHaveTextContent("המידע השתנה");
  fireEvent.click(screen.getByRole("button", { name: "טעינת הגרסה העדכנית" }));
  expect(sharedInput()).toHaveValue(sharedEntry.content);
});

it("refreshes shared data without reusing a draft or scoped history in a sibling conversation", async () => {
  io.shared.mockReturnValue({ data: [sharedEntry] });
  const view = render(operatorPage());
  await screen.findByText(sharedEntry.content);
  expect(sharedSubscription).toMatchObject({ event: "*", filter: "client_id=eq.customer" });
  fireEvent.click(sharedEdit());
  fireEvent.change(sharedInput(), { target: { value: "pending shared" } });
  io.shared.mockReturnValue({ data: [{ ...sharedEntry, content: "new version", version: 8 }] });
  await act(async () => onShared());
  expect(sharedSave()).toBeDisabled();
  expect(sharedInput()).toHaveValue("pending shared");
  io.conversation = "two";
  view.rerender(operatorPage());
  await screen.findByText("another character");
  expect(screen.getByText("new version")).toBeVisible();
  expect(screen.queryByDisplayValue("pending shared")).toBeNull();
  expect(screen.queryByText(original.content)).toBeNull();
  expect(io.rpc).toHaveBeenCalledWith("get_shared_customer_info", { _conversation_id: "two" });
});

it("keeps both boxes read-only for a reader and clears both if access is lost", async () => {
  io.responsibility = "other";
  io.shared.mockReturnValue({ data: [sharedEntry] });
  render(operatorPage());
  await screen.findByText(sharedEntry.content);
  expect(screen.getByText(original.content)).toBeVisible();
  expect(screen.queryByRole("button", { name: /עריכת מידע/ })).toBeNull();
  expect(screen.queryByRole("textbox", { name: /מידע/ })).toBeNull();
  io.shared.mockReturnValue({
    data: null,
    error: { code: "42501", message: "conversation_read_forbidden" },
  });
  await act(async () => {
    onAccessChange();
  });
  expect(screen.queryByText(sharedEntry.content)).toBeNull();
  expect(screen.queryByText(original.content)).toBeNull();
});
