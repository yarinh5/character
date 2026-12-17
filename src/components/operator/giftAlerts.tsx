import { Gift } from "lucide-react";
import { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { z } from "zod";
import { useMediaViewUrl } from "@/hooks/useMediaViewUrl";
import { supabase } from "@/integrations/supabase/client";

const alerts = z.array(
  z.object({
    id: z.string().uuid(),
    gift_id: z.string().uuid(),
    gift_name: z.string(),
    customer_name: z.string().nullable(),
    points: z.number().positive(),
  }),
);
type Alert = z.infer<typeof alerts>[number];

function GiftNotice({
  gift,
  confirm,
  finish,
}: {
  gift: Alert;
  confirm: () => Promise<boolean>;
  finish: () => void;
}) {
  const { url, status, retryAfterImageError } = useMediaViewUrl("reward_sticker", gift.gift_id);
  const [loaded, setLoaded] = useState(false);
  const [fallback, setFallback] = useState(false);
  const [visible, setVisible] = useState(false);
  const ready = loaded || fallback || status === "error";
  useEffect(() => {
    if (ready) {
      void confirm().then((allowed) => {
        if (allowed) setVisible(true);
      });
      return;
    }
    // Signing and loading the image must not consume the five readable seconds.
    // A missing or stalled icon must not hold the rest of the queue indefinitely.
    const timer = window.setTimeout(() => setFallback(true), 3000);
    return () => window.clearTimeout(timer);
  }, [ready, confirm]);
  useEffect(() => {
    if (!visible) return;
    const timer = window.setTimeout(finish, 5000);
    return () => window.clearTimeout(timer);
  }, [visible, finish]);
  return (
    <div
      dir="rtl"
      role="status"
      style={{ visibility: visible ? "visible" : "hidden" }}
      className="pointer-events-none fixed left-1/2 top-[max(1rem,env(safe-area-inset-top))] z-[1000000000] flex w-80 max-w-[calc(100vw-2rem)] -translate-x-1/2 items-center gap-3 rounded-lg border bg-popover p-3 text-popover-foreground shadow-md"
    >
      {url && !fallback ? (
        <img
          alt={gift.gift_name}
          src={url}
          onLoad={() => setLoaded(true)}
          onError={retryAfterImageError}
          className="size-12 shrink-0 object-contain"
        />
      ) : (
        <Gift aria-hidden className="size-7 shrink-0 text-primary" />
      )}
      {visible && (
        <div className="min-w-0">
          <div className="break-words text-sm font-semibold">
            <bdi>{gift.gift_name}</bdi> מאת <bdi>{gift.customer_name ?? "לקוח"}</bdi>
          </div>
          <div className="text-sm tabular-nums text-primary">
            {gift.points === 1
              ? "נוספה לך נקודה אחת"
              : `נוספו לך ${gift.points.toLocaleString("he-IL", { maximumFractionDigits: 6 })} נקודות`}
          </div>
        </div>
      )}
    </div>
  );
}

// The RPC clamps this lower bound to the last minute on the server. In
// particular, a replacement window must not start at its own local join time.
const catchUpFrom = "1970-01-01T00:00:00Z";
const completedReceipts = z.array(z.tuple([z.string().uuid(), z.number()]));

export function createGiftAlerts(operatorId: string) {
  const storageKey = "gift-alerts:" + operatorId;
  const completed = new Map<string, number>();
  const pending = new Map<string, Alert>();
  try {
    const entries = completedReceipts.parse(JSON.parse(localStorage.getItem(storageKey) ?? "[]"));
    for (const [id, time] of entries) if (time > Date.now() - 90000) completed.set(id, time);
  } catch {
    // Private browsing may only permit in-memory deduplication.
  }

  let closed = false;
  let checking = false;
  let removeNotice: (() => void) | undefined;
  let retry: number | undefined;
  let delay = 500;
  let reading = false;
  let readAgain = false;

  function close() {
    closed = true;
    window.clearTimeout(retry);
    document.removeEventListener("visibilitychange", visibilityChanged);
    removeNotice?.();
    pending.clear();
  }

  function visibilityChanged() {
    if (document.hidden) removeNotice?.();
    else void present();
  }
  document.addEventListener("visibilitychange", visibilityChanged);

  function retryRead() {
    if (closed || retry !== undefined) return;
    retry = window.setTimeout(() => void read(catchUpFrom), delay);
    delay = Math.min(delay * 2, 8000);
  }

  async function stillOwner() {
    if (closed) return false;
    try {
      const { data, error, status } = await supabase.rpc("operator_work_window_current");
      if (!error && data === true) return !closed && !document.hidden;
      if (!error || status === 401 || status === 403 || error.code === "42501") close();
      else retryRead();
    } catch {
      retryRead();
    }
    return false;
  }

  async function present() {
    if (closed || checking || removeNotice || document.hidden) return;
    const gift = pending.values().next().value;
    if (!gift) return;
    // Check before fetching a queued icon, then again before revealing the buyer.
    checking = true;
    const allowed = await stillOwner();
    checking = false;
    if (!allowed || closed || document.hidden) return;

    // Sonner collapses overlapping notices even while their timers run.
    // Keep this single slot independent of other app notifications.
    const host = document.body.appendChild(document.createElement("div"));
    const root = createRoot(host);
    removeNotice = () => {
      host.remove();
      removeNotice = undefined;
      // close() also runs during the parent layout's React cleanup.
      void Promise.resolve().then(() => root.unmount());
    };
    const confirm = async () => {
      const current = await stillOwner();
      if (!host.isConnected || closed) return false;
      if (!current) removeNotice?.();
      return current;
    };
    const finish = () => {
      if (closed || !host.isConnected || document.hidden) return;
      removeNotice?.();
      pending.delete(gift.id);
      // Never persist buyer data or mark queued/interrupted notices as read.
      const now = Date.now();
      for (const [id, time] of completed) if (time < now - 90000) completed.delete(id);
      completed.set(gift.id, now);
      try {
        localStorage.setItem(storageKey, JSON.stringify([...completed]));
      } catch {
        // The current feed still deduplicates in memory.
      }
      void present();
    };
    root.render(<GiftNotice gift={gift} confirm={confirm} finish={finish} />);
  }

  async function read(timestamp: string) {
    if (closed) return;
    if (reading) {
      readAgain = true;
      return;
    }
    reading = true;
    if (retry !== undefined) {
      window.clearTimeout(retry);
      retry = undefined;
      timestamp = catchUpFrom;
    }
    try {
      const { data, error, status } = await supabase.rpc("get_my_gift_alerts", {
        _wallet_update: timestamp,
      });
      if (closed) return;
      if (
        status === 401 ||
        status === 403 ||
        error?.code === "42501" ||
        error?.message === "operator_record_required"
      )
        return close();
      if (error) return retryRead();
      const parsed = alerts.safeParse(data);
      if (!parsed.success) return close();
      delay = 500;
      for (const gift of parsed.data) {
        if (!completed.has(gift.id)) pending.set(gift.id, gift);
      }
      void present();
    } catch {
      retryRead();
    } finally {
      reading = false;
      if (readAgain) {
        readAgain = false;
        void read(catchUpFrom);
      }
    }
  }

  return {
    joined: () => read(catchUpFrom),
    walletUpdated(timestamp: unknown) {
      if (typeof timestamp === "string" && Number.isFinite(Date.parse(timestamp))) {
        return read(timestamp);
      }
    },
    close,
  };
}
