import type { ComponentType, ReactNode } from "react";
import { fireEvent, render, screen } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";

type ConversationRow = {
  directoryCursor?: {
    conversation_id: string;
    last_message_at: string | null;
    has_unread: boolean;
  };
  id: string;
  status: string;
  last_message_at: string | null;
  last_message_preview: string | null;
  operator_unread_count: number;
  client_id: string;
  characters: { id: string; name: string; avatar_url: string | null };
  profiles: { display_name: string; avatar_url: string | null };
  client_context?: {
    client_age: number | null;
    client_city: string | null;
    client_online?: boolean | null;
    under_other_operator: boolean;
  };
};

const query = vi.hoisted(() => ({
  data: undefined as ConversationRow[] | undefined,
  error: null as Error | null,
  isFetching: false,
  isLoading: false,
  refetch: vi.fn(async () => undefined),
}));

const rpc = vi.hoisted(() => vi.fn());
const queryClient = vi.hoisted(() => ({ invalidateQueries: vi.fn(), removeQueries: vi.fn() }));
let systemCallback: ((payload: { extension: string; status: string }) => void) | undefined;
const channel = {
  on: vi.fn((kind: string, _filter: unknown, callback: typeof systemCallback) => {
    if (kind === "system") systemCallback = callback;
    return channel;
  }),
  subscribe: vi.fn((callback?: (status: string) => void) => {
    callback?.("SUBSCRIBED");
    systemCallback?.({ extension: "postgres_changes", status: "ok" });
    return channel;
  }),
};

vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: Record<string, unknown>) => options,
  Link: ({
    children,
    params,
    to,
  }: {
    children: ReactNode;
    params?: { conversationId?: string };
    to: string;
  }) => (
    <a href={params?.conversationId ? to.replace("$conversationId", params.conversationId) : to}>
      {children}
    </a>
  ),
}));

vi.mock("@tanstack/react-query", () => ({
  useQuery: ({ queryKey }: { queryKey: unknown[] }) => {
    if (queryKey[2] === "characters") {
      return {
        data: [
          ...new Map((query.data ?? []).map((row) => [row.characters.id, row.characters])).values(),
        ],
      };
    }
    if (!query.data) return query;
    const [, , , , , status, character, search, before] = queryKey;
    const matches = query.data.filter(
      (row) =>
        (status === "all" || row.status === status) &&
        (character === "all" || row.characters.id === character) &&
        (!search ||
          row.profiles.display_name.includes(String(search)) ||
          row.client_context?.client_city?.includes(String(search)) ||
          String(row.client_context?.client_age ?? "") === search),
    );
    const start = before
      ? matches.findIndex(
          (row) => row.id === (before as { conversation_id: string }).conversation_id,
        ) + 1
      : 0;
    return {
      ...query,
      data: {
        rows: matches.slice(start, start + 50),
        next: matches.length > start + 50 ? matches[start + 49].directoryCursor : undefined,
      },
    };
  },
  useQueryClient: () => queryClient,
}));

vi.mock("@/lib/auth", () => ({ useAuth: () => ({ user: { id: "user-a" } }) }));
vi.mock("@/components/operator/OperatorLayout", () => ({
  ConversationStatusBadge: ({ status }: { status: string }) => <span>{status}</span>,
  useOperator: () => ({
    isAdmin: false,
    operator: { id: "operator-a" },
    walletBalance: 12,
  }),
}));
vi.mock("@/lib/readStates", () => ({
  fetchUnreadCounts: vi.fn(async () => new Map()),
  logSupabaseError: vi.fn(),
}));
vi.mock("@/lib/slaMonitoring", () => ({ fetchSlaRiskConversations: vi.fn(async () => []) }));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    channel: vi.fn(() => channel),
    removeChannel: vi.fn(),
    rpc,
  },
}));

import { Route as ConversationsRoute } from "@/routes/operator.conversations";

const ConversationsPage = (ConversationsRoute as unknown as { component: ComponentType }).component;

