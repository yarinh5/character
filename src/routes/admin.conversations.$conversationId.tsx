import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useEffect, useId, useMemo, useRef, useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { StatusBadge } from "@/components/admin/AdminLayout";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Textarea } from "@/components/ui/textarea";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { toast } from "sonner";
import { ArrowRight, FileText, ImagePlus, Info, Send, Smile } from "lucide-react";
import { useAuth } from "@/lib/auth";
import { createChatUuid } from "@/lib/chatUuid";
import { useActiveConversation } from "@/lib/activeConversation";
import { markConversationRead } from "@/lib/readStates";
import { ChatAvatar } from "@/components/common/ChatAvatar";
import { MessageAttachment, type ChatMessageAttachment } from "@/components/chat/MessageAttachment";
import {
  MessageSticker,
  StickerHydrationPlaceholder,
  type ChatMessageSticker,
} from "@/components/chat/MessageSticker";
import { StickerPicker } from "@/components/chat/StickerPicker";
import { OperatorMediaPicker } from "@/components/operator/OperatorMediaPicker";
import type { StickerSendResult } from "@/hooks/useStickerSend";
import { useMessageAttachmentAccessMap } from "@/hooks/useMessageAttachmentAccessMap";
import {
  getOldestMessageCursor,
  isNearScrollBottom,
  mergeMessagesById,
  MESSAGE_PAGE_SIZE,
  latestHandlingSequence,
  latestDisplayedMessageId,
  sortMessagesAsc,
} from "@/lib/messagePagination";

export const Route = createFileRoute("/admin/conversations/$conversationId")({
  component: ConvView,
});

type ConversationLockState = {
  expires_at: string;
  released_at: string | null;
};

type AvailableOperator = {
  availability_status: string | null;
  full_name: string | null;
  id: string;
  is_active: boolean;
};

type CharacterOperatorAssignment = {
  operator_id: string;
  operators: AvailableOperator | null;
};

function isActiveConversationLock(lock: ConversationLockState | null | undefined) {
  return !!lock && !lock.released_at && new Date(lock.expires_at).getTime() > Date.now();
}

type AdminMessage = {
  handling_sequence?: number | null;
  id: string;
  content: string;
  sender_type: string;
  sender_id: string | null;
  operator_id: string | null;
  created_at: string;
  is_read: boolean;
  operators?: { full_name: string | null; user_id?: string | null } | null;
  message_attachments?: MessageAttachmentData[];
  message_stickers?: MessageStickerData | null;
};

const adminMessageColumns =
  "id, content, sender_type, sender_id, operator_id, created_at, handling_sequence, is_read, operators(full_name, user_id), message_attachments(id, message_id, kind, position, caption, metadata, created_at), message_stickers(id, message_id, sticker_id, sticker_name_snapshot, collection_name_snapshot, created_at)";

function conversationMessages(conversationId: string) {
  return supabase
    .from("messages")
    .select(adminMessageColumns)
    .eq("conversation_id", conversationId);
}

type MessageAttachmentData = ChatMessageAttachment;
type MessageStickerData = ChatMessageSticker;

function ConversationDeletionRequest({ conversationId }: { conversationId: string }) {
  const reasonId = useId();
  const [reason, setReason] = useState("");
  const [requesting, setRequesting] = useState(false);
  const [pending, setPending] = useState<{ key: string; reason: string } | null>(null);
  const inFlight = useRef(false);
  const active = useRef(false);

  useEffect(() => {
    active.current = true;
    return () => {
      active.current = false;
    };
  }, []);

  const submit = async () => {
    if (inFlight.current || reason.trim().length < 3) return;
    const intent = pending ?? { key: createChatUuid(), reason: reason.trim() };
    const unconfirmed = "לא התקבל אישור לבקשת המחיקה. אפשר לנסות שוב עם אותה הסיבה.";
    inFlight.current = true;
    setRequesting(true);
    setPending(intent);
    try {
      const { data, error } = await supabase.rpc("request_conversation_deletion", {
        _conversation_id: conversationId,
        _reason: intent.reason,
        _idempotency_key: intent.key,
        _confirmed: true,
      });
      if (!active.current) return;
      const request = data?.[0];
      if (
        error ||
        !request ||
        typeof request.id !== "string" ||
        typeof request.requested_at !== "string" ||
        ![
          "access_blocked",
          "blocked_retention",
          "ready_for_deletion",
          "processing",
          "active_system_completed",
          "completed",
          "failed",
        ].includes(request.status)
      ) {
        toast.error(unconfirmed);
        return;
      }

      setPending(null);
      setReason("");
      toast.success(
        request.status === "access_blocked"
          ? "הגישה הרגילה לשיחה נחסמה. המחיקה הפיזית עדיין תלויה בכל שלבי השרת."
          : request.status === "blocked_retention"
            ? "בקשת המחיקה תועדה וממתינה להכרעת שימור. תוכן לא נמחק."
            : "בקשת המחיקה תועדה. השלמתה תלויה בכל שלבי השרת.",
      );
    } catch {
      if (active.current) toast.error(unconfirmed);
    } finally {
      inFlight.current = false;
      if (active.current) setRequesting(false);
    }
  };

  return (
    <div className="rounded-lg border border-destructive/30 p-3">
      <label htmlFor={reasonId} className="text-xs font-medium text-destructive">
        בקשת מחיקת שיחה מלאה
      </label>
      <p className="mt-1 text-xs text-muted-foreground">
        זו אינה סגירת שיחה. הבקשה מתועדת בלבד עד שמדיניות השימור וכל שלבי המחיקה מאושרים ומושלמים.
      </p>
      <Textarea
        id={reasonId}
        className="mb-2 mt-2 min-h-20"
        value={reason}
        onChange={(event) => setReason(event.target.value)}
        placeholder="סיבה מפורשת לבקשת המחיקה"
        maxLength={500}
        disabled={requesting || pending !== null}
      />
      <Button
        type="button"
        variant="destructive"
        size="sm"
        onClick={() => void submit()}
        disabled={requesting || reason.trim().length < 3}
      >
        {requesting ? "מתעד בקשה…" : "אישור ותיעוד בקשת מחיקה"}
      </Button>
    </div>
  );
}

