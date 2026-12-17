import { StrictMode, type ReactNode } from "react";
import { act, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { RequireOperator } from "@/components/operator/OperatorLayout";
import { supabase } from "@/integrations/supabase/client";

const io = vi.hoisted(() => ({
  role: "operator",
  session: { user: { id: "worker-user" } },
  signedOut: false,
  transport: vi.fn(),
  signOut: vi.fn(),
  navigate: vi.fn(),
  subscribe: vi.fn(),
  events: new Map<string, (payload: unknown) => void>(),
  joined: new Map<string, (status: string) => void>(),
  read: vi.fn(),
}));

vi.mock("@/lib/auth", () => ({
  useAuth: () => ({
    loading: false,
    session: io.signedOut ? null : io.session,
    role: io.role,
    signOut: io.signOut,
  }),
}));
vi.mock("@tanstack/react-router", () => ({
  Link: ({ children }: { children: ReactNode }) => <a>{children}</a>,
  useNavigate: () => io.navigate,
  useRouterState: () => "/operator",
}));
vi.mock("@/components/common/NotificationBell", () => ({ NotificationBell: () => null }));
vi.mock("@/components/common/ImpersonationBanner", () => ({ ImpersonationBanner: () => null }));
vi.mock("@/hooks/useOperatorNewQueue", () => ({
  useOperatorNewSlaSummary: () => ({ summary: { critical_count: 0 } }),
}));
vi.mock("@/integrations/supabase/client", async () => {
  const { PostgrestClient } = await import("@supabase/postgrest-js");
  const rest = new PostgrestClient("https://synthetic.invalid", { fetch: io.transport });
  const realtime = {
    channel(topic: string) {
      return {
        on(event: string, filter: { table?: string }, callback: (payload: unknown) => void) {
          io.events.set(filter.table ?? event, callback);
          return this;
        },
        subscribe(callback?: (status: string) => void) {
          if (callback) io.joined.set(topic, callback);
          io.subscribe();
          return this;
        },
      };
    },
  };
  return {
    supabase: {
      rest,
      rpc: rest.rpc.bind(rest),
      from: rest.from.bind(rest),
      realtime,
      channel: (topic: string) => realtime.channel(topic),
      removeChannel: vi.fn(),
    },
  };
});

const header = "x-operator-window";
const token = "32225012-962c-4627-98e7-532c83920f37";
const granted = { acquired: true, user_id: "", window_token: token };
const online = { operator_id: "worker", presence_status: "online" };
const requests: { path: string; token: string | null }[] = [];
let acquire: () => unknown;
let heartbeat: () => unknown;
let current: () => unknown;
let release: () => boolean;

function workspace() {
  return (
    <StrictMode>
      <RequireOperator>workspace</RequireOperator>
    </StrictMode>
  );
}

async function tick(milliseconds = 0) {
  await act(async () => {
    await vi.advanceTimersByTimeAsync(milliseconds);
  });
}

beforeEach(() => {
  vi.useFakeTimers();
  io.session.user.id = crypto.randomUUID();
  granted.user_id = io.session.user.id;
  io.role = "operator";
  io.signedOut = false;
  requests.length = 0;
  io.events.clear();
  io.joined.clear();
  io.read.mockReset().mockResolvedValue([{ id: "private-message" }]);
  acquire = () => granted;
  heartbeat = () => online;
  current = () => true;
  release = () => true;
  io.transport.mockImplementation(async (url: string, init: RequestInit) => {
    const path = new URL(url).pathname;
    requests.push({ path, token: new Headers(init.headers).get(header) });
    switch (path) {
      case "/rpc/mark_conversation_read": {
        // Chromium can expose an empty network stream for a no-content RPC.
        const response = new Response("", { status: 200 });
        Object.defineProperty(response, "status", { value: 204 });
        return response;
      }
      case "/messages":
        return Response.json(await io.read());
      case "/operators":
        return Response.json([{ id: "worker", user_id: io.session.user.id, is_active: true }]);
      case "/operator_point_wallets":
        return Response.json([{ balance: 12 }]);
      case "/rpc/acquire_operator_work_window":
        return Response.json(await acquire());
      case "/rpc/operator_heartbeat":
        return Response.json(await heartbeat());
      case "/rpc/operator_work_window_current":
        return Response.json(await current());
      case "/rpc/release_operator_work_window":
        return Response.json(release());
      default:
        throw new Error("Unexpected request");
    }
  });
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

function navigation(type: string, path = "/operator") {
  const entry = { type, name: new URL(path, window.location.origin).href };
  vi.stubGlobal("performance", { getEntriesByType: () => [entry], now: () => Date.now() });
}

function observeNotices() {
  const sent = vi.fn();
  const closed = vi.fn();
  let receive!: () => void;
  vi.stubGlobal(
    "BroadcastChannel",
    class {
      onmessage?: (event: MessageEvent) => void;
      constructor(readonly name: string) {
        receive = () => this.onmessage?.(new MessageEvent("message", { data: "acquired" }));
      }
      postMessage(data: unknown) {
        sent(this.name, data);
      }
      close = closed;
    },
  );
  return { sent, closed, receive: () => receive() };
}

describe("operator work window", () => {
  it("verifies and preserves a no-content read receipt with an empty stream", async () => {
    render(workspace());
    await tick();
    const before = requests.length;
    const receipt = await supabase.rpc("mark_conversation_read", {
      _conversation_id: "conversation",
      _as: "operator",
    });
    expect(receipt.error).toBeNull();
    expect(receipt.status).toBe(204);
    expect(requests.slice(before)).toContainEqual({
      path: "/rpc/operator_work_window_current",
      token,
    });
  });

  it("publishes only a constant signal and verifies it without acquiring or answering", async () => {
    const notices = observeNotices();
    render(workspace());
    await tick();
    expect(notices.sent.mock.calls).toEqual([["character-operator-window", "acquired"]]);
    const before = requests.length;
    notices.receive();
    await tick();
    expect(requests.slice(before)).toEqual([{ path: "/rpc/operator_work_window_current", token }]);
    expect(screen.getByText("workspace")).toBeVisible();
    current = () => false;
    notices.receive();
    await tick();
    expect(screen.queryByText("workspace")).toBeNull();
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
    expect(notices.sent).toHaveBeenCalledOnce();
    expect(notices.closed).toHaveBeenCalledOnce();
    expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(1);
    expect(requests.some((r) => r.path === "/rpc/release_operator_work_window")).toBe(false);
  });

  it("does not trust an in-flight message check from before a same-session takeover signal", async () => {
    const notices = observeNotices();
    render(workspace());
    await tick();
    const change = vi.fn();
    supabase
      .channel("op-chat-one")
      .on("postgres_changes", { event: "*", schema: "public", table: "messages" }, change)
      .subscribe();
    let finish!: (value: boolean) => void;
    current = () =>
      new Promise((resolve) => {
        finish = resolve;
      });
    io.events.get("messages")!({ new: { id: "private" } });
    await tick();
    current = () => false;
    notices.receive();
    finish(true);
    await tick();
    expect(change).not.toHaveBeenCalled();
    expect(screen.queryByText("workspace")).toBeNull();
    expect(notices.sent).toHaveBeenCalledOnce();
  });

  it("keeps server checks active when BroadcastChannel is unavailable", async () => {
    vi.stubGlobal("BroadcastChannel", undefined);
    render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeVisible();
    current = () => false;
    await tick(5_000);
    expect(screen.queryByText("workspace")).toBeNull();
  });

  it("does not treat a subsequent different user as the restored worker", async () => {
    navigation("reload");
    const view = render(workspace());
    await tick();
    expect(screen.queryByText("workspace")).toBeNull();
    view.unmount();
    io.session.user.id = crypto.randomUUID();
    granted.user_id = io.session.user.id;
    render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeVisible();
  });

  it("allows an explicit sign-in by the same worker after a confirmed logout", async () => {
    const old = render(workspace());
    await tick();
    current = () => false;
    await tick(5_000);
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
    old.unmount();
    io.signedOut = true;
    const signedOut = render(workspace());
    await tick();
    expect(io.navigate).toHaveBeenCalledWith({ to: "/login" });
    signedOut.unmount();
    io.signedOut = false;
    current = () => true;
    render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeVisible();
    expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(2);
  });

  it("leaves an administrator's channels and REST reads outside the worker gate", async () => {
    const notices = observeNotices();
    const worker = render(workspace());
    await tick();
    worker.unmount();
    await tick();
    requests.length = 0;
    io.role = "admin";
    current = () => false;
    render(workspace());
    await tick();
    const change = vi.fn();
    supabase
      .channel("admin-chat")
      .on("postgres_changes", { event: "*", schema: "public", table: "messages" }, change)
      .subscribe();
    io.events.get("messages")!({ new: {} });
    expect(change).toHaveBeenCalledOnce();
    const result = await supabase.from("messages").select("id");
    expect(result.data).toEqual([{ id: "private-message" }]);
    expect(requests.every((r) => !r.token && !r.path.startsWith("/rpc/"))).toBe(true);
    expect(notices.sent).toHaveBeenCalledOnce();
  });

  it("does not reclaim on a full reload before the displaced tab's first poll", async () => {
    const previous = render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeVisible();
    // The other device has won. No current=false response has reached this tab yet.
    release = () => false;
    previous.unmount();
    await tick();
    navigation("reload", "/operator/chat/one");
    requests.length = 0;
    render(workspace());
    await tick();
    expect(screen.queryByText("workspace")).toBeNull();
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
    expect(requests.some((r) => r.path.startsWith("/rpc/"))).toBe(false);
    expect(requests.some((r) => r.path === "/operator_point_wallets")).toBe(false);
    fireEvent.click(screen.getByRole("button", { name: "העברת העבודה לכאן" }));
    await tick();
    expect(screen.getByText("workspace")).toBeVisible();
    expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(1);
  });

  it.each([
    ["navigate", "/operator"],
    ["reload", "/login"],
  ])("accepts an explicit entry after %s at %s", async (type, path) => {
    navigation(type, path);
    render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeVisible();
    expect(requests.find((r) => r.path === "/operator_point_wallets")?.token).toBe(token);
  });

  it("does not deliver a delayed REST body after another window wins before polling", async () => {
    render(workspace());
    await tick();
    let finish!: (rows: unknown[]) => void;
    io.read.mockReturnValueOnce(
      new Promise((resolve) => {
        finish = resolve;
      }),
    );
    const read = Promise.resolve(supabase.from("messages").select("id"));
    await tick();
    expect(io.read).toHaveBeenCalledOnce();
    current = () => false;
    finish([{ id: "new-message" }]);
    await tick();
    const result = await read;
    expect(result.data).toBeNull();
    expect(result.error).toBeTruthy();
    expect(screen.queryByText("workspace")).toBeNull();
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
  });

  it("drops results that finish after unmount even with a new admitted lease", async () => {
    const view = render(workspace());
    await tick();
    let finish!: (rows: unknown[]) => void;
    io.read.mockReturnValueOnce(
      new Promise((resolve) => {
        finish = resolve;
      }),
    );
    const pending = Promise.resolve(supabase.from("messages").select("id"));
    await tick();
    view.unmount();
    acquire = () => ({ ...granted, window_token: crypto.randomUUID() });
    render(workspace());
    await tick();
    finish([{ id: "wrong-generation" }]);
    await tick();
    expect((await pending).data).toBeNull();
    expect(screen.getByText("workspace")).toBeVisible();
  });

  it("checks every worker channel before delivering changes, system or join callbacks", async () => {
    render(workspace());
    await tick();
    const change = vi.fn();
    const system = vi.fn();
    const status = vi.fn();
    supabase
      .channel("worker-chat")
      .on("postgres_changes", { event: "*", schema: "public", table: "messages" }, change)
      .on("system", {}, system)
      .subscribe(status);
    io.events.get("messages")!({ new: { id: "allowed" } });
    io.events.get("system")!({ status: "ok" });
    io.joined.get("worker-chat")!("SUBSCRIBED");
    await tick();
    expect(change).toHaveBeenCalledWith({ new: { id: "allowed" } });
    expect(system).toHaveBeenCalledOnce();
    expect(status).toHaveBeenCalledWith("SUBSCRIBED");
    const before = requests.filter((r) => r.path === "/operator_point_wallets").length;
    current = () => false;
    io.events.get("messages")!({ new: { id: "private" } });
    io.events.get("system")!({ status: "ok" });
    io.joined.get("worker-chat")!("SUBSCRIBED");
    io.events.get("operator_point_wallets")!({ new: {} });
    await tick();
    expect(change).toHaveBeenCalledOnce();
    expect(system).toHaveBeenCalledOnce();
    expect(status).toHaveBeenCalledOnce();
    expect(requests.filter((r) => r.path === "/operator_point_wallets")).toHaveLength(before);
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
  });

  it("does not reuse a poll started before a change to authorize delivery", async () => {
    render(workspace());
    await tick();
    const change = vi.fn();
    supabase
      .channel("notes")
      .on(
        "postgres_changes",
        { event: "*", schema: "public", table: "customer_info_entries" },
        change,
      )
      .subscribe();
    let finish!: (value: boolean) => void;
    current = () =>
      new Promise((resolve) => {
        finish = resolve;
      });
    await tick(5_000);
    current = () => false;
    io.events.get("customer_info_entries")!({ new: {} });
    finish(true);
    await tick();
    expect(change).not.toHaveBeenCalled();
    expect(screen.queryByText("workspace")).toBeNull();
  });

  it("stays displaced on focus and remount until an explicit takeover", async () => {
    const first = render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    current = () => false;
    await tick(5_000);
    expect(requests).toContainEqual({ path: "/rpc/operator_work_window_current", token });
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
    await supabase.from("operators").select("id");
    expect(requests.at(-1)?.token).toBeNull();

    first.unmount();
    render(workspace());
    await tick();
    fireEvent(window, new Event("focus"));
    fireEvent(document, new Event("visibilitychange"));
    await tick(90_000);
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(1);
    expect(requests.filter((r) => r.path === "/rpc/operator_heartbeat")).toHaveLength(1);
    expect(io.signOut).not.toHaveBeenCalled();

    const nextToken = "02bc090e-02cc-47ae-affa-91b51ae82ac6";
    current = () => true;
    acquire = () => ({ ...granted, window_token: nextToken });
    fireEvent.click(screen.getByRole("button", { name: "העברת העבודה לכאן" }));
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    expect(requests.slice(-6)).toEqual([
      { path: "/rpc/operator_heartbeat", token: nextToken },
      { path: "/rpc/operator_work_window_current", token: nextToken },
      { path: "/operators", token: nextToken },
      { path: "/rpc/operator_work_window_current", token: nextToken },
      { path: "/operator_point_wallets", token: nextToken },
      { path: "/rpc/operator_work_window_current", token: nextToken },
    ]);
  });

  it("binds heartbeat and direct REST writes, then releases only its token on exit", async () => {
    const write = vi.spyOn(Storage.prototype, "setItem");
    const view = render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    await supabase.from("operators").update({ availability_status: "busy" }).eq("id", "worker");
    expect(requests.slice(-2)).toEqual([
      { path: "/operators", token },
      { path: "/rpc/operator_work_window_current", token },
    ]);
    await tick(45_000);
    expect(requests.filter((r) => r.path === "/rpc/operator_heartbeat")).toEqual([
      { path: "/rpc/operator_heartbeat", token },
      { path: "/rpc/operator_heartbeat", token },
    ]);
    expect(write).not.toHaveBeenCalled();
    view.unmount();
    await tick();
    expect(requests.at(-1)).toEqual({ path: "/rpc/release_operator_work_window", token });
    await supabase.from("operators").select("id");
    expect(requests.at(-1)?.token).toBeNull();
  });

  it.each([null, {}, { acquired: false }, { user_id: "other" }, { window_token: "" }])(
    "rejects an invalid lease response %j before heartbeat",
    async (result) => {
      acquire = () =>
        result && ("user_id" in result || "window_token" in result)
          ? { ...granted, ...result }
          : result;
      render(workspace());
      await tick();
      expect(screen.queryByText("workspace")).not.toBeInTheDocument();
      expect(screen.getByRole("alert")).toBeInTheDocument();
      expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(
        1,
      );
      expect(requests.some((r) => r.path === "/rpc/operator_heartbeat")).toBe(false);
    },
  );

  it("requires a confirmed heartbeat and shuts down on rejected renewal", async () => {
    let resolve!: (value: unknown) => void;
    heartbeat = () =>
      new Promise((done) => {
        resolve = done;
      });
    render(workspace());
    await tick();
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    resolve(online);
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    heartbeat = () => {
      throw new Error("lease lost");
    };
    await tick(45_000);
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(screen.getByRole("alert")).toBeInTheDocument();
    await supabase.from("operators").select("id");
    expect(requests.at(-1)?.token).toBeNull();
    await tick(90_000);
    expect(requests.filter((r) => r.path === "/rpc/operator_heartbeat")).toHaveLength(2);
  });

  it("fails closed on a stalled renewal and ignores a late response", async () => {
    const view = render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    let resolve!: (value: unknown) => void;
    heartbeat = () =>
      new Promise((done) => {
        resolve = done;
      });
    await tick(91_000);
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    resolve(online);
    await tick();
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    view.unmount();
  });

  it("leaves a retry path if releasing the window succeeds but sign-out fails", async () => {
    io.signOut.mockRejectedValueOnce(new Error("sign-out failed"));
    render(workspace());
    await tick();
    fireEvent.click(screen.getByRole("button", { name: "התנתקות" }));
    await tick();
    expect(io.signOut).toHaveBeenCalledTimes(1);
    expect(requests.at(-1)).toEqual({ path: "/rpc/release_operator_work_window", token });
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "נסה שוב" })).toBeInTheDocument();
    expect(io.navigate).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "נסה שוב" }));
    await tick();
    expect(io.signOut).toHaveBeenCalledTimes(2);
    expect(io.navigate).toHaveBeenCalledWith({ to: "/login" });
    expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(1);
  });

  it("drops the header on page exit and never revives the old workspace from cache", async () => {
    render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    fireEvent(window, new Event("pagehide"));
    await tick();
    fireEvent(window, new PageTransitionEvent("pageshow", { persisted: true }));
    await tick(90_000);
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(requests.at(-1)).toEqual({ path: "/rpc/release_operator_work_window", token });
    await supabase.from("operators").select("id");
    expect(requests.at(-1)?.token).toBeNull();
  });

  it("returns a late grant without installing it or starting presence", async () => {
    let resolve!: (value: unknown) => void;
    acquire = () =>
      new Promise((done) => {
        resolve = done;
      });
    const view = render(workspace());
    await tick();
    view.unmount();
    resolve(granted);
    await tick();
    expect(requests.filter((r) => r.path.startsWith("/rpc/"))).toEqual([
      { path: "/rpc/acquire_operator_work_window", token: null },
      { path: "/rpc/release_operator_work_window", token },
    ]);
    await supabase.from("operators").select("id");
    expect(requests.at(-1)?.token).toBeNull();
  });

  it("binds late cleanup to the old token even after another window has been admitted", async () => {
    let resolve!: (value: unknown) => void;
    acquire = () =>
      new Promise((done) => {
        resolve = done;
      });
    const previous = render(workspace());
    await tick();
    previous.unmount();
    const nextToken = "e784a82e-912c-4d03-8859-9c269aa4875a";
    acquire = () => ({ ...granted, window_token: nextToken });
    render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    release = () => false;
    resolve(granted);
    await tick();
    expect(requests.at(-1)).toEqual({ path: "/rpc/release_operator_work_window", token });
    await supabase.from("operators").select("id");
    expect(requests.at(-1)?.token).toBe(nextToken);
    expect(screen.getByText("workspace")).toBeInTheDocument();
  });

  it("never admits a late initial heartbeat without a current lease", async () => {
    current = () => false;
    render(workspace());
    await tick();
    expect(screen.queryByText("workspace")).toBeNull();
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
    expect(io.subscribe).not.toHaveBeenCalled();
    expect(requests.some((r) => r.path === "/operator_point_wallets")).toBe(false);
  });

  it("fails closed on an invalid initial ownership response", async () => {
    current = () => null;
    render(workspace());
    await tick();
    expect(screen.queryByText("workspace")).toBeNull();
    expect(screen.getByRole("alert")).toBeInTheDocument();
    expect(io.subscribe).not.toHaveBeenCalled();
  });

  it("fails closed when the ownership check cannot confirm the lease", async () => {
    render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    current = () => null;
    await tick(5_000);
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(screen.getByRole("alert")).toBeInTheDocument();
    fireEvent(window, new Event("focus"));
    await tick(90_000);
    expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(1);
    expect(requests.filter((r) => r.path === "/rpc/operator_heartbeat")).toHaveLength(1);
  });

  it("does not claim, renew or release for an admin with an operator record", async () => {
    io.role = "admin";
    const view = render(workspace());
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
    view.unmount();
    await tick();
    expect(requests.some((r) => r.path.startsWith("/rpc/"))).toBe(false);
  });

  it("does not sign out the new owner when a displaced tab attempts logout", async () => {
    render(workspace());
    await tick();
    release = () => false;
    fireEvent.click(screen.getByRole("button", { name: "התנתקות" }));
    await tick();
    expect(io.signOut).not.toHaveBeenCalled();
    expect(io.navigate).not.toHaveBeenCalled();
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(screen.getByRole("alert")).toHaveTextContent("הועברה");
    release = () => true;
    fireEvent.click(screen.getByRole("button", { name: "העברת העבודה לכאן" }));
    await tick();
    expect(screen.getByText("workspace")).toBeInTheDocument();
  });

  it("rechecks on focus and ignores a late heartbeat after takeover", async () => {
    render(workspace());
    await tick();
    let resolve!: (value: unknown) => void;
    heartbeat = () =>
      new Promise((done) => {
        resolve = done;
      });
    await tick(45_000);
    current = () => false;
    fireEvent(window, new Event("focus"));
    await tick();
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    resolve(online);
    await tick(90_000);
    expect(screen.queryByText("workspace")).not.toBeInTheDocument();
    expect(requests.filter((r) => r.path === "/rpc/acquire_operator_work_window")).toHaveLength(1);
    expect(requests.filter((r) => r.path === "/rpc/operator_heartbeat")).toHaveLength(2);
  });
});