const rows: ConversationRow[] = [
  {
    id: "conversation-unread",
    status: "open",
    last_message_at: "2026-10-28T08:00:00Z",
    last_message_preview: "הודעה שלא נקראה",
    operator_unread_count: 3,
    client_id: "client-a",
    characters: { id: "character-a", name: "נועה", avatar_url: null },
    profiles: { display_name: "אייל", avatar_url: null },
    client_context: { client_age: 29, client_city: "נמל הבדיקה", under_other_operator: true },
  },
  {
    id: "conversation-newest",
    status: "waiting",
    last_message_at: "2026-10-30T09:00:00Z",
    last_message_preview: "הודעה חדשה יותר",
    operator_unread_count: 0,
    client_id: "client-b",
    characters: { id: "character-b", name: "מאיה", avatar_url: null },
    profiles: { display_name: "בר", avatar_url: null },
    client_context: { client_age: 48, client_city: "גבעת הבדיקה", under_other_operator: false },
  },
  {
    id: "conversation-closed",
    status: "closed",
    last_message_at: "2026-10-29T09:00:00Z",
    last_message_preview: "שיחה סגורה",
    operator_unread_count: 0,
    client_id: "client-c",
    characters: { id: "character-a", name: "נועה", avatar_url: null },
    profiles: { display_name: "גיל", avatar_url: null },
  },
];

function renderPage() {
  return render(<ConversationsPage />);
}

beforeEach(() => {
  query.data = rows;
  query.error = null;
  query.isFetching = false;
  query.isLoading = false;
  query.refetch.mockClear();
  rpc.mockReset();
  queryClient.invalidateQueries.mockClear();
  queryClient.removeQueries.mockClear();
  channel.on.mockClear();
  channel.subscribe.mockClear();
  systemCallback = undefined;
});

