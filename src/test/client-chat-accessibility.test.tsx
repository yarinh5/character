import type { ComponentType } from "react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { toast } from "sonner";

const io = vi.hoisted(() => ({
  navigate: vi.fn(),
  send: vi.fn(),
  hide: vi.fn(),
  report: vi.fn(),
  legacyReport: vi.fn(),
  executedRead: vi.fn(),
  tableRead: vi.fn(),
  wallet: vi.fn(),
}));
const realtime = vi.hoisted(() => ({
  messages: [] as unknown[],
  pendingMessages: null as null | Promise<{ data: unknown[]; error: { message: string } | null }>,
  message: null as null | ((payload: { eventType: string; new: unknown }) => void),
  status: null as null | ((status: string) => void),
  signal: null as null | ((event: string, payload: { id: string; content?: string }) => void),
  subscribe: vi.fn(),
}));

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: unknown) => ({
    ...(options as object),
    useParams: () => ({ conversationId: "conversation-a" }),
  }),
  useNavigate: () => io.navigate,
}));
vi.mock("@/lib/auth", () => ({
  useAuth: () => ({ user: { id: "client-a", email: "client@example.test" } }),
}));
vi.mock("@/lib/activeConversation", () => ({ useActiveConversation: vi.fn() }));
vi.mock("@/lib/conversationPresence", () => ({
  useConversationPresence: () => ({
    typingUsers: [],
    startTyping: vi.fn(),
    stopTyping: vi.fn(),
  }),
}));
vi.mock("@/lib/readStates", async (load) => ({
  ...(await load<typeof import("@/lib/readStates")>()),
  fetchReadSummary: vi.fn().mockResolvedValue(null),
}));
vi.mock("@/lib/analyticsEvents", () => ({ trackAnalyticsEvent: vi.fn() }));
vi.mock("@/lib/characterAvailability", () => ({
  fetchCharacterLiveAvailability: vi
    .fn()
    .mockResolvedValue(new Map([["character-a", "available"]])),
}));
vi.mock("@/hooks/useMessageAttachmentAccessMap", () => ({
  useMessageAttachmentAccessMap: () => ({
    accessByAttachmentId: {},
    getAccessStatus: () => "error",
    refreshAttachment: vi.fn(),
  }),
}));
vi.mock("@/components/common/ChatAvatar", () => ({ ChatAvatar: () => null }));
vi.mock("@/components/chat/MessageAttachment", () => ({ MessageAttachment: () => null }));
vi.mock("@/components/chat/ClientMediaUploadButton", () => ({
  ClientMediaUploadButton: () => null,
}));
vi.mock("@/components/chat/MessageSticker", () => ({
  MessageSticker: () => null,
  StickerHydrationPlaceholder: () => null,
}));
vi.mock("@/components/chat/StickerPicker", () => ({
  StickerPicker: ({ open, onSent }: { open: boolean; onSent: (result: unknown) => void }) =>
    open ? (
      <button
        onClick={() =>
          onSent({
            already_sent: true,
            balance: 30,
            message: {
              id: "paid-gift",
              conversation_id: "conversation-a",
              sender_id: "client-a",
              sender_type: "client",
              content: "[sticker]",
              is_read: false,
              created_at: "2026-11-27T10:00:00.000Z",
            },
          })
        }
      >
        Replay gift
      </button>
    ) : null,
}));
vi.mock("@/components/ui/tooltip", () => ({
  Tooltip: ({ children }: { children: React.ReactNode }) => <>{children}</>,
  TooltipTrigger: ({ children }: { children: React.ReactNode }) => <>{children}</>,
  TooltipContent: () => null,
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
vi.mock("@/integrations/supabase/client", () => {
  const channel = {
    on: vi.fn((type: string, _filter: unknown, callback: (...args: unknown[]) => void) => {
      if (type === "broadcast") {
        const event = (_filter as { event: string }).event;
        const prev = realtime.signal;
        realtime.signal = (key, payload) => {
          if (key === event) callback({ payload });
          else prev?.(key, payload);
        };
        // Publish just the hint after the fixture's database row is visible.
        realtime.message = ({ eventType, new: value }) => {
          const row = value as { id: string; handling_sequence?: number };
          const rows = realtime.messages as (typeof row)[];
          const index = rows.findIndex((item) => item.id === row.id);
          if (index < 0) rows.push({ handling_sequence: rows.length + 1, ...row });
          else rows[index] = { ...rows[index], ...row };
          realtime.signal?.(eventType, { id: row.id });
        };
      }
      return channel;
    }),
    subscribe: vi.fn((callback?: (status: string) => void) => {
      realtime.status = callback ?? null;
      return channel;
    }),
  };

  function from(table: string) {
    io.tableRead(table);
    if (table === "conversations") {
      return {
        select: () => ({
          eq: () => ({
            maybeSingle: () =>
              Promise.resolve({
                data: {
                  id: "conversation-a",
                  client_id: "client-a",
                  status: "open",
                  client_hidden_at: null,
                  characters: {
                    id: "character-a",
                    name: "דמות QA",
                    avatar_url: null,
                    availability_status: "available",
                  },
                },
                error: null,
              }),
          }),
        }),
      };
    }
    if (table === "messages") {
      let afterSequence: number | undefined;
      let ascending = false;
      const query = {
        eq: () => query,
        in: (_column: string, ids: string[]) =>
          Promise.resolve({
            data: (realtime.messages as { id: string; is_read: boolean }[])
              .filter((row) => ids.includes(row.id))
              .map(({ id, is_read }) => ({ id, is_read })),
            error: null,
          }),
        gt: (column: string, watermark: number) => {
          if (column !== "handling_sequence") throw new Error("unexpected replay cursor");
          afterSequence = watermark;
          return query;
        },
        order: (_column: string, opts?: { ascending: boolean }) => {
          ascending = opts?.ascending !== false;
          return query;
        },
        limit: (size: number) => {
          const rows = realtime.messages as {
            created_at: string;
            id: string;
            handling_sequence: number;
          }[];
          const sorted = [...rows]
            .filter((row) => afterSequence === undefined || row.handling_sequence > afterSequence)
            .sort(
              (a, b) =>
                (afterSequence !== undefined
                  ? a.handling_sequence - b.handling_sequence
                  : a.created_at.localeCompare(b.created_at) || a.id.localeCompare(b.id)) *
                (ascending ? 1 : -1),
            );
          return (
            (afterSequence === undefined ? realtime.pendingMessages : null) ??
            Promise.resolve({ data: sorted.slice(0, size), error: null })
          );
        },
      };
      return { select: () => query };
    }
    if (table === "message_attachments" || table === "message_stickers") {
      const result = { data: [], error: null };
      const query = {
        eq: () => query,
        order: () => Promise.resolve(result),
        then: (resolve: (value: typeof result) => unknown) => Promise.resolve(result).then(resolve),
      };
      return { select: () => query };
    }
    if (table === "credit_wallets") {
      return { select: () => ({ maybeSingle: io.wallet }) };
    }
    if (table === "profiles") {
      return {
        select: () => ({
          eq: () => ({
            maybeSingle: () =>
              Promise.resolve({ data: { display_name: "לקוח QA", avatar_url: null } }),
          }),
        }),
      };
    }
    if (table === "reports") return { insert: io.legacyReport };
    throw new Error(`Unexpected Supabase table read: ${table}`);
  }

  return {
    supabase: {
      from,
      rpc: vi.fn((name: string, args: unknown) => {
        if (name === "send_client_message") return io.send(args);
        if (name === "hide_conversation_for_client") return io.hide(args);
        if (name === "submit_client_conversation_report") return io.report(args);
        if (name === "mark_conversation_read")
          return {
            then(resolve: (value: unknown) => unknown) {
              io.executedRead(args);
              return Promise.resolve({ data: null, error: null }).then(resolve);
            },
          };
        return Promise.resolve({ data: null, error: null });
      }),
      channel: (name: string, config: unknown) => {
        realtime.subscribe(name, config);
        return channel;
      },
      removeChannel: vi.fn(),
    },
  };
});

import { Route } from "@/routes/app.chat.$conversationId";
import { supabase } from "@/integrations/supabase/client";
import { fetchReadSummary } from "@/lib/readStates";

const Page = (Route as unknown as { component: ComponentType }).component;

beforeEach(() => {
  io.send.mockReset();
  io.wallet.mockReset().mockResolvedValue({ data: { balance: 30 }, error: null });
  io.executedRead.mockClear();
  io.hide.mockReset().mockResolvedValue({ data: null, error: null, status: 204 });
  io.report.mockReset();
  io.legacyReport.mockReset().mockResolvedValue({
    data: null,
    error: { message: "connection lost" },
    status: 0,
  });
  io.navigate.mockClear();
  vi.mocked(fetchReadSummary).mockReset().mockResolvedValue(null);
  vi.mocked(toast.error).mockClear();
  Object.defineProperty(HTMLElement.prototype, "scrollTo", { configurable: true, value: vi.fn() });
  realtime.messages = [];
  realtime.pendingMessages = null;
  realtime.message = null;
  realtime.status = null;
  realtime.signal = null;
});

function renderChat(strict = false) {
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry: false, gcTime: Infinity } },
  });
  return render(
    <QueryClientProvider client={queryClient}>
      <Page />
    </QueryClientProvider>,
    { reactStrictMode: strict },
  );
}

