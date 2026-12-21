import { useEffect, useRef, useState } from "react";
import { FunctionsHttpError } from "@supabase/supabase-js";
import { ImagePlus, LoaderCircle, RotateCcw } from "lucide-react";
import { toast } from "sonner";
import { MESSAGE_CREDITS, writeIssue } from "@/lib/write-contract";
import { Button } from "@/components/ui/button";
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip";
import { supabase } from "@/integrations/supabase/client";
import type { ChatMessageAttachment } from "@/components/chat/MessageAttachment";
import { signedMediaUploadUrl } from "@/lib/signed-browser-storage-url";
import { createChatUuid } from "@/lib/chatUuid";

const ACCEPTED_MEDIA_TYPES = new Set(["image/jpeg", "image/png", "image/webp"]);
const MAX_SOURCE_BYTES = 10 * 1024 * 1024;
const SEND_IMAGE_LABEL = `שליחת תמונה (${MESSAGE_CREDITS} קרדיטים)`;

type ClientMediaMessage = {
  id: string;
  conversation_id: string;
  sender_type: "client";
  sender_id: string;
  content: string;
  created_at: string;
  is_read: boolean;
  message_attachments: ChatMessageAttachment[];
};

type IntentResponse = { upload_id?: unknown; upload_url?: unknown };
type FinalizeResponse = {
  message?: unknown;
  attachment?: unknown;
  balance?: unknown;
};

type PendingFinalize = { uploadId: string; idempotencyKey: string; price: number };

type ClientMediaUploadButtonProps = {
  conversationId: string;
  identityKey: string;
  disabled?: boolean;
  onSent: (message: ClientMediaMessage, balance: number | null) => void;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object";
}

async function mediaErrorCode(error: unknown) {
  if (!(error instanceof FunctionsHttpError)) return;
  const response = error.context;
  if (!(response instanceof Response) || ![402, 409, 503].includes(response.status)) return;
  try {
    const body: unknown = await response.clone().json();
    if (isRecord(body) && typeof body.code === "string") return body.code;
  } catch {
    return;
  }
}

