import { useCallback, useEffect, useRef, useState } from "react";
import { Gift, LoaderCircle, LockKeyhole, Eye } from "lucide-react";
import { toast } from "sonner";
import { writeIssue } from "@/lib/write-contract";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogTitle } from "@/components/ui/dialog";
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
import { GiftAttachmentPreview } from "./GiftAttachmentPreview";
import type { MessageAttachmentAccess } from "@/hooks/useMessageAttachmentAccessMap";
import { useMessageAttachmentUrl } from "@/hooks/useMessageAttachmentUrl";
import { useConversationStickerViewUrl } from "@/hooks/useStickerViewUrl";
import type { StickerMessage } from "@/hooks/useStickerSend";
import { supabase } from "@/integrations/supabase/client";
import { createChatUuid } from "@/lib/chatUuid";

type Props = {
  attachmentId: string;
  access: MessageAttachmentAccess;
  accessGeneration: number;
  actorUserId?: string;
  conversationId?: string;
  refreshAccess: () => Promise<MessageAttachmentAccess | null>;
  onBalanceChange?: (balance: number) => void;
  onGiftSent?: (message: StickerMessage) => void;
};

const purchaseError = "לא התקבל אישור לרכישת המתנה. נסו שוב לבדיקת התוצאה.";
const openError = "המתנה שולמה. אפשר לנסות לפתוח שוב ללא חיוב נוסף.";

function GiftIcon({ conversationId, giftId }: { conversationId?: string; giftId: string }) {
  const icon = useConversationStickerViewUrl(conversationId ?? "", giftId, Boolean(conversationId));
  return icon.url ? (
    <img
      src={icon.url}
      alt=""
      className="size-7 object-contain"
      referrerPolicy="no-referrer"
      onError={icon.retryAfterImageError}
    />
  ) : (
    <Gift className="size-5" />
  );
}

// The signed URL is only requested inside the original server window. After it
// expires only the image already on screen can remain; never re-sign or cache it.
function GiftViewer({
  attachmentId,
  deadline,
  interrupted,
  onClose,
}: {
  attachmentId: string;
  deadline: number;
  interrupted: boolean;
  onClose: () => void;
}) {
  const [loaded, setLoaded] = useState(false);
  const image = useMessageAttachmentUrl(attachmentId, !interrupted || loaded);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    if (interrupted && !loaded) {
      onClose();
      return;
    }
    const timer = window.setTimeout(
      () => {
        if (!loaded) onClose();
      },
      Math.max(0, deadline - Date.now()),
    );
    const hidden = () => {
      if (document.hidden) onClose();
    };
    document.addEventListener("visibilitychange", hidden);
    window.addEventListener("pagehide", onClose);
    return () => {
      window.clearTimeout(timer);
      document.removeEventListener("visibilitychange", hidden);
      window.removeEventListener("pagehide", onClose);
    };
  }, [deadline, interrupted, loaded, onClose]);
  if (interrupted && !loaded) return null;
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <DialogContent
        dir="rtl"
        className="max-w-[min(92vw,42rem)] px-3 pb-3 pt-12"
        aria-describedby={undefined}
      >
        <DialogTitle className="sr-only">צפייה בתמונה</DialogTitle>
        {failed || image.status === "error" ? (
          <p role="alert">לא ניתן להציג את התמונה כרגע.</p>
        ) : image.url ? (
          <img
            src={image.url}
            alt="התמונה שנפתחה במתנה"
            className="max-h-[76dvh] w-full select-none rounded-md object-contain"
            referrerPolicy="no-referrer"
            draggable={false}
            onLoad={() => {
              if (Date.now() < deadline) setLoaded(true);
              else onClose();
            }}
            onError={() => {
              if (!loaded && !interrupted && Date.now() < deadline) image.retryAfterImageError();
              else setFailed(true);
            }}
          />
        ) : (
          <LoaderCircle className="mx-auto size-7 animate-spin" aria-label="טוען תמונה" />
        )}
      </DialogContent>
    </Dialog>
  );
}