describe("client chat accessibility regressions", () => {
  it("rechecks an empty ordered page once when a private insert precedes row visibility", async () => {
    renderChat();
    await screen.findByRole("textbox", { name: "הודעה" });
    const row = {
      id: "early",
      handling_sequence: 1,
      conversation_id: "conversation-a",
      sender_type: "operator",
      content: "visible after first read",
      is_read: false,
      created_at: "2026-11-27T10:00:00.000Z",
    };
    await act(async () => {
      realtime.signal?.("INSERT", { id: row.id });
    });
    expect(screen.queryByText(row.content)).not.toBeInTheDocument();
    realtime.messages = [row];
    await screen.findByText(row.content);
    expect(screen.getAllByText(row.content)).toHaveLength(1);
    await waitFor(() => expect(io.executedRead).toHaveBeenCalledTimes(1));
  });

  it("never renders a signal body and recovers ordered rows on reconnect or duplicate hints", async () => {
    renderChat();
    await screen.findByRole("textbox", { name: "הודעה" });
    expect(realtime.subscribe).toHaveBeenCalledWith("client-chat:client-a:conversation-a", {
      config: { private: true },
    });
    act(() => realtime.signal?.("INSERT", { id: "unknown", content: "untrusted body" }));
    const row = {
      id: "verified",
      handling_sequence: 1,
      conversation_id: "conversation-a",
      sender_type: "operator",
      content: "verified text",
      is_read: false,
      created_at: "2026-11-27T10:00:00.000Z",
    };
    realtime.messages = [row];
    act(() => {
      realtime.signal?.("INSERT", { id: row.id });
      realtime.signal?.("INSERT", { id: row.id });
      window.dispatchEvent(new Event("online"));
    });
    await screen.findByText(row.content);
    expect(screen.queryByText("untrusted body")).not.toBeInTheDocument();
    expect(screen.getAllByText(row.content)).toHaveLength(1);
    await waitFor(() => expect(io.executedRead).toHaveBeenCalledTimes(1));
  });

  it("bounds read-summary refreshes during a receipt burst without losing a later update", async () => {
    const row = {
      id: "receipt-burst",
      handling_sequence: 1,
      conversation_id: "conversation-a",
      sender_type: "client",
      sender_id: "client-a",
      content: "Sent text",
      created_at: "2026-11-27T10:00:00.000Z",
      is_read: false,
    };
    realtime.messages = [row];
    renderChat();
    await screen.findByText("Sent text");
    await waitFor(() => expect(fetchReadSummary).toHaveBeenCalled());
    vi.mocked(fetchReadSummary).mockClear();

    act(() => {
      for (let i = 0; i < 12; i += 1) {
        realtime.message?.({ eventType: "UPDATE", new: { ...row, is_read: true } });
      }
    });
    expect(await screen.findByText("נראה")).toBeInTheDocument();
    await waitFor(() => expect(fetchReadSummary).toHaveBeenCalledTimes(1));

    act(() => realtime.message?.({ eventType: "UPDATE", new: { ...row, is_read: false } }));
    expect(await screen.findByText("נשלח")).toBeInTheDocument();
    await waitFor(() => expect(fetchReadSummary).toHaveBeenCalledTimes(2));
  });

  it("re-reads the summary when an event arrives during an in-flight refresh", async () => {
    let finishFirst!: (summary: Awaited<ReturnType<typeof fetchReadSummary>>) => void;
    const newestSummary = {
      client_last_read_at: null,
      operator_last_read_at: "2026-11-27T10:05:00.000Z",
      client_has_seen_latest_operator_message: false,
      operator_has_seen_latest_client_message: true,
    };
    vi.mocked(fetchReadSummary).mockImplementationOnce(
      () => new Promise((resolve) => (finishFirst = resolve)),
    );
    vi.mocked(fetchReadSummary).mockResolvedValueOnce(newestSummary);
    renderChat();
    await screen.findByRole("textbox", { name: "הודעה" });
    const row = {
      id: "delayed-receipt",
      conversation_id: "conversation-a",
      sender_type: "client",
      content: "Sent text",
      is_read: false,
    };

    act(() => realtime.message?.({ eventType: "UPDATE", new: row }));
    await waitFor(() => expect(fetchReadSummary).toHaveBeenCalledTimes(1));
    act(() => realtime.message?.({ eventType: "UPDATE", new: { ...row, is_read: true } }));
    await waitFor(() => expect(fetchReadSummary).toHaveBeenCalledTimes(2));
    const newestReceipt = await screen.findByText(/נראה לאחרונה/);
    const newestText = newestReceipt.textContent;

    await act(async () =>
      finishFirst({ ...newestSummary, operator_last_read_at: "2026-11-27T10:00:00.000Z" }),
    );
    expect(screen.getByText(/נראה לאחרונה/).textContent).toBe(newestText);
  });

  it.each(["price_changed", "client_update_required", "planned_maintenance"])(
    "displays the agreed amount and never submits again on remount after %s",
    async (message) => {
      io.send.mockResolvedValue({ data: null, error: { message } });
      const view = renderChat();
      const draft = await screen.findByRole("textbox", { name: "הודעה" });
      expect(screen.getByText(/קרדיטים לשליחה/)).toHaveTextContent("10 קרדיטים לשליחה");
      fireEvent.change(draft, { target: { value: "confirm price" } });
      fireEvent.click(screen.getByRole("button", { name: "שליחת הודעה" }));
      await waitFor(() =>
        expect(toast.error).toHaveBeenCalledWith(expect.stringContaining("לרענן")),
      );
      expect(io.send.mock.calls[0][0]._accepted_price_credits).toBe(10);
      view.unmount();
      renderChat();
      await screen.findByRole("textbox", { name: "הודעה" });
      expect(io.send).toHaveBeenCalledTimes(1);
    },
  );

  it("submits a message with a v4 idempotency key when the browser lacks randomUUID", async () => {
    vi.stubGlobal("crypto", { getRandomValues: crypto.getRandomValues.bind(crypto) });
    try {
      io.send.mockResolvedValue({ data: null, error: { message: "synthetic send failure" } });
      renderChat();
      const draft = await screen.findByRole("textbox", { name: "הודעה" });
      fireEvent.change(draft, { target: { value: "Synthetic LAN message" } });
      const send = screen.getByRole("button", { name: "שליחת הודעה" });
      fireEvent.click(send);
      await waitFor(() => expect(io.send).toHaveBeenCalledTimes(1));
      const first = io.send.mock.calls[0][0];
      expect(first._idempotency_key).toMatch(
        /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
      );
      await waitFor(() => expect(send).toBeEnabled());
      fireEvent.click(send);
      await waitFor(() => expect(io.send).toHaveBeenCalledTimes(2));
      expect(io.send.mock.calls[1][0]._idempotency_key).toBe(first._idempotency_key);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it("starts just one initial read per table per visit, including StrictMode effect replay", async () => {
    io.tableRead.mockClear();
    for (const visits of [1, 2]) {
      const view = renderChat(true);
      expect(await screen.findByRole("textbox", { name: "הודעה" })).toBeEnabled();
      for (const table of ["conversations", "messages", "profiles", "credit_wallets"]) {
        expect(
          io.tableRead.mock.calls.filter(([name]) => name === table),
          table,
        ).toHaveLength(visits);
      }
      view.unmount();
    }
  });
  it.each([20, 0, null])(
    "refreshes a replayed gift from the wallet (%s), not its old receipt",
    async (balance) => {
      // A 20-credit gift from 50 committed without confirmation. A later text cost another 10.
      io.wallet
        .mockResolvedValueOnce({ data: { balance: 20 }, error: null })
        .mockResolvedValueOnce(
          balance === null
            ? { data: null, error: { message: "offline" } }
            : { data: { balance }, error: null },
        );
      const user = userEvent.setup();
      renderChat();
      expect(await screen.findByText("יתרת קרדיטים: 20")).toBeVisible();
      await user.click(screen.getByRole("button", { name: "בחירת מתנה לשליחה" }));
      await user.click(screen.getByRole("button", { name: "Replay gift" }));
      await waitFor(() => expect(io.wallet).toHaveBeenCalledTimes(2));
      if (balance === null) expect(screen.queryByText(/יתרת קרדיטים:/)).toBeNull();
      else expect(await screen.findByText(`יתרת קרדיטים: ${balance}`)).toBeVisible();
      expect(screen.queryByText("יתרת קרדיטים: 30")).toBeNull();
    },
  );

  it("shows the balance after a text message and a separate emoji-only message", async () => {
    io.wallet.mockResolvedValue({ data: { balance: 20 }, error: null });
    const emoji = String.fromCodePoint(0x1f642);
    const message = {
      id: "text-send",
      conversation_id: "conversation-a",
      sender_type: "client",
      sender_id: "client-a",
      content: "Test message",
      created_at: "2026-11-27T10:00:00.000Z",
      is_read: false,
    };
    io.send
      .mockResolvedValueOnce({ data: { message, balance: 10 }, error: null })
      .mockResolvedValueOnce({
        data: { message: { ...message, id: "emoji-send", content: emoji }, balance: 0 },
        error: null,
      });
    const user = userEvent.setup();
    renderChat();
    const draft = await screen.findByRole("textbox", { name: "הודעה" });
    const send = screen.getByRole("button", { name: "שליחת הודעה" });
    expect(await screen.findByText("יתרת קרדיטים: 20")).toBeInTheDocument();
    fireEvent.change(draft, { target: { value: message.content } });
    await user.click(send);
    expect(await screen.findByText("יתרת קרדיטים: 10")).toBeInTheDocument();
    fireEvent.change(draft, { target: { value: emoji } });
    await user.click(send);
    expect(await screen.findByText("יתרת קרדיטים: 0")).toBeInTheDocument();
    expect(screen.getAllByText(emoji)).toHaveLength(1);
    const [first, second] = io.send.mock.calls.map(([args]) => args);
    expect(io.send).toHaveBeenCalledTimes(2);
    expect(second).toEqual({
      _conversation_id: "conversation-a",
      _content: emoji,
      _accepted_price_credits: 10,
      _idempotency_key: expect.any(String),
    });
    expect(second._idempotency_key).not.toBe(first._idempotency_key);
  });

  it("retries an unconfirmed text send with the same key and merges its Realtime receipt once", async () => {
    const pick = {
      id: "stored-text-message",
      conversation_id: "conversation-a",
      sender_type: "client",
      sender_id: "client-a",
      content: "A synthetic retry",
      created_at: "2026-11-27T10:00:00.000Z",
      is_read: false,
    };
    io.send
      .mockResolvedValueOnce({ data: null, error: { message: "connection reset" } })
      .mockResolvedValue({ data: { message: pick, balance: 20 }, error: null });
    const user = userEvent.setup();
    renderChat();
    const draft = await screen.findByRole("textbox", { name: "הודעה" });
    await user.type(draft, pick.content);
    await user.keyboard("{Enter}");
    await waitFor(() => expect(toast.error).toHaveBeenCalledTimes(1));
    expect(draft).toHaveValue(pick.content);
    const first = io.send.mock.calls[0][0];
    expect(first).toEqual({
      _conversation_id: "conversation-a",
      _content: pick.content,
      _accepted_price_credits: 10,
      _idempotency_key: expect.any(String),
    });
    act(() => realtime.message?.({ eventType: "INSERT", new: pick }));
    await user.click(screen.getByRole("button", { name: "שליחת הודעה" }));
    await waitFor(() => expect(draft).toHaveValue(""));
    expect(io.send.mock.calls[1][0]).toEqual(first);
    expect(screen.getAllByText(pick.content)).toHaveLength(1);
    expect(screen.getByText("יתרת קרדיטים: 20")).toBeInTheDocument();
  });

  it("treats identical wording as a new message after the client starts a different draft", async () => {
    const firstMessage = {
      id: "first-message",
      conversation_id: "conversation-a",
      sender_type: "client",
      sender_id: "client-a",
      content: "Same words",
      created_at: "2026-11-27T10:00:00.000Z",
      is_read: false,
    };
    io.send
      .mockResolvedValueOnce({ data: null, error: { message: "connection reset" } })
      .mockResolvedValueOnce({
        data: {
          message: { ...firstMessage, id: "other-message", content: "Different draft" },
          balance: 20,
        },
        error: null,
      })
      .mockImplementationOnce(async ({ _idempotency_key }: { _idempotency_key: string }) => ({
        data: { message: { ...firstMessage, id: _idempotency_key }, balance: 10 },
        error: null,
      }));
    const user = userEvent.setup();
    renderChat();
    const draft = await screen.findByRole("textbox", { name: "הודעה" });
    await user.type(draft, firstMessage.content);
    await user.keyboard("{Enter}");
    await waitFor(() => expect(toast.error).toHaveBeenCalledTimes(1));
    act(() => realtime.message?.({ eventType: "INSERT", new: firstMessage }));
    await user.clear(draft);
    await user.type(draft, "Different draft");
    await user.keyboard("{Enter}");
    await waitFor(() => expect(draft).toHaveValue(""));
    await user.type(draft, firstMessage.content);
    await user.keyboard("{Enter}");
    await waitFor(() => expect(draft).toHaveValue(""));
    expect(io.send.mock.calls[2][0]._idempotency_key).not.toBe(
      io.send.mock.calls[0][0]._idempotency_key,
    );
  });

  it("keeps a realtime message when the initial query returns an older snapshot", async () => {
    let resolveMessages!: (result: { data: unknown[]; error: null }) => void;
    realtime.pendingMessages = new Promise((resolve) => {
      resolveMessages = resolve;
    });
    renderChat();
    await waitFor(() => expect(realtime.message).not.toBeNull());
    const message = {
      id: "message-before-initial-load",
      conversation_id: "conversation-a",
      sender_type: "client",
      sender_id: "client-a",
      content: "Message before initial load",
      created_at: "2026-11-27T10:00:00.000Z",
      is_read: false,
    };
    act(() => realtime.message?.({ eventType: "INSERT", new: message }));
    await act(async () => resolveMessages({ data: [], error: null }));
    expect(await screen.findByText("Message before initial load")).toBeInTheDocument();
  });

  it("reconciles a message missed before the private channel became ready", async () => {
    renderChat();
    await screen.findByRole("textbox", { name: "הודעה" });
    realtime.messages = [
      {
        id: "message-catch-up",
        handling_sequence: 1,
        conversation_id: "conversation-a",
        sender_type: "operator",
        sender_id: "operator-a",
        content: "Catch-up message",
        created_at: "2026-11-27T10:00:00.000Z",
        is_read: false,
        message_attachments: [],
        message_stickers: null,
      },
    ];

    expect(screen.queryByText("Catch-up message")).not.toBeInTheDocument();
    act(() => {
      realtime.status?.("SUBSCRIBED");
    });
    expect(await screen.findByText("Catch-up message")).toBeInTheDocument();
  });

  it("replays every missed row after the confirmed checkpoint, even when the newest INSERT arrived first", async () => {
    const rows = Array.from({ length: 124 }, (_, index) => ({
      id: String(index).padStart(3, "0"),
      handling_sequence: index + 1,
      conversation_id: "conversation-a",
      sender_type: "operator",
      sender_id: "operator-a",
      content: `Replay row ${index}`,
      created_at: `2026-11-27T10:00:00.${String(Math.floor(index / 2)).padStart(6, "0")}Z`,
      is_read: true,
      message_attachments: [],
      message_stickers: null,
    }));
    rows[76].created_at = "2026-11-27T09:59:59.999999Z";
    realtime.messages = [rows[0]];
    renderChat();
    await screen.findByText("Replay row 0");
    realtime.messages = rows;
    act(() => {
      realtime.message?.({ eventType: "INSERT", new: rows[123] });
      realtime.status?.("SUBSCRIBED");
    });
    await waitFor(() => expect(screen.getAllByText(/^Replay row /)).toHaveLength(124));
    expect(screen.getAllByText(/^Replay row /).map((node) => node.textContent)).toEqual(
      [rows[76], ...rows.filter((_, index) => index !== 76)].map((row) => row.content),
    );
  });

  it("executes an incoming INSERT read receipt without sending another on the echoed UPDATE", async () => {
    renderChat();
    expect(io.executedRead).not.toHaveBeenCalled();
    const row = {
      id: "receipt",
      conversation_id: "conversation-a",
      sender_type: "operator",
      content: "Unread text",
      created_at: "2026-11-27T10:00:00.000Z",
      is_read: false,
    };
    act(() => realtime.message?.({ eventType: "INSERT", new: row }));
    await waitFor(() => expect(io.executedRead).toHaveBeenCalledTimes(1));
    act(() => realtime.message?.({ eventType: "UPDATE", new: { ...row, is_read: true } }));
    expect(await screen.findByText("Unread text")).toBeInTheDocument();
    expect(io.executedRead).toHaveBeenCalledTimes(1);
  });

  it("refreshes a displayed receipt after reconnect without a new message", async () => {
    const row = {
      id: "read-after-disconnect",
      handling_sequence: 1,
      conversation_id: "conversation-a",
      sender_type: "client",
      sender_id: "client-a",
      content: "Read after disconnect",
      created_at: "2026-11-27T10:00:00.000Z",
      is_read: false,
    };
    realtime.messages = [row];
    renderChat();
    await screen.findByText("Read after disconnect");
    expect(screen.getByText("נשלח")).toBeInTheDocument();

    realtime.messages = [{ ...row, is_read: true }];
    act(() => {
      realtime.status?.("SUBSCRIBED");
    });
    expect(await screen.findByText("נראה")).toBeInTheDocument();
    expect(screen.getAllByText("Read after disconnect")).toHaveLength(1);
  });

  it("does not mark messages read when their initial page fails to load", async () => {
    realtime.pendingMessages = Promise.resolve({ data: [], error: { message: "unavailable" } });
    renderChat();
    await screen.findByRole("textbox", { name: "הודעה" });
    expect(io.executedRead).not.toHaveBeenCalled();
  });

  it("keeps every icon-only chat action named after hydration", async () => {
    renderChat();

    expect(await screen.findByRole("button", { name: "חזרה לרשימת השיחות" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "דיווח על השיחה" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "הסרת השיחה מהרשימה" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "בחירת מתנה לשליחה" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "שליחת הודעה" })).toBeInTheDocument();
  });

  it("gives the message composer a stable accessible name", async () => {
    renderChat();

    expect(await screen.findByRole("textbox", { name: "הודעה" })).toBeInTheDocument();
  });

  it("associates both report fields with their visible labels", async () => {
    const user = userEvent.setup();
    renderChat();

    await user.click(await screen.findByRole("button", { name: "דיווח על השיחה" }));
    const dialog = within(await screen.findByRole("dialog"));
    expect(dialog.getByRole("textbox", { name: "סיבה" })).toEqual(dialog.getByLabelText("סיבה"));
    expect(dialog.getByRole("textbox", { name: "פירוט (אופציונלי)" })).toEqual(
      dialog.getByLabelText("פירוט (אופציונלי)"),
    );
  });

  it("retries an unconfirmed report with the same request ID after dismissing and reopening", async () => {
    io.report
      .mockResolvedValueOnce({ data: null, error: { message: "connection lost" }, status: 0 })
      .mockImplementation(async (args: { _request_id: string }) => ({
        data: args._request_id,
        error: null,
        status: 200,
      }));
    const user = userEvent.setup();
    renderChat();
    const opener = await screen.findByRole("button", { name: "דיווח על השיחה" });
    await user.click(opener);
    const dialog = within(await screen.findByRole("dialog"));
    await user.type(dialog.getByRole("textbox", { name: "סיבה" }), "דיווח לבדיקה");
    await user.type(dialog.getByRole("textbox", { name: "פירוט (אופציונלי)" }), "פרטי הבדיקה");
    await user.click(dialog.getByRole("button", { name: "שלח דיווח" }));

    await waitFor(() => expect(io.report).toHaveBeenCalledTimes(1));
    expect(io.legacyReport).not.toHaveBeenCalled();
    const first = io.report.mock.calls[0][0];
    expect(first).toEqual({
      _conversation_id: "conversation-a",
      _reason: "דיווח לבדיקה",
      _details: "פרטי הבדיקה",
      _request_id: expect.stringMatching(/^[0-9a-f-]{36}$/),
    });
    await waitFor(() =>
      expect(toast.error).toHaveBeenCalledWith(
        "לא התקבל אישור לדיווח. אפשר לנסות שוב בלי לערוך את הדיווח.",
      ),
    );
    await user.keyboard("{Escape}");
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    await user.click(opener);
    const retry = within(await screen.findByRole("dialog"));
    expect(retry.getByRole("textbox", { name: "סיבה" })).toHaveValue("דיווח לבדיקה");
    expect(retry.getByRole("textbox", { name: "פירוט (אופציונלי)" })).toHaveValue("פרטי הבדיקה");
    await user.click(retry.getByRole("button", { name: "שלח דיווח" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    expect(io.report.mock.calls).toEqual([[first], [first]]);
  });

  it("uses a new report ID after changing and restoring the draft", async () => {
    io.report.mockResolvedValue({ data: null, error: { message: "connection lost" }, status: 0 });
    const user = userEvent.setup();
    renderChat();
    await user.click(await screen.findByRole("button", { name: "דיווח על השיחה" }));
    const dialog = within(await screen.findByRole("dialog"));
    const reason = dialog.getByRole("textbox", { name: "סיבה" });
    const send = dialog.getByRole("button", { name: "שלח דיווח" });
    await user.type(reason, "דיווח לבדיקה");
    await user.click(send);
    await waitFor(() => expect(io.report).toHaveBeenCalledTimes(1));
    await user.type(reason, " נוסף");
    await user.keyboard("{Backspace}{Backspace}{Backspace}{Backspace}{Backspace}");
    expect(reason).toHaveValue("דיווח לבדיקה");
    await user.click(send);
    await waitFor(() => expect(io.report).toHaveBeenCalledTimes(2));
    expect(io.report.mock.calls[0][0]._request_id).not.toBe(io.report.mock.calls[1][0]._request_id);
  });

  it("describes hiding as reversible without promising a new conversation", async () => {
    const user = userEvent.setup();
    renderChat();

    await user.click(await screen.findByRole("button", { name: "הסרת השיחה מהרשימה" }));
    const dialog = await screen.findByRole("dialog", { name: "הסתרת שיחה מהרשימה" });
    expect(dialog).toHaveAccessibleDescription(
      "השיחה תוסתר רק מהרשימה שלך. ההסתרה לא מוחקת את ההיסטוריה. אפשר לחזור לשיחה דרך אותה דמות.",
    );
    expect(within(dialog).getByRole("button", { name: "הסתר שיחה" })).toBeEnabled();
  });

  it.each([
    [0, "לא התקבל אישור להסתרת השיחה. אפשר לבדוק ברשימת השיחות או לנסות שוב."],
    [503, "לא התקבל אישור להסתרת השיחה. אפשר לבדוק ברשימת השיחות או לנסות שוב."],
    [403, "הסתרת השיחה נכשלה"],
  ])("keeps hide options available and distinguishes the HTTP %s outcome", async (status, text) => {
    io.hide.mockResolvedValueOnce({ data: null, error: { message: "hide failed" }, status });
    const user = userEvent.setup();
    renderChat();

    await user.click(await screen.findByRole("button", { name: "הסרת השיחה מהרשימה" }));
    const dialog = await screen.findByRole("dialog", { name: "הסתרת שיחה מהרשימה" });
    const confirm = within(dialog).getByRole("button", { name: "הסתר שיחה" });
    await user.click(confirm);
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith(text));
    expect(confirm).toBeEnabled();
    expect(io.navigate).not.toHaveBeenCalled();
    expect(io.hide).toHaveBeenCalledTimes(1);
    if (status !== 0) return;

    await user.click(confirm);
    await waitFor(() => expect(io.navigate).toHaveBeenCalledWith({ to: "/app/conversations" }));
    expect(io.hide.mock.calls).toEqual([
      [{ _conversation_id: "conversation-a" }],
      [{ _conversation_id: "conversation-a" }],
    ]);
  });

  it.each([
    ["הסרת השיחה מהרשימה", "Escape"],
    ["הסרת השיחה מהרשימה", "Cancel"],
    ["דיווח על השיחה", "Escape"],
    ["דיווח על השיחה", "Cancel"],
  ])("restores focus to %s after %s without changing the chat", async (name, method) => {
    vi.clearAllMocks();
    const user = userEvent.setup();
    renderChat();

    const opener = await screen.findByRole("button", { name });
    opener.focus();
    await user.keyboard("{Enter}");
    const dialog = await screen.findByRole("dialog");
    expect(dialog).toContainElement(document.activeElement as HTMLElement);

    if (method === "Escape") {
      await user.keyboard("{Escape}");
    } else {
      const cancel = within(dialog).getByRole("button", { name: "ביטול" });
      cancel.focus();
      await user.keyboard("{Enter}");
    }

    await waitFor(() => {
      expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
      expect(opener).toHaveFocus();
    });
    expect(supabase.rpc).not.toHaveBeenCalledWith(
      "hide_conversation_for_client",
      expect.anything(),
    );
    expect(io.navigate).not.toHaveBeenCalled();
  });
});