export function ClientMediaUploadButton({
  conversationId,
  identityKey,
  disabled = false,
  onSent,
}: ClientMediaUploadButtonProps) {
  const inputRef = useRef<HTMLInputElement>(null);
  const requestVersionRef = useRef(0);
  const [busy, setBusy] = useState(false);
  const [pendingFinalize, setPendingFinalize] = useState<PendingFinalize | null>(null);
  const [feedback, setFeedback] = useState("");

  useEffect(() => {
    requestVersionRef.current += 1;
    setBusy(false);
    setPendingFinalize(null);
    setFeedback("");
    if (inputRef.current) inputRef.current.value = "";
    return () => {
      requestVersionRef.current += 1;
    };
  }, [conversationId, identityKey]);

  const finalize = async (pending: PendingFinalize, requestVersion: number) => {
    const { data, error } = await supabase.functions
      .invoke("client-media-finalize", {
        body: {
          upload_id: pending.uploadId,
          idempotency_key: pending.idempotencyKey,
          accepted_price_credits: pending.price,
        },
      })
      .catch((error: unknown) => ({ data: null, error }));
    if (requestVersion !== requestVersionRef.current) return;
    const result = (data ?? {}) as FinalizeResponse;
    const message = isRecord(result.message) ? result.message : null;
    const attachment = isRecord(result.attachment) ? result.attachment : null;
    if (
      error ||
      !message ||
      typeof message.id !== "string" ||
      message.conversation_id !== conversationId ||
      message.sender_type !== "client" ||
      !attachment ||
      typeof attachment.id !== "string" ||
      attachment.message_id !== message.id
    ) {
      const code = await mediaErrorCode(error);
      if (requestVersion !== requestVersionRef.current) return;
      const issue = writeIssue(code);
      if (issue) {
        setPendingFinalize(null);
        setFeedback(issue);
        return;
      }
      setFeedback(
        code === "insufficient_credits"
          ? "אין מספיק קרדיטים לשליחת תמונה."
          : "לא התקבל אישור לשליחת התמונה. אין צורך להעלות אותה שוב.",
      );
      return;
    }

    setPendingFinalize(null);
    setFeedback("");
    onSent(
      {
        ...(message as Omit<ClientMediaMessage, "message_attachments">),
        message_attachments: [attachment as ChatMessageAttachment],
      },
      typeof result.balance === "number" ? result.balance : null,
    );
    toast.success("התמונה נשלחה וזמינה למשך 24 שעות");
  };

  const retryFinalize = async () => {
    if (!pendingFinalize || busy) return;
    const requestVersion = ++requestVersionRef.current;
    setBusy(true);
    setFeedback("");
    try {
      await finalize(pendingFinalize, requestVersion);
    } finally {
      if (requestVersion === requestVersionRef.current) setBusy(false);
    }
  };

  const uploadFile = async (file: File) => {
    if (busy || pendingFinalize) return;
    if (!ACCEPTED_MEDIA_TYPES.has(file.type) || file.size < 1 || file.size > MAX_SOURCE_BYTES) {
      toast.error("יש לבחור JPEG, PNG או WebP עד 10MB");
      return;
    }

    const requestVersion = ++requestVersionRef.current;
    setBusy(true);
    setFeedback("");
    try {
      const { data, error } = await supabase.functions.invoke("client-media-upload-intent", {
        body: {
          conversation_id: conversationId,
          content_type: file.type,
          accepted_price_credits: MESSAGE_CREDITS,
        },
      });
      if (requestVersion !== requestVersionRef.current) return;
      const intent = (data ?? {}) as IntentResponse;
      const uploadUrl = signedMediaUploadUrl(intent.upload_url, "client-media");
      if (error || typeof intent.upload_id !== "string" || !uploadUrl) {
        const issue = writeIssue(await mediaErrorCode(error));
        if (issue) {
          if (requestVersion === requestVersionRef.current) setFeedback(issue);
          return;
        }
        throw new Error("upload_intent_invalid");
      }

      const upload = await fetch(uploadUrl, {
        method: "PUT",
        redirect: "error",
        headers: { "Content-Type": file.type, "x-upsert": "false" },
        body: file,
      });
      if (requestVersion !== requestVersionRef.current) return;
      if (!upload.ok) throw new Error("source_upload_failed");

      const pending = {
        uploadId: intent.upload_id,
        idempotencyKey: createChatUuid(),
        price: MESSAGE_CREDITS,
      };
      setPendingFinalize(pending);
      await finalize(pending, requestVersion);
    } catch {
      if (requestVersion === requestVersionRef.current)
        setFeedback("העלאת התמונה נכשלה. אפשר לבחור אותה שוב.");
    } finally {
      if (requestVersion === requestVersionRef.current) {
        setBusy(false);
        if (inputRef.current) inputRef.current.value = "";
      }
    }
  };

  return (
    <>
      <input
        ref={inputRef}
        type="file"
        accept="image/jpeg,image/png,image/webp"
        className="hidden"
        aria-label="בחירת תמונה לשליחה"
        onChange={(event) => {
          const file = event.target.files?.[0];
          if (file) void uploadFile(file);
        }}
      />
      <Tooltip>
        <TooltipTrigger asChild>
          <Button
            type="button"
            variant="outline"
            size={pendingFinalize && !busy ? "sm" : "icon"}
            className={pendingFinalize && !busy ? "h-10 shrink-0" : "h-10 w-10 shrink-0"}
            disabled={disabled || busy}
            aria-busy={busy}
            onClick={() => (pendingFinalize ? void retryFinalize() : inputRef.current?.click())}
            aria-label={pendingFinalize ? "ניסיון נוסף להשלמת שליחת התמונה" : SEND_IMAGE_LABEL}
          >
            {busy ? (
              <LoaderCircle className="h-4 w-4 animate-spin" />
            ) : pendingFinalize ? (
              <>
                <RotateCcw className="h-4 w-4" />
                ניסיון חוזר
              </>
            ) : (
              <ImagePlus className="h-4 w-4" />
            )}
          </Button>
        </TooltipTrigger>
        <TooltipContent>{pendingFinalize ? "השלמת שליחה קודמת" : SEND_IMAGE_LABEL}</TooltipContent>
      </Tooltip>
      <p role="status" className="order-last w-full text-xs text-muted-foreground empty:sr-only">
        {busy ? (pendingFinalize ? "ממתינים לאישור השליחה…" : "התמונה עולה…") : feedback}
      </p>
    </>
  );
}
