import { useEffect, useRef, useState } from "react";
import { supabase } from "@/integrations/supabase/client";

const HEADER = "x-operator-window";
const CHECK_MS = 5_000;
const HEARTBEAT_MS = 45_000;
const REQUEST_TIMEOUT_MS = 12_000;
// Measured from request start, conservatively inside the server's 90s lease.
const LOCAL_LIFETIME_MS = 85_000;

type Phase = "checking" | "active" | "displaced" | "failed" | "logoutFailed";

// A reload destroys the old document even if takeover happened between polls.
// A new tab has a fresh navigation, and a login starts outside the workspace.
let handledRestore: PerformanceEntry | Document | undefined;
function consumeWorkspaceRestore() {
  const entry = performance.getEntriesByType?.("navigation")[0] as
    PerformanceNavigationTiming | undefined;
  const restored =
    entry?.type === "reload" ||
    entry?.type === "back_forward" ||
    (!entry && performance.navigation?.type === 1) ||
    ("wasDiscarded" in document && document.wasDiscarded);
  const path = entry?.name ? new URL(entry.name, location.href).pathname : location.pathname;
  if (!restored || !/^\/operator(?:\/|$)/.test(path) || handledRestore === (entry ?? document)) {
    return false;
  }
  handledRestore = entry ?? document;
  return true;
}

let displacedUser: string | undefined;

type Rest = { headers: Headers; fetch: typeof fetch };