function ConvView() {
  const { conversationId } = Route.useParams();
  const { user } = useAuth();
  return (
    <AdminConversation
      key={JSON.stringify([conversationId, user?.id])}
      conversationId={conversationId}
    />
  );
}

function AdminConversation({ conversationId }: { conversationId: string }) {
  const qc = useQueryClient();
  const navigate = useNavigate();
  const scrollRef = useRef<HTMLDivElement>(null);
  const { user } = useAuth();
  const [noteInput, setNoteInput] = useState("");
  const [customerInfoInput, setCustomerInfoInput] = useState("");
  const [messageInput, setMessageInput] = useState("");
  const [savingNote, setSavingNote] = useState(false);
  const [savingCustomerInfo, setSavingCustomerInfo] = useState(false);
  const [sendingMessage, setSendingMessage] = useState(false);
  const [takingConversation, setTakingConversation] = useState(false);
  const pendingText = useRef<{ content: string; cycle: string; key: string } | null>(null);
  const [reassignReason, setReassignReason] = useState("");
  const [mediaPickerOpen, setMediaPickerOpen] = useState(false);
  const mediaPickerOpener = useRef<HTMLButtonElement>(null);
  const [stickerPickerOpen, setStickerPickerOpen] = useState(false);
  const [messages, setMessages] = useState<AdminMessage[]>([]);
  const [adminOperatorUserIds, setAdminOperatorUserIds] = useState<string[]>([]);
  const [loadingOlderMessages, setLoadingOlderMessages] = useState(false);
  const [hasOlderMessages, setHasOlderMessages] = useState(false);
  const initialScrollDoneRef = useRef(false);
  const shouldStickToBottomRef = useRef(true);
  const loadingOlderRef = useRef(false);
  const olderPageCursorRef = useRef<ReturnType<typeof getOldestMessageCursor>>(null);
  const messageRequestVersionRef = useRef(0);
  const attachmentIds = useMemo(
    () =>
      [
        ...new Set(
          messages
            .flatMap((message) => message.message_attachments ?? [])
            .filter((attachment) => attachment.kind === "image")
            .map((attachment) => attachment.id),
        ),
      ].sort(),
    [messages],
  );
  const attachmentAccess = useMessageAttachmentAccessMap(attachmentIds);
  useActiveConversation(conversationId, "admin");

  const hydrateMessageDecorations = async (message: AdminMessage) => {
    const [{ data: attachments }, { data: stickers }] = await Promise.all([
      supabase
        .from("message_attachments")
        .select("id, message_id, kind, position, caption, metadata, created_at")
        .eq("message_id", message.id)
        .order("position", { ascending: true }),
      supabase
        .from("message_stickers")
        .select(
          "id, message_id, sticker_id, sticker_name_snapshot, collection_name_snapshot, created_at",
        )
        .eq("message_id", message.id),
    ]);

    return {
      ...message,
      message_attachments: (attachments ?? []) as MessageAttachmentData[],
      message_stickers: (stickers?.[0] ?? null) as MessageStickerData | null,
    };
  };

  const loadOlderMessages = async () => {
    if (loadingOlderRef.current || !hasOlderMessages) return;
    const container = scrollRef.current;
    const before = olderPageCursorRef.current;
    if (!before || !container) return;

    const requestVersion = messageRequestVersionRef.current;
    loadingOlderRef.current = true;
    setLoadingOlderMessages(true);
    const previousHeight = container.scrollHeight;
    const previousTop = container.scrollTop;
    const { data, error } = await conversationMessages(conversationId)
      .or(
        `created_at.lt.${before.created_at},and(created_at.eq.${before.created_at},id.lt.${before.id})`,
      )
      .order("created_at", { ascending: false })
      .order("id", { ascending: false })
      .limit(MESSAGE_PAGE_SIZE);

    if (requestVersion !== messageRequestVersionRef.current) return;
    setLoadingOlderMessages(false);

    if (error) {
      loadingOlderRef.current = false;
      toast.error("טעינת הודעות ישנות נכשלה");
      return;
    }

    const olderMessages = sortMessagesAsc((data ?? []) as AdminMessage[]);
    if (olderMessages.length) olderPageCursorRef.current = getOldestMessageCursor(olderMessages);
    setHasOlderMessages(olderMessages.length === MESSAGE_PAGE_SIZE);
    setMessages((prev) => mergeMessagesById(olderMessages, prev));
    window.requestAnimationFrame(() => {
      if (requestVersion !== messageRequestVersionRef.current) return;
      if (scrollRef.current) {
        scrollRef.current.scrollTop = scrollRef.current.scrollHeight - previousHeight + previousTop;
      }
      loadingOlderRef.current = false;
    });
  };

  const { data, isLoading } = useQuery({
    queryKey: ["admin-conv", conversationId, user?.id],
    queryFn: async () => {
      const { data: conv, error } = await supabase
        .from("conversations")
        .select(
          "id, status, client_id, character_id, assigned_operator_id, inactivity_expires_at, late_claim_expires_at, characters(id, name, avatar_url), operators(id, full_name)",
        )
        .eq("id", conversationId)
        .single();
      if (error) throw error;

      const [
        { data: client },
        { data: cprof },
        { data: notes },
        { data: customerInfo },
        { data: reports },
        { data: charOps },
        { data: currentOperator },
        { data: settings },
        { data: lock },
      ] = await Promise.all([
        supabase
          .from("profiles")
          .select("display_name, email, status, avatar_url")
          .eq("user_id", conv.client_id)
          .maybeSingle(),
        supabase
          .from("client_profiles")
          .select("age, gender, interests")
          .eq("user_id", conv.client_id)
          .maybeSingle(),
        supabase
          .from("internal_notes")
          .select("id, note, created_at, operator_id, operators(full_name)")
          .eq("conversation_id", conversationId)
          .order("created_at", { ascending: false }),
        supabase
          .from("customer_info_entries")
          .select("id, content, created_at, operator_id, created_by_user_id, operators(full_name)")
          .eq("client_id", conv.client_id)
          .order("created_at", { ascending: false }),
        supabase
          .from("reports")
          .select("id, reason, status, created_at")
          .eq("conversation_id", conversationId),
        supabase
          .from("character_operator_assignments")
          .select("operator_id, operators(id, full_name, is_active, availability_status)")
          .eq("character_id", conv.character_id),
        user?.id
          ? supabase.from("operators").select("id, full_name").eq("user_id", user.id).maybeSingle()
          : Promise.resolve({ data: null }),
        supabase
          .from("system_settings")
          .select("key, value")
          .in("key", ["concurrency_mode", "lock_timeout_minutes"]),
        supabase
          .from("conversation_locks")
          .select(
            "conversation_id, locked_by_operator_id, locked_by_user_id, locked_at, last_activity_at, expires_at, released_at, release_reason, operators!conversation_locks_locked_by_operator_id_fkey(full_name)",
          )
          .eq("conversation_id", conversationId)
          .maybeSingle(),
      ]);
      const assignments = (charOps ?? []) as CharacterOperatorAssignment[];
      const settingsMap = new Map((settings ?? []).map((setting) => [setting.key, setting.value]));
      const mode = settingsMap.get("concurrency_mode");
      const timeout = settingsMap.get("lock_timeout_minutes");
      const responsibility =
        currentOperator && conv.assigned_operator_id === currentOperator.id
          ? await supabase.rpc("get_operator_conversation_responsibility", {
              _conversation_id: conversationId,
            })
          : null;
      const ownedCycleId =
        responsibility?.data?.[0]?.state === "mine" ? responsibility.data[0].cycle_id : null;
      return {
        conv,
        ownedCycleId,
        client,
        cprof,
        notes: notes ?? [],
        customerInfo: customerInfo ?? [],
        reports: reports ?? [],
        currentOperator,
        concurrencyMode: mode === "warning" || mode === "lock" ? mode : "open",
        lockTimeoutMinutes: typeof timeout === "number" ? timeout : 10,
        lock: lock ?? null,
        availableOps: assignments
          .map((assignment) => assignment.operators)
          .filter((operator): operator is AvailableOperator => Boolean(operator?.is_active)),
      };
    },
  });

  useEffect(() => {
    const requestVersion = ++messageRequestVersionRef.current;
    olderPageCursorRef.current = null;
    let disposed = false;
    let initialized = false;
    let syncing = false;
    let requested = false;
    let retryTimer: ReturnType<typeof setTimeout> | undefined;
    let checkpoint = 0;
    let joined = false;

    const mergePage = (page: AdminMessage[]) => {
      setMessages((current) => mergeMessagesById(page, current));
      const userIds = [...new Set(page.flatMap((message) => message.operators?.user_id ?? []))];
      if (userIds.length) {
        void supabase
          .from("user_roles")
          .select("user_id")
          .in("user_id", userIds)
          .eq("role", "admin")
          .then(({ data: roles }) => {
            if (!disposed)
              setAdminOperatorUserIds((current) => [
                ...new Set([...current, ...(roles ?? []).map((role) => role.user_id)]),
              ]);
          });
      }
    };

    // Only pages read from Postgres advance this cursor. An insert delivered during
    // a disconnect/rejoin cannot skip the undelivered rows before it.
    const synchronize = async () => {
      requested = true;
      if (syncing) return;
      clearTimeout(retryTimer);
      retryTimer = undefined;
      syncing = true;
      try {
        while (requested && !disposed) {
          requested = false;
          if (!initialized) {
            const { data, error } = await conversationMessages(conversationId)
              .order("created_at", { ascending: false })
              .order("id", { ascending: false })
              .limit(MESSAGE_PAGE_SIZE);
            if (disposed) return;
            if (error) throw error;
            const page = (data ?? []) as AdminMessage[];
            mergePage(page);
            checkpoint = latestHandlingSequence(page);
            olderPageCursorRef.current = getOldestMessageCursor(sortMessagesAsc(page));
            setHasOlderMessages(page.length === MESSAGE_PAGE_SIZE);
            initialized = true;
            const displayedMarker = latestDisplayedMessageId(page);
            if (displayedMarker)
              void markConversationRead(conversationId, "admin", displayedMarker);
          } else {
            let more = true;
            while (more && !disposed) {
              const { data, error } = await conversationMessages(conversationId)
                .gt("handling_sequence", checkpoint)
                .order("handling_sequence", { ascending: true })
                .limit(MESSAGE_PAGE_SIZE);
              if (disposed) return;
              if (error) throw error;
              const page = (data ?? []) as AdminMessage[];
              if (page.length) {
                mergePage(page);
                if (page.some((row) => row.sender_type === "client"))
                  void markConversationRead(conversationId, "admin", page.at(-1)!.id);
                checkpoint = latestHandlingSequence(page);
              }
              more = page.length === MESSAGE_PAGE_SIZE;
            }
          }
        }
      } catch {
        if (!disposed) {
          requested = true;
          toast.error("טעינת הודעות נכשלה");
          retryTimer = setTimeout(() => void synchronize(), 1000);
        }
      } finally {
        syncing = false;
        if (requested && !disposed && !retryTimer) void synchronize();
      }
    };
    void synchronize();

    const ch = supabase
      .channel(`admin-conv-${conversationId}`)
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "messages",
          filter: `conversation_id=eq.${conversationId}`,
        },
        (payload) => {
          if (disposed || payload.eventType === "DELETE") return;
          const nextMessage = payload.new as AdminMessage;
          shouldStickToBottomRef.current = isNearScrollBottom(scrollRef.current);
          if (payload.eventType === "UPDATE") {
            if (requestVersion !== messageRequestVersionRef.current) return;
            setMessages((prev) =>
              prev.map((message) =>
                message.id === nextMessage.id ? { ...message, ...nextMessage } : message,
              ),
            );
            return;
          }
          if (payload.eventType === "INSERT" && nextMessage.sender_type === "client") {
            void markConversationRead(conversationId, "admin", nextMessage.id);
          }
          if (nextMessage.operator_id) {
            supabase
              .from("operators")
              .select("full_name, user_id")
              .eq("id", nextMessage.operator_id)
              .maybeSingle()
              .then(async ({ data: operatorData }) => {
                if (requestVersion !== messageRequestVersionRef.current) return;
                if (operatorData?.user_id) {
                  const { data: adminRole } = await supabase
                    .from("user_roles")
                    .select("user_id")
                    .eq("user_id", operatorData.user_id)
                    .eq("role", "admin")
                    .maybeSingle();
                  if (requestVersion !== messageRequestVersionRef.current) return;
                  if (adminRole) {
                    setAdminOperatorUserIds((prev) =>
                      prev.includes(adminRole.user_id) ? prev : [...prev, adminRole.user_id],
                    );
                  }
                }
                const hydrated = {
                  ...nextMessage,
                  operators: operatorData
                    ? { full_name: operatorData.full_name, user_id: operatorData.user_id }
                    : null,
                };
                if (requestVersion !== messageRequestVersionRef.current) return;
                setMessages((prev) => mergeMessagesById(prev, [hydrated]));
                void hydrateMessageDecorations(hydrated).then((attachmentHydrated) => {
                  if (requestVersion !== messageRequestVersionRef.current) return;
                  setMessages((prev) => mergeMessagesById(prev, [attachmentHydrated]));
                });
              });
          } else {
            if (requestVersion !== messageRequestVersionRef.current) return;
            setMessages((prev) => mergeMessagesById(prev, [nextMessage]));
            void hydrateMessageDecorations(nextMessage).then((hydrated) => {
              if (requestVersion !== messageRequestVersionRef.current) return;
              setMessages((prev) => mergeMessagesById(prev, [hydrated]));
            });
          }
        },
      )
      .on("system", {}, (event: { extension?: string; status?: string }) => {
        if (!disposed && joined && event.extension === "postgres_changes" && event.status === "ok")
          void synchronize();
      })
      .subscribe((status) => {
        joined = status === "SUBSCRIBED";
        if (!disposed && joined) void synchronize();
      });
    return () => {
      disposed = true;
      clearTimeout(retryTimer);
      messageRequestVersionRef.current += 1;
      void supabase.removeChannel(ch);
    };
  }, [conversationId]);

  useEffect(() => {
    const ch = supabase
      .channel(`admin-conv-details-${conversationId}`)
      .on(
        "postgres_changes",
        { event: "*", schema: "public", table: "conversations", filter: `id=eq.${conversationId}` },
        () => qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] }),
      )
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "conversation_locks",
          filter: `conversation_id=eq.${conversationId}`,
        },
        () => qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] }),
      )
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "internal_notes",
          filter: `conversation_id=eq.${conversationId}`,
        },
        () => qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] }),
      )
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "customer_info_entries",
          filter: data?.conv.client_id ? `client_id=eq.${data.conv.client_id}` : undefined,
        },
        () => qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] }),
      )
      .subscribe();
    return () => {
      supabase.removeChannel(ch);
    };
  }, [conversationId, data?.conv.client_id, qc]);

  useEffect(() => {
    if (!scrollRef.current || loadingOlderRef.current) return;
    if (!initialScrollDoneRef.current) {
      scrollRef.current.scrollTo({ top: scrollRef.current.scrollHeight });
      initialScrollDoneRef.current = true;
      return;
    }
    if (shouldStickToBottomRef.current) {
      scrollRef.current.scrollTo({ top: scrollRef.current.scrollHeight, behavior: "smooth" });
    }
  }, [messages.length]);

  const reassign = async (opId: string, enteredReason: string) => {
    const reason = enteredReason.trim();
    if (reason.length < 3) {
      toast.error("יש להזין סיבה להעברת הטיפול.");
      return;
    }
    const { data: receipt, error } = await supabase.rpc("admin_reassign_conversation", {
      _conversation_id: conversationId,
      _operator_id: opId,
      _reason: reason,
    });
    if (error) {
      toast.error("עדכון שיוך legacy נכשל: " + error.message);
      return;
    }
    const transfer = receipt as {
      conversation_id?: string;
      cycle_id?: string;
      operator_id?: string;
    } | null;
    if (
      transfer?.conversation_id !== conversationId ||
      transfer.operator_id !== opId ||
      !transfer.cycle_id
    ) {
      toast.error("לא התקבל אישור להעברת הטיפול");
      return;
    }
    qc.setQueryData<typeof data>(
      ["admin-conv", conversationId, user?.id],
      (current) =>
        current && {
          ...current,
          conv: { ...current.conv, assigned_operator_id: opId },
          ownedCycleId: opId === current.currentOperator?.id ? transfer.cycle_id! : null,
        },
    );
    setReassignReason("");
    toast.success("הטיפול הועבר ותועד");
    qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] });
  };

  const takeConversation = async () => {
    if (!user?.id || takingConversation || data?.conv.status === "closed") return;
    setTakingConversation(true);
    try {
      const { data: receipt, error } = await supabase.rpc("admin_take_conversation", {
        _conversation_id: conversationId,
      });
      if (error) {
        toast.error("לא ניתן לקחת את הטיפול: " + error.message);
        return;
      }
      const takeover = receipt as {
        conversation_id?: string;
        cycle_id?: string;
        operator_id?: string;
        operator_name?: string;
        inactivity_expires_at?: string | null;
        late_claim_expires_at?: string | null;
      } | null;
      if (
        takeover?.conversation_id !== conversationId ||
        !takeover.cycle_id ||
        !takeover.operator_id ||
        !takeover.operator_name ||
        !Number.isFinite(
          Date.parse(takeover.late_claim_expires_at ?? takeover.inactivity_expires_at ?? ""),
        )
      ) {
        toast.error("לא התקבל אישור ללקיחת הטיפול");
        return;
      }
      const { operator_id, operator_name, cycle_id, inactivity_expires_at, late_claim_expires_at } =
        takeover;
      setClock(Date.now());
      qc.setQueryData<typeof data>(
        ["admin-conv", conversationId, user.id],
        (current) =>
          current && {
            ...current,
            conv: {
              ...current.conv,
              status: "open",
              assigned_operator_id: operator_id,
              inactivity_expires_at: inactivity_expires_at ?? null,
              late_claim_expires_at: late_claim_expires_at ?? null,
              operators: { id: operator_id, full_name: operator_name },
            },
            currentOperator: { id: operator_id, full_name: operator_name },
            ownedCycleId: cycle_id,
            lock: null,
          },
      );
      toast.success("הטיפול בשיחה הועבר אליך");
      void qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] });
    } finally {
      setTakingConversation(false);
    }
  };

  const setStatus = async (status: string) => {
    const { error } = await supabase.rpc("admin_set_conversation_status", {
      _conversation_id: conversationId,
      _status: status as "open" | "waiting" | "answered" | "closed" | "reported",
    });
    if (error) {
      toast.error("עדכון נכשל");
      return;
    }
    toast.success("סטטוס עודכן");
    qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] });
  };

  const sendMessage = async () => {
    const content = messageInput.trim();
    if (!content || sendingMessage || !data?.ownedCycleId) return;
    if (content.length > 2000) {
      toast.error("ההודעה ארוכה מדי");
      return;
    }

    const cycle = data.ownedCycleId;
    if (pendingText.current?.content !== content || pendingText.current?.cycle !== cycle) {
      pendingText.current = { content, cycle, key: createChatUuid() };
    }
    const version = messageRequestVersionRef.current;
    setSendingMessage(true);
    try {
      const { data: result, error } = await supabase.rpc("send_operator_message", {
        _conversation_id: conversationId,
        _content: content,
        _expected_cycle_id: cycle,
        _idempotency_key: pendingText.current.key,
      });
      if (messageRequestVersionRef.current !== version) return;

      if (error) {
        if (error.message.includes("operator_record_required")) {
          toast.error("זהות הטיפול לא נמצאה. יש לקחת את השיחה מחדש.");
          return;
        }
        if (error.message.includes("operator_not_assigned_to_character")) {
          toast.error("האדמין לא משויך לדמות של השיחה");
          return;
        }
        if (error.message.includes("conversation_locked_by_other_operator")) {
          toast.error("השיחה נעולה כרגע לעובד אחר");
          return;
        }
        if (error.message.includes("conversation_closed")) {
          toast.error("השיחה סגורה. פתח אותה מחדש כדי לענות");
          return;
        }
        void qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] });
        toast.error("שליחת ההודעה נכשלה");
        return;
      }

      const receipt = result as { message?: AdminMessage; cycle_id?: string } | null;
      if (receipt?.cycle_id !== cycle || !receipt.message?.id) {
        toast.error("לא התקבל אישור לשליחה. אפשר לנסות שוב עם אותה הודעה.");
        return;
      }
      const message = receipt.message;
      shouldStickToBottomRef.current = true;
      setMessages((prev) =>
        mergeMessagesById(prev, [
          {
            ...message,
            operators: data.currentOperator
              ? { full_name: data.currentOperator.full_name, user_id: user?.id ?? null }
              : null,
          },
        ]),
      );
      pendingText.current = null;
      setMessageInput((draft) => (draft.trim() === content ? "" : draft));
    } catch {
      if (messageRequestVersionRef.current === version)
        toast.error("לא התקבל אישור לשליחה. אפשר לנסות שוב עם אותה הודעה.");
    } finally {
      if (messageRequestVersionRef.current === version) setSendingMessage(false);
    }
  };

  const handleStickerSent = (result: StickerSendResult) => {
    if (!result.message) return;
    shouldStickToBottomRef.current = true;
    setMessages((current) =>
      mergeMessagesById(current, [
        {
          ...(result.message as unknown as AdminMessage),
          operator_id: data?.currentOperator?.id ?? null,
          operators: data?.currentOperator
            ? { full_name: data.currentOperator.full_name, user_id: user?.id ?? null }
            : null,
          message_stickers: result.message_sticker ?? null,
        },
      ]),
    );
  };

  const saveNote = async () => {
    const text = noteInput.trim();
    if (!text || savingNote) return;
    setSavingNote(true);
    const { error } = await supabase.rpc("admin_add_conversation_note", {
      _conversation_id: conversationId,
      _note: text,
    });
    setSavingNote(false);
    if (error) {
      toast.error("שמירת הערה נכשלה");
      return;
    }
    setNoteInput("");
    toast.success("הערה נשמרה");
    qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] });
  };

  const saveCustomerInfo = async () => {
    const text = customerInfoInput.trim();
    if (!text || savingCustomerInfo || !user || !data) return;
    if (!data.currentOperator?.id) {
      toast.error("כדי לשמור מידע לקוח צריך רשומת עובד פעילה לאדמין הזה.");
      return;
    }
    setSavingCustomerInfo(true);
    const { error } = await supabase.rpc("admin_add_customer_info_entry", {
      _conversation_id: conversationId,
      _content: text,
    });
    setSavingCustomerInfo(false);
    if (error) {
      toast.error("שמירת מידע לקוח נכשלה");
      return;
    }
    setCustomerInfoInput("");
    toast.success("מידע הלקוח נשמר");
    qc.invalidateQueries({ queryKey: ["admin-conv", conversationId] });
  };

  const deadline = data?.conv.late_claim_expires_at ?? data?.conv.inactivity_expires_at;
  const [clock, setClock] = useState(Date.now);
  useEffect(() => {
    if (!deadline || !data?.ownedCycleId) return;
    const timer = window.setTimeout(
      () => setClock(Date.now()),
      Math.max(0, Date.parse(deadline) - Date.now() + 1),
    );
    return () => window.clearTimeout(timer);
  }, [deadline, data?.ownedCycleId]);

  if (isLoading || !data) {
    return (
      <div className="p-8 max-w-6xl mx-auto">
        <Skeleton className="h-96" />
      </div>
    );
  }

  const activeLock = isActiveConversationLock(data.lock) ? data.lock : null;
  const lockHeldByOther =
    data.concurrencyMode === "lock" &&
    activeLock &&
    data.currentOperator?.id &&
    activeLock.locked_by_operator_id !== data.currentOperator.id;
  const ownedCycleId =
    data.ownedCycleId && deadline && Date.parse(deadline) > clock ? data.ownedCycleId : null;
  const composerDisabled =
    sendingMessage || !ownedCycleId || Boolean(lockHeldByOther) || data.conv.status === "closed";
  const canSendMedia =
    Boolean(data.conv.inactivity_expires_at) &&
    data.availableOps.some((operator) => operator.id === data.currentOperator?.id);

  return (
    <div className="max-w-6xl mx-auto p-4 md:p-6" dir="rtl">
      <div className="flex items-center gap-3 mb-4">
        <Button variant="ghost" size="sm" onClick={() => navigate({ to: "/admin/conversations" })}>
          <ArrowRight className="h-4 w-4 ml-1" /> חזרה
        </Button>
      </div>

      <div className="grid grid-cols-1 lg:grid-cols-3 gap-4">
        <Card className="lg:col-span-2">
          <CardHeader className="border-b">
            <div className="flex items-center justify-between flex-wrap gap-2">
              <div className="flex items-center gap-3">
                <div className="h-10 w-10 rounded-full bg-muted overflow-hidden">
                  {data.conv.characters?.avatar_url ? (
                    <img
                      src={data.conv.characters.avatar_url}
                      alt=""
                      className="h-full w-full object-cover"
                    />
                  ) : (
                    <div className="h-full w-full flex items-center justify-center font-semibold">
                      {data.conv.characters?.name?.[0]}
                    </div>
                  )}
                </div>
                <div>
                  <CardTitle className="text-base">{data.conv.characters?.name}</CardTitle>
                  <div className="text-xs text-muted-foreground">
                    Shared Inbox לפי שיוך לדמות
                    {data.conv.operators?.full_name
                      ? ` · legacy: ${data.conv.operators.full_name}`
                      : ""}
                  </div>
                </div>
              </div>
              <StatusBadge status={data.conv.status} />
            </div>
          </CardHeader>
          <CardContent className="p-0">
            <div
              ref={scrollRef}
              onScroll={(event) => {
                const target = event.currentTarget;
                shouldStickToBottomRef.current = isNearScrollBottom(target);
                if (target.scrollTop < 80) void loadOlderMessages();
              }}
              className="h-[55vh] overflow-y-auto p-4 space-y-2 bg-background/50"
            >
              {hasOlderMessages && (
                <div className="flex justify-center py-1">
                  <Button
                    type="button"
                    variant="ghost"
                    size="sm"
                    onClick={() => void loadOlderMessages()}
                    disabled={loadingOlderMessages}
                    className="text-xs"
                  >
                    {loadingOlderMessages ? "טוען הודעות ישנות..." : "טען הודעות ישנות"}
                  </Button>
                </div>
              )}
              {messages.length === 0 && (
                <p className="text-sm text-center text-muted-foreground py-8">אין הודעות</p>
              )}
              {messages.map((m) => {
                const isClientMessage = m.sender_type === "client";
                const hasAttachments = (m.message_attachments?.length ?? 0) > 0;
                const hasStickers = !!m.message_stickers;
                const stickerHydrationPending =
                  m.content === "[sticker]" && m.message_stickers === undefined;
                const showContent =
                  (m.content !== "[image]" || !hasAttachments) &&
                  (m.content !== "[sticker]" || (!hasStickers && !stickerHydrationPending));
                return (
                  <div
                    key={m.id}
                    className={`flex items-end gap-2 ${isClientMessage ? "justify-start" : "justify-end"}`}
                  >
                    <ChatAvatar
                      src={
                        isClientMessage ? data.client?.avatar_url : data.conv.characters?.avatar_url
                      }
                      name={
                        isClientMessage
                          ? (data.client?.display_name ?? data.client?.email)
                          : data.conv.characters?.name
                      }
                    />
                    <div
                      className={`max-w-[75%] rounded-2xl px-4 py-2 ${
                        isClientMessage
                          ? "bg-muted"
                          : m.sender_type === "operator"
                            ? "bg-primary text-primary-foreground"
                            : "bg-warning/20"
                      }`}
                    >
                      <div className="text-[10px] opacity-70 mb-0.5">
                        {m.sender_type === "client"
                          ? "לקוח"
                          : m.sender_type === "operator"
                            ? `${adminOperatorUserIds.includes(m.operators?.user_id ?? "") ? "מנהל" : "עובד"}: ${m.operators?.full_name ?? "לא ידוע"}${m.operator_id ? ` · ${String(m.operator_id).slice(0, 8)}` : ""}`
                            : "אדמין"}
                      </div>
                      {showContent && (
                        <div className="text-sm whitespace-pre-wrap break-words">{m.content}</div>
                      )}
                      {m.message_attachments?.map((attachment: MessageAttachmentData) => (
                        <MessageAttachment
                          key={attachment.id}
                          attachment={attachment}
                          access={attachmentAccess.accessByAttachmentId[attachment.id] ?? null}
                          accessStatus={attachmentAccess.getAccessStatus(attachment.id)}
                          refreshAccess={() => attachmentAccess.refreshAttachment(attachment.id)}
                        />
                      ))}
                      {stickerHydrationPending && <StickerHydrationPlaceholder />}
                      {m.message_stickers && <MessageSticker sticker={m.message_stickers} />}
                      <div className="text-[10px] opacity-60 mt-1">
                        {new Date(m.created_at).toLocaleTimeString("he-IL")}
                        {m.sender_type !== "client" && (
                          <span className="ms-2">{m.is_read ? "נראה" : "נשלח"}</span>
                        )}
                      </div>
                    </div>
                  </div>
                );
              })}
            </div>
            <div className="border-t bg-card p-3">
              {data.conv.status === "closed" ? (
                <div className="rounded-md bg-muted px-3 py-2 text-sm text-muted-foreground">
                  השיחה סגורה. פתח אותה מחדש כדי לענות בשם הדמות.
                </div>
              ) : (
                <div className="space-y-2">
                  {!ownedCycleId && (
                    <p className="text-xs text-muted-foreground">
                      כדי לענות בשם הדמות, יש לקחת את הטיפול.
                    </p>
                  )}
                  {lockHeldByOther && (
                    <div className="rounded-md border border-warning/30 bg-warning/10 px-3 py-2 text-xs text-warning">
                      השיחה נעולה כרגע ל{activeLock?.operators?.full_name ?? "עובד אחר"}. Lock Mode
                      נאכף גם על אדמין.
                    </div>
                  )}
                  <div className="flex items-end gap-2">
                    <Textarea
                      value={messageInput}
                      onChange={(event) => setMessageInput(event.target.value)}
                      onKeyDown={(event) => {
                        if (event.key === "Enter" && !event.shiftKey) {
                          event.preventDefault();
                          void sendMessage();
                        }
                      }}
                      placeholder={`כתוב בשם ${data.conv.characters?.name ?? "הדמות"}...`}
                      rows={1}
                      maxLength={2000}
                      className="min-h-10 max-h-32 min-w-0 flex-1 resize-none"
                      disabled={composerDisabled}
                    />
                    <Button
                      type="button"
                      size="icon"
                      variant="outline"
                      className="h-10 w-10 shrink-0"
                      onClick={() => setMediaPickerOpen(true)}
                      disabled={composerDisabled || !canSendMedia}
                      title="בחירת מדיה"
                      ref={mediaPickerOpener}
                      aria-label="בחירת מדיה"
                    >
                      <ImagePlus className="h-4 w-4" />
                    </Button>
                    <Button
                      type="button"
                      size="icon"
                      variant="outline"
                      className="h-10 w-10 shrink-0"
                      onClick={() => setStickerPickerOpen(true)}
                      disabled={composerDisabled || !canSendMedia}
                      title="בחירת סטיקר"
                      aria-label="בחירת סטיקר"
                    >
                      <Smile className="h-4 w-4" />
                    </Button>
                    <Button
                      size="icon"
                      className="h-10 w-10 shrink-0"
                      onClick={sendMessage}
                      disabled={composerDisabled || !messageInput.trim()}
                      title="שליחת הודעה"
                      aria-label="שליחת הודעה"
                    >
                      <Send className="h-4 w-4" />
                    </Button>
                  </div>
                  <div className="flex items-center justify-between gap-2 text-[10px] text-muted-foreground">
                    <span>ההודעה תישלח דרך מנגנון עובד ותישמר עם operator_id.</span>
                    <span dir="ltr">{messageInput.length}/2000</span>
                  </div>
                </div>
              )}
            </div>
          </CardContent>
        </Card>

        <div className="space-y-4">
          <Card>
            <CardHeader>
              <CardTitle className="text-sm">פעולות</CardTitle>
            </CardHeader>
            <CardContent className="space-y-3">
              <div className="rounded-lg border bg-muted/40 p-3 text-xs text-muted-foreground">
                העברת הטיפול מעניקה לנבחר בלעדיות לשליחה בשם הדמות ומתועדת עם הסיבה.
              </div>
              {user?.id && !ownedCycleId && (
                <Button
                  type="button"
                  size="sm"
                  disabled={data.conv.status === "closed" || takingConversation}
                  onClick={() => void takeConversation()}
                >
                  {takingConversation ? "לוקח טיפול…" : "לקיחת טיפול"}
                </Button>
              )}
              <div>
                <label htmlFor="admin-transfer-reason" className="text-xs text-muted-foreground">
                  סיבת העברת טיפול לעובד אחר
                </label>
                <Input
                  id="admin-transfer-reason"
                  className="mb-2 mt-1"
                  value={reassignReason}
                  onChange={(event) => setReassignReason(event.target.value)}
                  placeholder="לדוגמה: העברה לפי החלטת מנהל"
                  maxLength={500}
                />
                <Select onValueChange={(opId) => void reassign(opId, reassignReason)}>
                  <SelectTrigger>
                    <SelectValue placeholder="בחר עובד לקבלת הטיפול" />
                  </SelectTrigger>
                  <SelectContent>
                    {data.availableOps.length === 0 && (
                      <div className="px-2 py-3 text-xs text-muted-foreground">
                        אין עובדים משויכים לדמות
                      </div>
                    )}
                    {data.availableOps.map((o) => (
                      <SelectItem key={o.id} value={o.id}>
                        {o.full_name} ({o.availability_status})
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              </div>
              <div>
                <label className="text-xs text-muted-foreground">שינוי סטטוס</label>
                <Select value={data.conv.status} onValueChange={setStatus}>
                  <SelectTrigger>
                    <SelectValue />
                  </SelectTrigger>
                  <SelectContent>
                    <SelectItem value="open">פתוחה</SelectItem>
                    <SelectItem value="waiting">ממתינה</SelectItem>
                    <SelectItem value="answered">נענתה</SelectItem>
                    <SelectItem value="closed">סגורה</SelectItem>
                  </SelectContent>
                </Select>
              </div>
              {user && (
                <ConversationDeletionRequest
                  key={`${user.id}:${conversationId}`}
                  conversationId={conversationId}
                />
              )}
            </CardContent>
          </Card>

          <Card>
            <CardHeader>
              <CardTitle className="text-sm">לקוח</CardTitle>
            </CardHeader>
            <CardContent className="text-sm space-y-1">
              <div>
                <span className="text-muted-foreground">שם:</span>{" "}
                {data.client?.display_name ?? "—"}
              </div>
              <div className="truncate">
                <span className="text-muted-foreground">אימייל:</span> {data.client?.email ?? "—"}
              </div>
              {data.cprof?.age && (
                <div>
                  <span className="text-muted-foreground">גיל:</span> {data.cprof.age}
                </div>
              )}
              {data.cprof?.gender && (
                <div>
                  <span className="text-muted-foreground">מגדר:</span> {data.cprof.gender}
                </div>
              )}
              {data.cprof?.interests && data.cprof.interests.length > 0 && (
                <div className="flex flex-wrap gap-1 mt-2">
                  {data.cprof.interests.map((i: string, idx: number) => (
                    <span key={idx} className="text-xs px-2 py-0.5 rounded-full bg-muted">
                      {i}
                    </span>
                  ))}
                </div>
              )}
              <Button asChild size="sm" variant="link" className="px-0">
                <Link to="/admin/clients">לכל הלקוחות</Link>
              </Button>
            </CardContent>
          </Card>

          <Card>
            <CardHeader>
              <CardTitle className="text-sm flex items-center gap-2">
                <FileText className="h-4 w-4" /> הערות פנימיות
              </CardTitle>
            </CardHeader>
            <CardContent className="space-y-3">
              <div className="space-y-2">
                <Textarea
                  value={noteInput}
                  onChange={(e) => setNoteInput(e.target.value)}
                  placeholder="הערה פנימית..."
                  rows={2}
                  maxLength={2000}
                  className="resize-none text-sm"
                />
                <Button
                  onClick={saveNote}
                  disabled={savingNote || !noteInput.trim()}
                  size="sm"
                  className="w-full"
                >
                  {savingNote ? "שומר..." : "שמור הערה"}
                </Button>
              </div>
              <div className="space-y-2 max-h-64 overflow-y-auto">
                {data.notes.length === 0 && (
                  <p className="text-xs text-muted-foreground text-center py-2">אין הערות</p>
                )}
                {data.notes.map((n) => (
                  <div key={n.id} className="text-xs p-2 rounded bg-muted">
                    <div className="text-muted-foreground mb-1">
                      {n.operators?.full_name ?? "מנהל"} ·{" "}
                      {new Date(n.created_at).toLocaleString("he-IL")}
                    </div>
                    <div className="whitespace-pre-wrap break-words">{n.note}</div>
                  </div>
                ))}
              </div>
            </CardContent>
          </Card>

          <Card>
            <CardHeader>
              <CardTitle className="text-sm flex items-center gap-2">
                <Info className="h-4 w-4" /> מידע פנימי על הלקוח
              </CardTitle>
            </CardHeader>
            <CardContent className="space-y-3">
              <div className="space-y-2">
                <Textarea
                  value={customerInfoInput}
                  onChange={(e) => setCustomerInfoInput(e.target.value)}
                  placeholder="לדוגמה: רווק, עובד בהייטק, אוהב ספורט..."
                  rows={2}
                  maxLength={2000}
                  className="resize-none text-sm"
                />
                <Button
                  onClick={saveCustomerInfo}
                  disabled={savingCustomerInfo || !customerInfoInput.trim()}
                  size="sm"
                  className="w-full"
                >
                  {savingCustomerInfo ? "שומר..." : "שמור מידע"}
                </Button>
              </div>
              <div className="space-y-2 max-h-64 overflow-y-auto">
                {data.customerInfo.length === 0 && (
                  <p className="text-xs text-muted-foreground text-center py-2">
                    אין מידע פנימי עדיין
                  </p>
                )}
                {data.customerInfo.map((entry) => (
                  <div key={entry.id} className="text-xs p-2 rounded bg-muted">
                    <div className="text-muted-foreground mb-1">
                      {entry.operators?.full_name ?? "מנהל"} ·{" "}
                      {new Date(entry.created_at).toLocaleString("he-IL")}
                    </div>
                    <div className="whitespace-pre-wrap break-words">{entry.content}</div>
                  </div>
                ))}
              </div>
            </CardContent>
          </Card>

          {data.reports.length > 0 && (
            <Card>
              <CardHeader>
                <CardTitle className="text-sm">דיווחים</CardTitle>
              </CardHeader>
              <CardContent className="space-y-2">
                {data.reports.map((r) => (
                  <div key={r.id} className="text-xs p-2 rounded border">
                    <div className="flex justify-between mb-1">
                      <span className="font-medium">{r.reason}</span>
                      <StatusBadge status={r.status} />
                    </div>
                    <div className="text-muted-foreground">
                      {new Date(r.created_at).toLocaleString("he-IL")}
                    </div>
                  </div>
                ))}
              </CardContent>
            </Card>
          )}
        </div>
      </div>
      {ownedCycleId && canSendMedia && (
        <>
          <OperatorMediaPicker
            key={`media-${ownedCycleId}`}
            expectedCycleId={ownedCycleId}
            actor="admin"
            conversationId={conversationId}
            open={mediaPickerOpen}
            onOpenChange={setMediaPickerOpen}
            returnFocusRef={mediaPickerOpener}
          />
          <StickerPicker
            key={`sticker-${ownedCycleId}`}
            expectedCycleId={ownedCycleId}
            conversationId={conversationId}
            open={stickerPickerOpen}
            onOpenChange={setStickerPickerOpen}
            role="admin"
            onSent={handleStickerSent}
          />
        </>
      )}
    </div>
  );
}