export function GiftPhoto({
  attachmentId,
  access,
  accessGeneration,
  actorUserId,
  conversationId,
  refreshAccess,
  onBalanceChange,
  onGiftSent,
}: Props) {
  const [viewUntil, setViewUntil] = useState<number | null>(null);
  const [working, setWorking] = useState(false);
  const [expired, setExpired] = useState<number | null>(null);
  const [paidId, setPaidId] = useState<string | null>(null);
  const receiptKey = useRef<string | null>(null);
  const running = useRef(false);
  const mounted = useRef(true);
  const refresh = useRef(refreshAccess);
  refresh.current = refreshAccess;
  const deadline =
    access.render_state === "paid_open_active" ? Date.parse(access.session_expires_at ?? "") : NaN;
  const closeViewer = useCallback(() => setViewUntil(null), []);
  const giftId = access.required_gift_id;
  const price = access.required_gift_price_credits;
  const canPurchase =
    access.render_state === "gift_purchase_required" &&
    price !== null &&
    Number.isSafeInteger(price) &&
    price > 0;
  const name = access.required_gift_name || "המתנה שנבחרה";
  const purchased = access.available_purchase_id || paidId;
  const canResume = deadline > Date.now() && expired !== deadline;
  const slot = actorUserId ? `gift-purchase:${actorUserId}:${attachmentId}:${giftId}` : null;
  useEffect(() => {
    if (!slot || (!access.available_purchase_id && access.render_state !== "paid_open_active"))
      return;
    // A remount may discover the receipt before the original request resolves.
    receiptKey.current = null;
    try {
      sessionStorage.removeItem(slot);
    } catch {
      // Recovery still works through the server entitlement.
    }
  }, [access.available_purchase_id, access.render_state, slot]);

  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  useEffect(() => {
    // Only refresh after closing: a transient network failure must not
    // unmount an already loaded image during continuous viewing.
    if (viewUntil !== null || !Number.isFinite(deadline)) return;
    const timer = window.setTimeout(
      () => {
        setExpired(deadline);
        void refresh.current().catch(() => undefined);
      },
      Math.max(0, deadline - Date.now()),
    );
    return () => window.clearTimeout(timer);
  }, [deadline, viewUntil]);

  const open = async () => {
    if (running.current || !giftId) return;
    if (canResume) {
      if (Date.now() < deadline) setViewUntil(deadline);
      else void refresh.current().catch(() => undefined);
      return;
    }
    if (!purchased && !canPurchase) return;

    running.current = true;
    setWorking(true);
    let purchaseId = purchased;
    try {
      if (!purchaseId) {
        if (price === null) return;
        const key =
          receiptKey.current ?? (slot && sessionStorage.getItem(slot)) ?? createChatUuid();
        receiptKey.current = key;
        if (slot) sessionStorage.setItem(slot, key);
        const { data, error } = await supabase.rpc("purchase_attachment_gift", {
          _accepted_price_credits: price,
          _attachment_id: attachmentId,
          _gift_id: giftId,
          _idempotency_key: key,
        });
        if (!mounted.current) return;
        const receipt = data as {
          purchase_id?: unknown;
          balance?: unknown;
          message?: StickerMessage;
        } | null;
        if (error || typeof receipt?.purchase_id !== "string") {
          const issue = writeIssue(error?.message);
          if (issue) {
            toast.error(issue);
            return;
          }
          toast.error(
            error?.message?.includes("insufficient_credits")
              ? "אין מספיק קרדיטים לפתיחת התמונה."
              : error?.message?.includes("gift_does_not_unlock_attachment")
                ? "המתנה הזו אינה פותחת את התמונה."
                : purchaseError,
          );
          return;
        }
        purchaseId = receipt.purchase_id;
        setPaidId(purchaseId);
        receiptKey.current = null;
        try {
          if (slot && sessionStorage.getItem(slot) === key) sessionStorage.removeItem(slot);
        } catch {
          /* The server receipt is authoritative. */
        }
        if (typeof receipt.balance === "number") onBalanceChange?.(receipt.balance);
        if (receipt.message?.id && receipt.message.conversation_id === conversationId)
          onGiftSent?.(receipt.message);
      }
      // Each paid entitlement can open only once. Its own UUID is also a stable
      // opening request key across refreshes, independent of the purchase key.
      const { data, error } = await supabase.rpc("open_attachment_gift_purchase", {
        _attachment_id: attachmentId,
        _purchase_id: purchaseId,
        _idempotency_key: purchaseId,
      });
      if (error && !error.message.includes("gift_purchase_already_consumed")) throw error;
      if (!error && typeof (data as { session_id?: unknown } | null)?.session_id !== "string")
        throw new Error("missing_open_receipt");
      if (!mounted.current) return;
      const fresh = await refresh.current();
      if (!mounted.current) return;
      const until = Date.parse(fresh?.session_expires_at ?? "");
      if (
        fresh?.render_state === "paid_open_active" &&
        fresh.required_gift_id === giftId &&
        until > Date.now()
      ) {
        setPaidId(null);
        setViewUntil(until);
      } else if (fresh?.render_state === "gift_purchase_required") {
        setPaidId(null);
        toast.error("חלון הצפייה הסתיים.");
      } else toast.error(openError);
    } catch {
      if (!mounted.current) return;
      if (!purchaseId) {
        toast.error(purchaseError);
        return;
      }
      const current = await refresh.current().catch(() => null);
      if (!mounted.current) return;
      if (
        current?.render_state === "paid_open_active" ||
        current?.render_state === "gift_purchase_required"
      )
        setPaidId(null);
      toast.error(
        current?.render_state === "gift_purchase_required" ? "חלון הצפייה הסתיים." : openError,
      );
    } finally {
      running.current = false;
      if (mounted.current) setWorking(false);
    }
  };
  if (!giftId) return null;
  const preview = (
    <GiftAttachmentPreview
      attachmentId={attachmentId}
      enabled={canPurchase}
      accessGeneration={accessGeneration}
      className="absolute inset-0 size-full object-cover"
    />
  );
  const action =
    access.interrupted || (!canResume && Number.isFinite(deadline)) ? (
      <Button
        size="sm"
        disabled={working}
        onClick={() => void refresh.current().catch(() => toast.error("בדיקת הזכאות נכשלה."))}
      >
        בדיקת זכאות מחדש
      </Button>
    ) : canResume || purchased ? (
      <Button size="sm" onClick={() => void open()} disabled={working}>
        {working ? <LoaderCircle className="size-4 animate-spin" /> : <Eye className="size-4" />}פתח
        תמונה
      </Button>
    ) : (
      <AlertDialog>
        <AlertDialogTrigger asChild>
          <button
            type="button"
            aria-label="תמונה נעולה במתנה"
            className="relative flex aspect-[4/3] w-full min-w-44 overflow-hidden rounded-md bg-muted text-center text-sm disabled:opacity-60"
            disabled={working || !canPurchase}
          >
            {preview}
            <span className="relative flex w-full flex-col items-center justify-center gap-2 bg-black/60 p-3 text-white">
              {working ? (
                <LoaderCircle className="size-6 animate-spin" />
              ) : (
                <Gift className="size-6" />
              )}
              <span className="flex items-center gap-1 font-medium">
                <LockKeyhole className="size-4" />
                תמונה נעולה במתנה
              </span>
              {canPurchase && (
                <span className="text-xs [overflow-wrap:anywhere]">
                  {name} · {price} קרדיטים
                </span>
              )}
            </span>
          </button>
        </AlertDialogTrigger>
        <AlertDialogContent
          dir="rtl"
          className="max-h-[94dvh] max-w-[min(92vw,26rem)] overflow-y-auto"
        >
          <AlertDialogHeader className="sm:text-start">
            <AlertDialogTitle>תמונה נעולה במתנה</AlertDialogTitle>
            <AlertDialogDescription>
              המתנה {name} תישלח בצ׳אט והתמונה תיפתח מיד. אפשר להמשיך לצפות ברצף. לאחר סגירה אפשר
              לחזור לתמונה עד 60 שניות מהפתיחה הראשונה.
            </AlertDialogDescription>
          </AlertDialogHeader>
          <div className="relative grid aspect-[4/3] max-h-[42dvh] w-full place-items-center overflow-hidden rounded-md bg-muted p-2">
            {preview}
            <AlertDialogAction
              className="relative h-auto max-w-full whitespace-normal py-3 shadow-md"
              disabled={working || !canPurchase}
              onClick={() => void open()}
            >
              <GiftIcon conversationId={conversationId} giftId={giftId} />
              פתח תמונה ב־{price} קרדיטים
            </AlertDialogAction>
          </div>
          <AlertDialogFooter>
            <AlertDialogCancel disabled={working}>ביטול</AlertDialogCancel>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    );
  return (
    <div className="mt-2 text-center">
      {action}
      {viewUntil !== null && (
        <GiftViewer
          attachmentId={attachmentId}
          deadline={viewUntil}
          interrupted={access.interrupted === true}
          onClose={closeViewer}
        />
      )}
    </div>
  );
}
