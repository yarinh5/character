import { useEffect, useRef, useState } from "react";
import { Eye, LoaderCircle, LockKeyhole } from "lucide-react";
import { toast } from "sonner";
import { writeIssue } from "@/lib/write-contract";
import { Button } from "@/components/ui/button";
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
  AlertDialogTrigger,
} from "@/components/ui/alert-dialog";
import type {
  MessageAttachmentAccess,
  MessageAttachmentAccessStatus,
} from "@/hooks/useMessageAttachmentAccessMap";
import { useMessageAttachmentUrl } from "@/hooks/useMessageAttachmentUrl";
import { supabase } from "@/integrations/supabase/client";
import { GiftPhoto } from "./GiftPhoto";
import type { StickerMessage } from "@/hooks/useStickerSend";
import { createChatUuid } from "@/lib/chatUuid";

export type ChatMessageAttachment = {
  id: string;
  message_id: string;
  kind: string;
  position: number;
  caption: string | null;
  metadata: unknown;
  created_at: string;
};

type MessageAttachmentProps = {
  attachment: ChatMessageAttachment;
  access: MessageAttachmentAccess | null;
  accessStatus: MessageAttachmentAccessStatus;
  refreshAccess: () => Promise<MessageAttachmentAccess | null>;
  onBalanceChange?: (balance: number) => void;
  enabled?: boolean;
  accessGeneration?: number;
  actorUserId?: string;
  conversationId?: string;
  onGiftSent?: (message: StickerMessage) => void;
};

export function MessageAttachment(props: MessageAttachmentProps) {
  const { access, attachment, accessGeneration = 0, actorUserId } = props;
  if (
    attachment.kind === "image" &&
    access?.view_mode === "paid_open" &&
    access.required_gift_id &&
    access.render_state !== "paid_open_staff"
  ) {
    if (
      props.enabled === false ||
      (props.accessStatus !== "ready" && props.accessStatus !== "offline") ||
      !["paid_open_active", "gift_purchased", "gift_purchase_required"].includes(
        access.render_state,
      )
    )
      return null;
    return (
      <GiftPhoto
        key={`${actorUserId}:${attachment.id}:${access.required_gift_id}:${accessGeneration}`}
        access={access}
        attachmentId={attachment.id}
        accessGeneration={accessGeneration}
        actorUserId={actorUserId}
        conversationId={props.conversationId}
        onGiftSent={props.onGiftSent}
        refreshAccess={props.refreshAccess}
        onBalanceChange={props.onBalanceChange}
      />
    );
  }
  return <StandardAttachment {...props} />;
}