// Limit interception to this document's admitted worker. PostgREST copies fetch
// into each builder; a delayed response must still check the original grant.
function gateWorkerDelivery(rest: Rest, signal: AbortSignal, verify: () => Promise<boolean>) {
  const transport = rest.fetch;
  const guardedFetch: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    if (
      url.pathname.endsWith("/rpc/operator_work_window_current") ||
      url.pathname.endsWith("/rpc/release_operator_work_window") ||
      url.pathname.endsWith("/rpc/operator_heartbeat") ||
      (url.pathname.endsWith("/user_roles") && url.searchParams.get("select") === "role")
    ) {
      return transport(input, init);
    }
    if (signal.aborted) throw new DOMException("Worker window closed", "AbortError");
    const response = await transport(input, init);
    // Fetch resolves at headers, potentially long before the body arrives.
    const body = response.body ? await response.arrayBuffer() : null;
    if (!(await verify()) || signal.aborted) {
      throw new DOMException("Worker window closed", "AbortError");
    }
    // Network 204s can expose an empty stream. Even a zero-byte buffer is
    // forbidden as a body when reconstructing a no-content response.
    return new Response(body?.byteLength ? body : null, response);
  };

  const realtime: Pick<typeof supabase, "channel"> = supabase.realtime ?? supabase;
  const create = realtime.channel;
  const guardedChannel: typeof create = function (topic, options) {
    const channel = create.call(realtime, topic, options);
    let closed = false;
    const deliver = (callback: () => void) => {
      if (closed || signal.aborted) return;
      void verify().then((allowed) => {
        if (allowed && !closed && !signal.aborted) callback();
      });
    };
    // Cover all event kinds and successful (re)joins, including listeners
    // registered deep inside chat and queue components. Errors still close UI.
    // The SDK reuses channels by topic. Do not replace methods on the shared object.
    const view: typeof channel = new Proxy(channel, {
      get(target, key) {
        if (key === "on") {
          return (type: string, filter: object, callback: (...args: unknown[]) => void) => {
            Reflect.apply(target.on, target, [
              type,
              filter,
              (...args: unknown[]) => deliver(() => callback(...args)),
            ]);
            return view;
          };
        }
        if (key === "subscribe") {
          return (...[callback, timeout]: Parameters<typeof target.subscribe>) => {
            target.subscribe((status, ...args) => {
              if (status === "CLOSED") closed = true;
              if (!callback || signal.aborted) return;
              if (status === "SUBSCRIBED") deliver(() => callback(status, ...args));
              else callback(status, ...args);
            }, timeout);
            return view;
          };
        }
        if (key === "unsubscribe") {
          return (timeout?: number) => {
            closed = true;
            return target.unsubscribe(timeout);
          };
        }
        const value = Reflect.get(target, key);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    return view;
  };
  rest.fetch = guardedFetch;
  realtime.channel = guardedChannel;
  return () => {
    if (rest.fetch === guardedFetch) rest.fetch = transport;
    if (realtime.channel === guardedChannel) realtime.channel = create;
  };
}

async function release(token: string) {
  try {
    const { data, error } = await supabase
      .rpc("release_operator_work_window")
      .setHeader(HEADER, token)
      .abortSignal(AbortSignal.timeout(3_000));
    return !error && typeof data === "boolean" ? data : null;
  } catch {
    // Navigation or transport failure: the server expires this token independently.
    return null;
  }
}

export function useOperatorWorkWindow(userId?: string, operatorId?: string, signedOut = false) {
  const [attempt, setAttempt] = useState(0);
  const [state, setState] = useState<{ userId?: string; phase: Phase }>({ phase: "checking" });
  const close = useRef<() => Promise<boolean>>(async () => false);

  useEffect(() => {
    setState({ userId, phase: "checking" });
    if (signedOut) {
      // A confirmed logout ends this document's previous login. A token
      // refresh, role lookup or ordinary router remount must not do so.
      displacedUser = undefined;
      consumeWorkspaceRestore();
      return;
    }
    if (!userId || !operatorId) return;
    if (displacedUser === userId || (attempt === 0 && consumeWorkspaceRestore())) {
      displacedUser = userId;
      setState({ userId, phase: "displaced" });
      return;
    }

    const controller = new AbortController();
    let stopped = false;
    let headers: Headers | undefined;
    let token: string | undefined;
    let timer: number;
    let timeout: number;
    let checkTimer: number;
    let restoreDelivery: (() => void) | undefined;
    let notices: BroadcastChannel | undefined;
    let noticeVersion = 0;
    let admitted = false;
    let deadline = 0;

    const stop = async (returnLease = true) => {
      if (stopped) return null;
      stopped = true;
      controller.abort();
      window.clearTimeout(timer);
      window.clearTimeout(timeout);
      window.clearInterval(checkTimer);
      notices?.close();
      restoreDelivery?.();
      if (token) {
        if (headers?.get(HEADER) === token) headers.delete(HEADER);
        if (returnLease) return release(token);
      }
      return null;
    };
    const displaced = () => {
      displacedUser = userId;
      setState({ userId, phase: "displaced" });
      void stop(false);
    };
    const fail = () => {
      if (stopped) return;
      setState({ userId, phase: "failed" });
      void stop();
    };
    let released = false;
    close.current = async () => {
      if (released) return true;
      setState({ userId, phase: "checking" });
      const result = await stop();
      if (result === false) displaced();
      if (result === null) setState({ userId, phase: "failed" });
      released = result === true;
      return released;
    };

    const checkExpiry = () => {
      if (deadline && Date.now() >= deadline) fail();
    };
    const check = async () => {
      checkExpiry();
      if (stopped || !token) return false;
      const checkTimeout = window.setTimeout(fail, REQUEST_TIMEOUT_MS);
      try {
        const { data, error } = await supabase
          .rpc("operator_work_window_current")
          .setHeader(HEADER, token)
          .abortSignal(controller.signal);
        checkExpiry();
        if (stopped) return false;
        if (error || typeof data !== "boolean" || headers?.get(HEADER) !== token) fail();
        else if (!data) displaced();
        else return true;
      } catch {
        fail();
      } finally {
        window.clearTimeout(checkTimeout);
      }
      return false;
    };
    // Batch waiting events in arrival order, never behind a result from a
    // request that started before those events arrived.
    let last = Promise.resolve(true);
    let queued: Promise<boolean> | undefined;
    const verify = (): Promise<boolean> => {
      const version = noticeVersion;
      if (!queued) {
        queued = last.then(() => {
          queued = undefined;
          return check();
        });
        last = queued;
      }
      return queued.then((ok) => ok && (version === noticeVersion || verify()));
    };
    const heartbeat = async () => {
      checkExpiry();
      if (stopped || !token) return;
      const started = Date.now();
      timeout = window.setTimeout(fail, Math.min(REQUEST_TIMEOUT_MS, deadline - started));
      try {
        const { data, error } = await supabase
          .rpc("operator_heartbeat")
          .setHeader(HEADER, token)
          .abortSignal(controller.signal);
        window.clearTimeout(timeout);
        checkExpiry();
        if (stopped) return;
        if (error?.message === "operator_work_window_required") return displaced();
        if (
          error ||
          !data ||
          typeof data !== "object" ||
          Array.isArray(data) ||
          data.operator_id !== operatorId ||
          data.presence_status !== "online" ||
          headers?.get(HEADER) !== token
        ) {
          fail();
          return;
        }
        deadline = started + LOCAL_LIFETIME_MS;
        if (!(await verify()) || stopped) return;
        if (!admitted) {
          admitted = true;
          checkTimer = window.setInterval(verify, CHECK_MS);
        }
        setState({ userId, phase: "active" });
        timer = window.setTimeout(heartbeat, HEARTBEAT_MS);
      } catch {
        fail();
      }
    };

    const acquire = async () => {
      if (stopped) return;
      try {
        // SupabaseClient.rest is protected. Only PostgREST's own Headers are
        // copied by both from() and rpc(); never change Auth or global fetch.
        const rest = Reflect.get(supabase, "rest") as Rest | undefined;
        if (!(rest?.headers instanceof Headers) || typeof rest.fetch !== "function") return fail();
        headers = rest.headers;
        deadline = Date.now() + LOCAL_LIFETIME_MS;
        timeout = window.setTimeout(fail, REQUEST_TIMEOUT_MS);
        const { data, error } = await supabase
          .rpc("acquire_operator_work_window")
          .abortSignal(controller.signal);
        window.clearTimeout(timeout);
        if (error || !data || typeof data !== "object" || Array.isArray(data)) return fail();
        if (data.acquired === false && !stopped) return displaced();
        if (
          data.acquired !== true ||
          data.user_id !== userId ||
          typeof data.window_token !== "string" ||
          !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(data.window_token)
        ) {
          return fail();
        }
        if (stopped) return release(data.window_token);
        token = data.window_token;
        headers.set(HEADER, token);
        restoreDelivery = gateWorkerDelivery(rest, controller.signal, verify);
        // Tabs can share an Auth session. This hint carries no identity or
        // capability; only the server determines which tab owns the window.
        if (typeof BroadcastChannel !== "undefined") {
          try {
            notices = new BroadcastChannel("character-operator-window");
            notices.onmessage = ({ data }) => {
              if (stopped || data !== "acquired") return;
              noticeVersion++;
              void verify();
            };
            notices.postMessage("acquired");
          } catch {
            // Storage restrictions can disable the hint; delivery still verifies.
          }
        }
        await heartbeat();
      } catch {
        fail();
      }
    };

    // A discarded StrictMode mount must not race the live mount for the lease.
    void Promise.resolve().then(acquire);
    window.addEventListener("pagehide", fail);
    window.addEventListener("offline", fail);
    window.addEventListener("focus", verify);
    document.addEventListener("visibilitychange", verify);
    return () => {
      window.removeEventListener("pagehide", fail);
      window.removeEventListener("offline", fail);
      window.removeEventListener("focus", verify);
      document.removeEventListener("visibilitychange", verify);
      void stop();
    };
  }, [userId, operatorId, signedOut, attempt]);

  return {
    phase: state.userId === userId ? state.phase : "checking",
    retry: () => {
      if (displacedUser === userId) displacedUser = undefined;
      setAttempt((previous) => previous + 1);
    },
    close: () => close.current(),
    logoutFailed: () => setState({ userId, phase: "logoutFailed" }),
  };
}