describe("ONLINE conversation list", () => {
  it("distinguishes active, expired and unknown without using the last message", () => {
    query.data = rows.map((row, i) => ({
      ...row,
      client_context: {
        client_city: null,
        client_age: null,
        under_other_operator: false,
        client_online: i === 0 ? true : i === 1 ? false : null,
      },
    }));
    renderPage();
    expect(screen.getByRole("link", { name: /אייל/ })).toHaveTextContent("פעילות לאחרונה");
    expect(screen.getByRole("link", { name: /בר/ })).toHaveTextContent("לא זוהתה פעילות");
    expect(screen.getByRole("link", { name: /גיל/ })).toHaveTextContent("נוכחות לא ידועה");
  });

  it("finds a conversation by authorized city or exact age and identifies read-only rows", () => {
    renderPage();
    const search = screen.getByRole("textbox");
    fireEvent.change(search, { target: { value: "נמל הבדיקה" } });
    const match = screen.getByRole("link", { name: /אייל/ });
    expect(match).toHaveTextContent("נמל הבדיקה");
    expect(match).toHaveTextContent("29");
    expect(match).toHaveTextContent("קריאה בלבד");
    expect(screen.queryByText("בר")).not.toBeInTheDocument();

    fireEvent.change(search, { target: { value: "48" } });
    expect(screen.getByRole("link", { name: /בר/ })).toBeInTheDocument();
    expect(screen.queryByText("אייל")).not.toBeInTheDocument();

    fireEvent.change(search, { target: { value: "4" } });
    expect(screen.getByText("לא נמצאו שיחות תואמות")).toBeInTheDocument();
  });

  it("keeps search and filters labelled with 44px minimum touch targets", () => {
    renderPage();

    expect(screen.getByRole("textbox", { name: "חיפוש שיחות לפי שם, עיר או גיל" })).toHaveClass(
      "min-h-11",
    );
    for (const name of ["הכל", "ממתינות", "פתוחות", "נענו", "סגורות", "כל הדמויות", "מאיה"]) {
      expect(screen.getByRole("button", { name })).toHaveClass("min-h-11");
    }
    expect(screen.getByRole("button", { name: "הכל" })).toHaveAttribute("aria-pressed", "true");
    expect(screen.getByRole("button", { name: "ממתינות" })).toHaveAttribute(
      "aria-pressed",
      "false",
    );
  });

  it("preserves conversation content and sorts unread before last-message activity", () => {
    renderPage();

    expect(screen.getByRole("heading", { name: "ONLINE" })).toBeInTheDocument();
    const links = screen.getAllByRole("link");
    expect(links.map((link) => link.getAttribute("href"))).toEqual([
      "/operator/chat/conversation-unread",
      "/operator/chat/conversation-newest",
      "/operator/chat/conversation-closed",
    ]);
    expect(links[0]).toHaveTextContent("אייל");
    expect(links[0]).toHaveTextContent("נועה");
    expect(links[0]).toHaveTextContent("הודעה שלא נקראה");
    expect(links[0]).toHaveTextContent("3");
    expect(screen.queryByText(/מחובר|online now/i)).not.toBeInTheDocument();
  });

  it("keeps search and status and character filters", () => {
    renderPage();

    fireEvent.change(screen.getByPlaceholderText("שם, עיר או גיל"), {
      target: { value: "בר" },
    });
    expect(screen.getByText("בר")).toBeInTheDocument();
    expect(screen.queryByText("אייל")).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "הכל" }));
    fireEvent.change(screen.getByPlaceholderText("שם, עיר או גיל"), {
      target: { value: "" },
    });
    fireEvent.click(screen.getByRole("button", { name: "סגורות" }));
    expect(screen.getByText("גיל")).toBeInTheDocument();
    expect(screen.queryByText("בר")).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "הכל" }));
    fireEvent.click(screen.getByRole("button", { name: "מאיה" }));
    expect(screen.getByText("בר")).toBeInTheDocument();
    expect(screen.queryByText("אייל")).not.toBeInTheDocument();
  });

  it("pages the bounded result and starts a new server search from the first match", () => {
    query.data = Array.from({ length: 304 }, (_, index) => ({
      ...rows[0],
      id: String(index),
      profiles: { ...rows[0].profiles, display_name: `Directory client ${index}` },
      directoryCursor: {
        conversation_id: String(index),
        last_message_at: rows[0].last_message_at,
        has_unread: true,
      },
    }));
    renderPage();
    expect(screen.getAllByRole("link")).toHaveLength(50);
    fireEvent.click(screen.getByRole("button", { name: "הבא" }));
    expect(screen.getByText("Directory client 50")).toBeInTheDocument();
    expect(screen.queryByText("Directory client 0")).not.toBeInTheDocument();
    fireEvent.change(screen.getByRole("textbox"), { target: { value: "Directory client 303" } });
    expect(screen.getAllByRole("link")).toHaveLength(1);
    expect(screen.getByText("Directory client 303")).toBeInTheDocument();
  });

  it("shows only an accessible skeleton state during initial loading", () => {
    query.data = undefined;
    query.isLoading = true;
    renderPage();

    expect(screen.getByRole("status", { name: "טוען שיחות" })).toBeInTheDocument();
    expect(screen.queryByText("אין שיחות")).not.toBeInTheDocument();
    expect(screen.queryByRole("alert")).not.toBeInTheDocument();
  });

  it("shows a generic retryable error without leaking the raw server message", () => {
    query.data = undefined;
    query.error = new Error("permission denied: internal detail");
    renderPage();

    expect(screen.getByRole("alert")).toHaveTextContent("לא ניתן לטעון את השיחות כרגע");
    expect(screen.queryByText(/permission denied/i)).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "נסה שוב" }));
    expect(query.refetch).toHaveBeenCalledTimes(1);
    expect(screen.queryByText("אין שיחות")).not.toBeInTheDocument();
  });

  it("disables duplicate retries while a retry is pending", () => {
    query.data = undefined;
    query.error = new Error("network");
    query.isFetching = true;
    renderPage();

    expect(screen.getByRole("button", { name: "מנסה שוב" })).toBeDisabled();
  });

  it("separates an empty inbox from filtered no-results and can reset local filters", () => {
    query.data = [];
    const view = renderPage();
    expect(screen.getByText("אין שיחות")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "איפוס מסננים" })).not.toBeInTheDocument();

    query.data = rows;
    view.rerender(<ConversationsPage />);
    fireEvent.change(screen.getByPlaceholderText("שם, עיר או גיל"), {
      target: { value: "לא קיים" },
    });
    expect(screen.getByText("לא נמצאו שיחות תואמות")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "איפוס מסננים" }));
    expect(screen.getByText("אייל")).toBeInTheDocument();
    expect(screen.queryByText("לא נמצאו שיחות תואמות")).not.toBeInTheDocument();
  });

  it("opens the existing chat route without invoking a claim or send RPC", () => {
    renderPage();

    const link = screen.getByRole("link", { name: /אייל/ });
    expect(link).toHaveAttribute("href", "/operator/chat/conversation-unread");
    fireEvent.click(link);
    expect(rpc).not.toHaveBeenCalled();
  });
});