function StandardAttachment({
  attachment,
  access,
  accessStatus,
  refreshAccess,
  onBalanceChange,
  enabled = true,
  accessGeneration = 0,
}: MessageAttachmentProps) {
  const [unlocking, setUnlocking] = useState(false);
  const [viewOnceOpening, setViewOnceOpening] = useState(false);
  const [expiredViewOnceSessionKey, setExpiredViewOnceSessionKey] = useState<string | null>(null);
  const [expiredClientMediaKey, setExpiredClientMediaKey] = useState<string | null>(null);
  const [paidOpenPurchasing, setPaidOpenPurchasing] = useState(false);
  const [paidOpenConfirmOpen, setPaidOpenConfirmOpen] = useState(false);
  const [expiredPaidSessionKey, setExpiredPaidSessionKey] = useState<string | null>(null);
  const unlockIdempotencyKeyRef = useRef<string | null>(null);
  const viewOnceIdempotencyKeyRef = useRef<string | null>(null);
  const paidOpenIdempotencyKeyRef = useRef<string | null>(null);
  const paidOpenSessionIdRef = useRef<string | null>(null);
  const refreshAccessRef = useRef(refreshAccess);
  refreshAccessRef.current = refreshAccess;
  const isViewOnce = access?.view_mode === "view_once";
  const isPaidOpen = access?.view_mode === "paid_open";
  const isClientMedia = access?.view_mode === "client_24h";
  const clientMediaExpiry = access?.session_expires_at
    ? Date.parse(access.session_expires_at)
    : Number.NaN;
  const clientMediaKey =
    isClientMedia && access?.render_state === "client_24h_available" && access.session_expires_at
      ? `${attachment.id}:${access.session_expires_at}`
      : null;
  const canRenderClientMedia =
    isClientMedia &&
    access?.render_state === "client_24h_available" &&
    clientMediaKey !== null &&
    Number.isFinite(clientMediaExpiry) &&
    clientMediaExpiry > Date.now() &&
    expiredClientMediaKey !== clientMediaKey;
  const isExpiredClientMedia = isClientMedia && !canRenderClientMedia;
  const canOpenViewOnce =
    accessStatus === "ready" && isViewOnce && access?.render_state === "view_once_available";
  const activeViewOnceSessionKey =
    access?.render_state === "view_once_active" && access.session_expires_at
      ? `${attachment.id}:${access.session_expires_at}`
      : null;
  const completionViewOnceSessionKey =
    isViewOnce &&
    (access?.render_state === "view_once_active" || access?.render_state === "view_once_seen") &&
    access.session_expires_at
      ? `${attachment.id}:${access.session_expires_at}`
      : null;
  const activeViewOnceSessionExpiry = access?.session_expires_at
    ? Date.parse(access.session_expires_at)
    : Number.NaN;
  const canRenderViewOnce =
    isViewOnce &&
    (access?.render_state === "view_once_staff" ||
      (access?.render_state === "view_once_active" &&
        activeViewOnceSessionKey !== null &&
        Number.isFinite(activeViewOnceSessionExpiry) &&
        activeViewOnceSessionExpiry > Date.now() &&
        expiredViewOnceSessionKey !== activeViewOnceSessionKey));
  const canOpenLegacyPaid =
    accessStatus === "ready" &&
    isPaidOpen &&
    access?.render_state === "paid_open_available" &&
    typeof access.price_credits_snapshot === "number" &&
    Number.isSafeInteger(access.price_credits_snapshot) &&
    access.price_credits_snapshot > 0;
  const activePaidSessionKey =
    access?.render_state === "paid_open_active" && access.session_expires_at
      ? `${attachment.id}:${access.session_expires_at}`
      : null;
  const activePaidSessionExpiry = access?.session_expires_at
    ? Date.parse(access.session_expires_at)
    : Number.NaN;
  const canRenderPaid =
    isPaidOpen &&
    (access?.render_state === "paid_open_staff" ||
      (access?.render_state === "paid_open_active" &&
        activePaidSessionKey !== null &&
        Number.isFinite(activePaidSessionExpiry) &&
        activePaidSessionExpiry > Date.now() &&
        expiredPaidSessionKey !== activePaidSessionKey));
  const preview = useMessageAttachmentUrl(
    attachment.id,
    enabled &&
      accessStatus === "ready" &&
      (!isClientMedia || canRenderClientMedia) &&
      (!isViewOnce || canRenderViewOnce) &&
      (!isPaidOpen || canRenderPaid),
    accessGeneration,
  );

  useEffect(() => {
    unlockIdempotencyKeyRef.current = null;
    viewOnceIdempotencyKeyRef.current = null;
    paidOpenIdempotencyKeyRef.current = null;
    paidOpenSessionIdRef.current = null;
    setViewOnceOpening(false);
    setPaidOpenPurchasing(false);
    setPaidOpenConfirmOpen(false);
    setExpiredClientMediaKey(null);
  }, [attachment.id]);

  useEffect(() => {
    if (!clientMediaKey || !Number.isFinite(clientMediaExpiry)) return;
    const timeout = window.setTimeout(
      () => {
        setExpiredClientMediaKey(clientMediaKey);
        void refreshAccessRef.current().catch(() => undefined);
      },
      Math.max(0, clientMediaExpiry - Date.now()),
    );
    return () => window.clearTimeout(timeout);
  }, [clientMediaExpiry, clientMediaKey]);

  useEffect(() => {
    if (!completionViewOnceSessionKey || !Number.isFinite(activeViewOnceSessionExpiry)) return;
    const remainingMilliseconds = Math.max(0, activeViewOnceSessionExpiry - Date.now());
    const timeout = window.setTimeout(() => {
      setExpiredViewOnceSessionKey(completionViewOnceSessionKey);
      // PostgREST builders are lazy; consuming the thenable starts completion.
      void supabase
        .rpc("complete_free_view_once_attachment", { _attachment_id: attachment.id })
        .then(() => refreshAccessRef.current());
    }, remainingMilliseconds);
    return () => window.clearTimeout(timeout);
  }, [activeViewOnceSessionExpiry, completionViewOnceSessionKey, attachment.id]);

  useEffect(() => {
    if (
      !isPaidOpen ||
      access?.render_state !== "paid_open_active" ||
      !activePaidSessionKey ||
      !Number.isFinite(activePaidSessionExpiry)
    )
      return;

    const remainingMilliseconds = Math.max(0, activePaidSessionExpiry - Date.now());
    const timeout = window.setTimeout(() => {
      setExpiredPaidSessionKey(activePaidSessionKey);
      const sessionId = paidOpenSessionIdRef.current;
      if (sessionId) {
        void supabase
          .rpc("complete_paid_message_attachment_session", { _session_id: sessionId })
          .then(() => refreshAccess());
      } else {
        void refreshAccess();
      }
    }, remainingMilliseconds);

    return () => window.clearTimeout(timeout);
  }, [
    access?.render_state,
    activePaidSessionExpiry,
    activePaidSessionKey,
    isPaidOpen,
    refreshAccess,
  ]);

  if (attachment.kind !== "image") return null;

  if (isExpiredClientMedia) {
    return (
      <div className="mt-2 flex aspect-[4/3] w-full min-w-48 items-center justify-center rounded-md border border-border bg-muted/40 px-3 text-center text-xs text-muted-foreground">
        התמונה אינה זמינה עוד
      </div>
    );
  }

  const lockedDisabled =
    accessStatus === "ready" &&
    access?.access_mode === "locked" &&
    access.render_state === "disabled";
  const canUnlock =
    accessStatus === "ready" &&
    access?.access_mode === "locked" &&
    access.render_state === "teaser" &&
    typeof access.price_credits_snapshot === "number" &&
    Number.isSafeInteger(access.price_credits_snapshot) &&
    access.price_credits_snapshot > 0 &&
    access.is_unlocked === false;
  const unlockPrice = canUnlock ? (access?.price_credits_snapshot ?? null) : null;

  const unlock = async () => {
    if (!canUnlock || unlocking || unlockPrice === null) return;

    const idempotencyKey = unlockIdempotencyKeyRef.current ?? createChatUuid();
    unlockIdempotencyKeyRef.current = idempotencyKey;
    setUnlocking(true);
    try {
      const { error } = await supabase.rpc("unlock_locked_message_attachment", {
        _accepted_price_credits: unlockPrice,
        _attachment_id: attachment.id,
        _idempotency_key: idempotencyKey,
      });
      if (error) {
        const issue = writeIssue(error.message);
        if (issue) {
          toast.error(issue);
          return;
        }
        toast.error("פתיחת התמונה לא הושלמה. בודקים את סטטוס הפתיחה.");
        const refreshedAccess = await refreshAccess();
        if (refreshedAccess?.is_unlocked) {
          unlockIdempotencyKeyRef.current = null;
          await preview.refresh();
        }
        return;
      }

      unlockIdempotencyKeyRef.current = null;
      await refreshAccess();
      await preview.refresh();
    } finally {
      setUnlocking(false);
    }
  };

  const openViewOnce = async () => {
    if (!canOpenViewOnce || viewOnceOpening) return;
    const idempotencyKey = viewOnceIdempotencyKeyRef.current ?? createChatUuid();
    viewOnceIdempotencyKeyRef.current = idempotencyKey;
    setViewOnceOpening(true);
    let error: { message: string } | null;
    try {
      ({ error } = await supabase.rpc("open_free_view_once_attachment", {
        _attachment_id: attachment.id,
        _idempotency_key: idempotencyKey,
      }));
    } catch {
      toast.error("לא ניתן לפתוח את התמונה כרגע.");
      return;
    } finally {
      setViewOnceOpening(false);
    }
    if (error) {
      if (error.message.includes("view_once_already_opened")) {
        await refreshAccess();
      } else {
        toast.error("לא ניתן לפתוח את התמונה כרגע.");
      }
      return;
    }
    viewOnceIdempotencyKeyRef.current = null;
    await refreshAccess();
  };

  const openPaidAttachment = async () => {
    if (
      !canOpenLegacyPaid ||
      paidOpenPurchasing ||
      typeof access?.price_credits_snapshot !== "number"
    )
      return;
    const unconfirmedMessage = "לא ניתן לפתוח את התמונה כרגע.";
    const idempotencyKey = paidOpenIdempotencyKeyRef.current ?? createChatUuid();
    paidOpenIdempotencyKeyRef.current = idempotencyKey;
    setPaidOpenPurchasing(true);
    let rpcResponse: Awaited<ReturnType<typeof supabase.rpc>>;
    try {
      rpcResponse = await supabase.rpc("open_paid_message_attachment", {
        _accepted_price_credits: access.price_credits_snapshot,
        _attachment_id: attachment.id,
        _idempotency_key: idempotencyKey,
      });
    } catch {
      toast.error(unconfirmedMessage);
      return;
    } finally {
      setPaidOpenPurchasing(false);
    }
    const { data, error } = rpcResponse;
    if (error) {
      const message = error.message ?? "";
      const issue = writeIssue(message);
      if (issue) {
        toast.error(issue);
      } else if (message.includes("insufficient_credits")) {
        toast.error("אין מספיק קרדיטים לפתיחת התמונה.");
      } else if (message.includes("paid_image_requires_operator_context")) {
        toast.error("תמונה בתשלום זמינה רק לאחר שעובד הצטרף לשיחה.");
      } else if (message.includes("paid_image_open_rate_limited")) {
        toast.error("נפתחו יותר מדי ניסיונות. נסה שוב בעוד רגע.");
      } else {
        toast.error(unconfirmedMessage);
      }
      return;
    }

    const response = (data ?? {}) as {
      session_id?: unknown;
      balance?: unknown;
    };
    if (typeof response.balance === "number") onBalanceChange?.(response.balance);
    paidOpenSessionIdRef.current =
      typeof response.session_id === "string" ? response.session_id : null;
    paidOpenIdempotencyKeyRef.current = null;
    setPaidOpenConfirmOpen(false);
    await refreshAccess();
  };

  if (lockedDisabled) {
    return (
      <div className="mt-2 flex aspect-[4/3] w-full min-w-48 items-center justify-center rounded-md border border-border bg-muted/40 px-3 text-center text-xs text-muted-foreground">
        המדיה הנעולה אינה זמינה כרגע
      </div>
    );
  }

  if (isViewOnce && !canRenderViewOnce) {
    if (canOpenViewOnce) {
      return (
        <div className="mt-2 flex aspect-[4/3] w-full min-w-48 flex-col items-center justify-center gap-3 rounded-md border border-border bg-muted/30 px-4 text-center">
          <Eye className="h-5 w-5 text-muted-foreground" />
          <p className="text-sm font-medium">תמונה לצפייה חד-פעמית</p>
          <Button size="sm" onClick={() => void openViewOnce()} disabled={viewOnceOpening}>
            {viewOnceOpening && <LoaderCircle className="h-4 w-4 animate-spin" />}
            פתח תמונה
          </Button>
        </div>
      );
    }
    return (
      <div className="mt-2 flex aspect-[4/3] w-full min-w-48 flex-col items-center justify-center gap-2 rounded-md border border-border bg-muted/40 px-3 text-center text-xs text-muted-foreground">
        <Eye className="h-5 w-5" />
        התמונה כבר נצפתה
      </div>
    );
  }

  if (isPaidOpen && !canRenderPaid) {
    const price = access?.price_credits_snapshot;
    return (
      <AlertDialog open={paidOpenConfirmOpen} onOpenChange={setPaidOpenConfirmOpen}>
        <div className="mt-2 flex aspect-[4/3] w-full min-w-48 flex-col items-center justify-center gap-3 rounded-md border border-border bg-muted/30 px-4 text-center">
          <LockKeyhole className="h-5 w-5 text-muted-foreground" />
          <p className="text-sm font-medium">תמונה לפתיחה בתשלום</p>
          {typeof price === "number" && (
            <p className="text-xs text-muted-foreground">פתיחה אחת: {price} קרדיטים</p>
          )}
          <AlertDialogTrigger asChild>
            <Button size="sm" disabled={!canOpenLegacyPaid || paidOpenPurchasing}>
              {paidOpenPurchasing && <LoaderCircle className="h-4 w-4 animate-spin" />}
              פתח תמונה
            </Button>
          </AlertDialogTrigger>
        </div>
        <AlertDialogContent dir="rtl">
          <AlertDialogHeader>
            <AlertDialogTitle>לפתוח את התמונה?</AlertDialogTitle>
            <AlertDialogDescription>
              {typeof price === "number"
                ? `פתיחה זו תחייב ${price} קרדיטים ותאפשר צפייה קצרה אחת.`
                : "הפעולה תחייב קרדיטים לפי ההצעה שנשמרה."}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel disabled={paidOpenPurchasing}>ביטול</AlertDialogCancel>
            <AlertDialogAction
              onClick={() => void openPaidAttachment()}
              disabled={paidOpenPurchasing}
            >
              {paidOpenPurchasing && <LoaderCircle className="h-4 w-4 animate-spin" />}
              פתח תמונה
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    );
  }

  if (preview.status === "loading" || accessStatus === "loading") {
    return (
      <div
        className="mt-2 aspect-[4/3] w-full min-w-48 animate-pulse rounded-md bg-muted/60"
        role="status"
        aria-label="טוען תמונה"
      />
    );
  }

  if (preview.status === "error" || !preview.url || accessStatus === "error" || !access) {
    return (
      <div className="mt-2 flex aspect-[4/3] w-full min-w-48 items-center justify-center rounded-md border border-border bg-muted/40 px-3 text-center text-xs text-muted-foreground">
        המדיה אינה זמינה כרגע
      </div>
    );
  }

  return (
    <div className="mt-2">
      <img
        src={preview.url}
        alt="תמונה שנשלחה בצ'אט"
        className="aspect-[4/3] w-full min-w-48 rounded-md object-cover"
        loading="lazy"
        referrerPolicy="no-referrer"
        onError={preview.retryAfterImageError}
      />
      {isViewOnce && (
        <p className="mt-2 text-xs text-muted-foreground">
          {access?.render_state === "view_once_active"
            ? "התמונה זמינה למשך חלון הצפייה"
            : "תמונה לצפייה חד-פעמית"}
        </p>
      )}
      {isPaidOpen && (
        <p className="mt-2 text-xs text-muted-foreground">
          {access?.render_state === "paid_open_active"
            ? "התמונה זמינה למשך כמה שניות"
            : "תמונה לפתיחה בתשלום"}
        </p>
      )}
      {canUnlock && unlockPrice !== null && (
        <div className="mt-2 flex items-center justify-between gap-2 rounded-md border border-border bg-muted/30 p-2">
          <span className="flex items-center gap-1 text-xs text-muted-foreground">
            <LockKeyhole className="h-3.5 w-3.5" /> פתיחת התמונה: {unlockPrice} קרדיטים
          </span>
          <Button size="sm" onClick={() => void unlock()} disabled={unlocking}>
            {unlocking && <LoaderCircle className="h-4 w-4 animate-spin" />}
            פתח
          </Button>
        </div>
      )}
    </div>
  );
}
