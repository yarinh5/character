import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useQuery } from "@tanstack/react-query";
import { useEffect, useId, useMemo, useRef, useState, type ReactElement } from "react";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/lib/auth";
import { createChatUuid } from "@/lib/chatUuid";
import { useActiveConversation } from "@/lib/activeConversation";
import { useConversationPresence } from "@/lib/conversationPresence";
import { fetchReadSummary, markConversationRead, type ReadSummary } from "@/lib/readStates";
import { trackAnalyticsEvent } from "@/lib/analyticsEvents";
import { fetchCharacterLiveAvailability } from "@/lib/characterAvailability";
import {
  createChatReplay,
  getOldestMessageCursor,
  latestDisplayedMessageId,
  isNearScrollBottom,
  mergeMessagesById,
  MESSAGE_PAGE_SIZE,
  sortMessagesAsc,
} from "@/lib/messagePagination";
import { ChatAvatar } from "@/components/common/ChatAvatar";
import { MessageAttachment, type ChatMessageAttachment } from "@/components/chat/MessageAttachment";
import { ClientMediaUploadButton } from "@/components/chat/ClientMediaUploadButton";
import {
  MessageSticker,
  StickerHydrationPlaceholder,
  type ChatMessageSticker,
} from "@/components/chat/MessageSticker";
import { StickerPicker } from "@/components/chat/StickerPicker";
import type { StickerSendResult } from "@/hooks/useStickerSend";
import { useMessageAttachmentAccessMap } from "@/hooks/useMessageAttachmentAccessMap";
import { Button } from "@/components/ui/button";
import { Textarea } from "@/components/ui/textarea";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
  DialogFooter,
  DialogTrigger,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip";
import { ArrowRight, Send, Flag, EyeOff, Smile } from "lucide-react";
import { toast } from "sonner";
import { MESSAGE_CREDITS, writeIssue } from "@/lib/write-contract";

export const Route = createFileRoute("/app/chat/$conversationId")({
  component: ChatPage,
});

type Msg = {
  handling_sequence?: number | null;
  id: string;
  conversation_id: string;
  sender_type: "client" | "operator" | "admin" | "system";
  sender_id: string | null;
  content: string;
  created_at: string;
  is_read: boolean;
  message_attachments?: MessageAttachmentData[];
  message_stickers?: MessageStickerData | null;
};

type MessageAttachmentData = ChatMessageAttachment;
type MessageStickerData = ChatMessageSticker;

type Conv = {
  id: string;
  client_id: string;
  status: string;
  client_hidden_at: string | null;
  characters: {
    id: string;
    name: string;
    avatar_url: string | null;
    availability_status: string;
  } | null;
};

type SendClientMessageResponse = {
  message?: Msg;
  balance?: number;
  credits_enabled?: boolean;
};

function ChatPage() {
  const { conversationId } = Route.useParams();
  const { user } = useAuth();
  return (
    <ClientChat
      key={`${user?.id ?? ""}:${conversationId}`}
      conversationId={conversationId}
      user={user}
    />
  );
}

function ClientChat({
  conversationId,
  user,
}: {
  conversationId: string;
  user: ReturnType<typeof useAuth>["user"];
}) {
  const navigate = useNavigate();
  const [conv, setConv] = useState<Conv | null>(null);
  const [messages, setMessages] = useState<Msg[]>([]);
  const [input, setInput] = useState("");
  const [sending, setSending] = useState(false);
  const [loading, setLoading] = useState(true);
  const [loadingOlderMessages, setLoadingOlderMessages] = useState(false);
  const [hasOlderMessages, setHasOlderMessages] = useState(false);
  const [reportOpen, setReportOpen] = useState(false);
  const [deleteOpen, setDeleteOpen] = useState(false);
  const [stickerPickerOpen, setStickerPickerOpen] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [creditBalance, setCreditBalance] = useState<number | null>(null);
  const giftBalanceRequest = useRef(0);
  const [clientAvatarUrl, setClientAvatarUrl] = useState<string | null>(null);
  const [clientDisplayName, setClientDisplayName] = useState<string | null>(null);
  const [readSummary, setReadSummary] = useState<ReadSummary | null>(null);
  const scrollRef = useRef<HTMLDivElement>(null);
  const initialScrollDoneRef = useRef(false);
  const shouldStickToBottomRef = useRef(true);
  const loadingOlderRef = useRef(false);
  const olderPageCursorRef = useRef<ReturnType<typeof getOldestMessageCursor>>(null);
  const unreadSentIdsRef = useRef<string[]>([]);
  const sendingRef = useRef(false);
  const pendingText = useRef<{ content: string; key: string } | null>(null);
  const replay = useMemo(createChatReplay, [conversationId, user?.id]);
  unreadSentIdsRef.current = messages
    .filter((message) => message.sender_type === "client" && !message.is_read)
    .map((message) => message.id);
  const mounted = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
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
  useActiveConversation(conversationId, "client");
  const { typingUsers, startTyping, stopTyping } = useConversationPresence({
    conversationId,
    userId: user?.id,
    role: "client",
    displayName: user?.email?.split("@")[0] ?? "לקוח",
  });
  const characterId = conv?.characters?.id ?? null;
  const characterAvailability = useQuery({
    queryKey: ["character-live-availability", characterId],
    enabled: Boolean(characterId),
    retry: false,
    refetchInterval: 30_000,
    queryFn: async () => {
      if (!characterId) throw new Error("missing_character_availability_id");
      const availability = await fetchCharacterLiveAvailability([characterId]);
      return availability.get(characterId)!;
    },
  });

  const hydrateMessageDecorations = async (message: Msg) => {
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

    loadingOlderRef.current = true;
    setLoadingOlderMessages(true);
    const previousHeight = container.scrollHeight;
    const previousTop = container.scrollTop;
    const { data, error } = await supabase
      .from("messages")
      .select(
        "*, message_attachments(id, message_id, kind, position, caption, metadata, created_at), message_stickers(id, message_id, sticker_id, sticker_name_snapshot, collection_name_snapshot, created_at)",
      )
      .eq("conversation_id", conversationId)
      .or(
        `created_at.lt.${before.created_at},and(created_at.eq.${before.created_at},id.lt.${before.id})`,
      )
      .order("created_at", { ascending: false })
      .order("id", { ascending: false })
      .limit(MESSAGE_PAGE_SIZE);
    setLoadingOlderMessages(false);

    if (error) {
      loadingOlderRef.current = false;
      toast.error("טעינת הודעות ישנות נכשלה");
      return;
    }

    const olderMessages = sortMessagesAsc((data ?? []) as Msg[]);
    if (olderMessages.length) olderPageCursorRef.current = getOldestMessageCursor(olderMessages);
    setHasOlderMessages(olderMessages.length === MESSAGE_PAGE_SIZE);
    setMessages((prev) => mergeMessagesById(olderMessages, prev));
    window.requestAnimationFrame(() => {
      if (scrollRef.current) {
        scrollRef.current.scrollTop = scrollRef.current.scrollHeight - previousHeight + previousTop;
      }
      loadingOlderRef.current = false;
    });
  };

  // Load conversation + latest messages
  useEffect(() => {
    let cancelled = false;
    initialScrollDoneRef.current = false;
    olderPageCursorRef.current = null;
    shouldStickToBottomRef.current = true;
    (async () => {
      // Don't send the four initial reads for an effect already cleaned up in this turn.
      await Promise.resolve();
      if (cancelled) return;
      setLoading(true);
      const [{ data: c, error: ce }, { data: m, error: me }, { data: wallet }, { data: profile }] =
        await Promise.all([
          supabase
            .from("conversations")
            .select(
              "id, client_id, status, client_hidden_at, characters(id, name, avatar_url, availability_status)",
            )
            .eq("id", conversationId)
            .maybeSingle(),
          supabase
            .from("messages")
            .select(
              "*, message_attachments(id, message_id, kind, position, caption, metadata, created_at), message_stickers(id, message_id, sticker_id, sticker_name_snapshot, collection_name_snapshot, created_at)",
            )
            .eq("conversation_id", conversationId)
            .order("created_at", { ascending: false })
            .order("id", { ascending: false })
            .limit(MESSAGE_PAGE_SIZE),
          supabase.from("credit_wallets").select("balance").maybeSingle(),
          supabase
            .from("profiles")
            .select("display_name, avatar_url")
            .eq("user_id", user?.id ?? "")
            .maybeSingle(),
        ]);
      if (cancelled) return;
      if (ce || !c || c.client_hidden_at) {
        toast.error("שיחה לא נמצאה");
        navigate({ to: "/app/conversations" });
        return;
      }
      if (me) toast.error("שגיאה בטעינת הודעות");
      setConv(c as unknown as Conv);
      const latestMessages = sortMessagesAsc((m ?? []) as Msg[]);
      if (!me) {
        setMessages((prev) => mergeMessagesById(latestMessages, prev));
        olderPageCursorRef.current = getOldestMessageCursor(latestMessages);
        replay.seed(latestMessages);
        setHasOlderMessages(latestMessages.length === MESSAGE_PAGE_SIZE);
      }
      setCreditBalance(wallet?.balance ?? null);
      setClientAvatarUrl(profile?.avatar_url ?? null);
      setClientDisplayName(profile?.display_name ?? user?.email ?? null);
      setLoading(false);
      // mark read
      const displayedMarker = latestDisplayedMessageId(latestMessages);
      if (!me && displayedMarker) {
        await markConversationRead(conversationId, "client", displayedMarker);
        fetchReadSummary(conversationId)
          .then(setReadSummary)
          .catch(() => undefined);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [conversationId, navigate, replay, user?.email, user?.id]);

  // Realtime
  useEffect(() => {
    if (!user?.id) return;
    let disposed = false;
    let summaryTimer: ReturnType<typeof setTimeout> | undefined;
    let summaryEventVersion = 0;
    const scheduleReadSummary = () => {
      summaryEventVersion += 1;
      if (summaryTimer !== undefined) return;
      summaryTimer = setTimeout(() => {
        summaryTimer = undefined;
        const requestVersion = summaryEventVersion;
        void fetchReadSummary(conversationId)
          .then((summary) => {
            if (!disposed && requestVersion === summaryEventVersion) setReadSummary(summary);
          })
          .catch(() => undefined);
      }, 100);
    };
    const pendingInserts = new Set<string>();
    let visibilityTimer: ReturnType<typeof setTimeout> | undefined;
    const reconcileMessages = replay.connect<Msg>(
      async (after) => {
        const { data, error } = await supabase
          .from("messages")
          .select(
            "*, message_attachments(id, message_id, kind, position, caption, metadata, created_at), message_stickers(id, message_id, sticker_id, sticker_name_snapshot, collection_name_snapshot, created_at)",
          )
          .eq("conversation_id", conversationId)
          .gt("handling_sequence", after)
          .order("handling_sequence", { ascending: true })
          .limit(MESSAGE_PAGE_SIZE);
        if (error) throw error;
        const rows = (data ?? []) as Msg[];
        for (const row of rows) pendingInserts.delete(row.id);
        // An INSERT hint may arrive before the first authorized read sees the row.
        // Check once more after draining the page, never poll an inaccessible ID.
        if (!disposed && rows.length < MESSAGE_PAGE_SIZE && pendingInserts.size) {
          pendingInserts.clear();
          visibilityTimer ??= setTimeout(() => {
            visibilityTimer = undefined;
            if (!disposed) reconcileMessages();
          }, 100);
        }
        return rows;
      },
      (rows) => {
        setMessages((prev) => mergeMessagesById(prev, rows));
        if (rows.some((row) => row.sender_type !== "client") && rows.length)
          void markRead(rows.at(-1)!.id).catch(() => undefined);
        else if (rows.length) scheduleReadSummary();
      },
      () => disposed,
      () => toast.error("שגיאה בטעינת הודעות"),
    );
    const markRead = async (throughMessageId: string) => {
      await markConversationRead(conversationId, "client", throughMessageId);
      if (!disposed) scheduleReadSummary();
    };
    const refreshDisplayedReceipts = async () => {
      const ids = unreadSentIdsRef.current;
      for (let offset = 0; offset < ids.length && !disposed; offset += MESSAGE_PAGE_SIZE) {
        const { data, error } = await supabase
          .from("messages")
          .select("id, is_read")
          .eq("conversation_id", conversationId)
          .in("id", ids.slice(offset, offset + MESSAGE_PAGE_SIZE));
        if (disposed || error) return;
        const readIds = new Set((data ?? []).filter((row) => row.is_read).map((row) => row.id));
        setMessages((previous) =>
          previous.map((message) =>
            readIds.has(message.id) ? { ...message, is_read: true } : message,
          ),
        );
      }
    };
    // The private channel only invalidates. RLS and the ordered replay cursor
    // decide which messages can enter the UI, including a gap before the hint.
    const updates = new Set<string>();
    let updateTimer: ReturnType<typeof setTimeout> | undefined;
    let readingUpdates = false;
    const flushUpdates = async () => {
      updateTimer = undefined;
      if (readingUpdates || disposed) return;
      readingUpdates = true;
      try {
        while (updates.size && !disposed) {
          const ids = Array.from(updates).slice(0, MESSAGE_PAGE_SIZE);
          for (const id of ids) updates.delete(id);
          const { data, error } = await supabase
            .from("messages")
            .select("*")
            .eq("conversation_id", conversationId)
            .in("id", ids);
          if (disposed) return;
          if (error) {
            void refreshDisplayedReceipts();
            continue;
          }
          const byId = new Map((data ?? []).map((row) => [row.id, row]));
          setMessages((prev) =>
            prev.map((m) => {
              const row = byId.get(m.id);
              return row ? { ...m, ...row } : m;
            }),
          );
        }
      } finally {
        readingUpdates = false;
      }
    };
    const catchUp = () => {
      if (disposed) return;
      reconcileMessages();
      void refreshDisplayedReceipts();
    };
    const channel = supabase
      .channel(`client-chat:${user.id}:${conversationId}`, { config: { private: true } })
      .on("broadcast", { event: "INSERT" }, ({ payload }) => {
        if (disposed) return;
        if (typeof payload?.id === "string") pendingInserts.add(payload.id);
        shouldStickToBottomRef.current = isNearScrollBottom(scrollRef.current);
        reconcileMessages();
      })
      .on("broadcast", { event: "UPDATE" }, ({ payload }) => {
        if (disposed || typeof payload?.id !== "string") return;
        updates.add(payload.id);
        if (!readingUpdates && updateTimer === undefined)
          updateTimer = setTimeout(flushUpdates, 25);
        scheduleReadSummary();
      })
      .subscribe((status) => {
        if (status === "SUBSCRIBED") catchUp();
      });
    window.addEventListener("online", catchUp);
    window.addEventListener("focus", catchUp);
    return () => {
      disposed = true;
      window.removeEventListener("online", catchUp);
      window.removeEventListener("focus", catchUp);
      clearTimeout(visibilityTimer);
      clearTimeout(updateTimer);
      clearTimeout(summaryTimer);
      supabase.removeChannel(channel);
    };
  }, [conversationId, replay, user?.id]);

  // Auto-scroll only on initial load or when the user is already at the bottom.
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

  const send = async () => {
    const content = input.trim();
    if (!content || !user || sendingRef.current) return;
    if (content.length > 2000) {
      toast.error("הודעה ארוכה מדי (מקסימום 2000 תווים)");
      return;
    }
    stopTyping();
    sendingRef.current = true;
    setSending(true);
    const unconfirmed = "לא התקבל אישור לשליחה. אפשר לנסות שוב בלי לערוך את הטיוטה.";
    try {
      const key =
        pendingText.current?.content === content ? pendingText.current.key : createChatUuid();
      pendingText.current = { content, key };
      const { data, error } = await supabase.rpc("send_client_message", {
        _accepted_price_credits: MESSAGE_CREDITS,
        _conversation_id: conversationId,
        _content: content,
        _idempotency_key: key,
      });
      if (!mounted.current) return;
      const issue = writeIssue(error?.message);
      if (issue) {
        toast.error(issue);
        return;
      }
      if (error?.message.includes("insufficient_credits")) {
        void trackAnalyticsEvent({
          eventName: "insufficient_credits_shown",
          conversationId,
          characterId: conv?.characters?.id ?? null,
          metadata: { source: "client_chat_send" },
          dedupeSeconds: 300,
        });
        toast.error(
          "נגמרו לך הקרדיטים. אפשר להמשיך לקרוא את השיחה, אבל כדי לשלוח הודעה צריך להטעין קרדיטים.",
          {
            action: {
              label: "לחבילות",
              onClick: () => navigate({ to: "/app/packages" }),
            },
          },
        );
        return;
      }
      const result = data as SendClientMessageResponse | null;
      const message = result?.message;
      if (error || !message?.id || message.conversation_id !== conversationId) {
        toast.error(unconfirmed);
        return;
      }
      pendingText.current = null;
      if (typeof result?.balance === "number") setCreditBalance(result.balance);
      shouldStickToBottomRef.current = true;
      setMessages((prev) => mergeMessagesById(prev, [message]));
      setInput((draft) => (draft.trim() === content ? "" : draft));
    } catch {
      if (mounted.current) toast.error(unconfirmed);
    } finally {
      sendingRef.current = false;
      if (mounted.current) setSending(false);
    }
  };

  const refreshGiftBalance = async () => {
    // A replay carries the original transaction's balance, not today's wallet.
    const request = ++giftBalanceRequest.current;
    setCreditBalance(null);
    try {
      const { data, error } = await supabase.from("credit_wallets").select("balance").maybeSingle();
      if (error || !mounted.current || request !== giftBalanceRequest.current) return;
      // A later send may already have supplied a more recent balance.
      setCreditBalance((current) => current ?? data?.balance ?? null);
    } catch {
      // Keep the confirmed gift; an unavailable wallet is not a failed purchase.
    }
  };

  const handleStickerSent = (result: StickerSendResult) => {
    if (result.already_sent) void refreshGiftBalance();
    else if (typeof result.balance === "number") setCreditBalance(result.balance);
    if (!result.message) return;
    const message: Msg = {
      ...result.message,
      message_stickers: result.message_sticker ?? null,
    };
    setMessages((prev) => mergeMessagesById(prev, [message]));
  };

  const handleClientMediaSent = (message: Msg, balance: number | null) => {
    if (typeof balance === "number") setCreditBalance(balance);
    shouldStickToBottomRef.current = true;
    setMessages((previous) => mergeMessagesById(previous, [message]));
  };

  const deleteConversation = async () => {
    if (!user || deleting) return;

    setDeleting(true);
    const { error, status } = await supabase.rpc("hide_conversation_for_client", {
      _conversation_id: conversationId,
    });
    setDeleting(false);

    if (error) {
      toast.error(
        status === 0 || status === 408 || status >= 500
          ? "לא התקבל אישור להסתרת השיחה. אפשר לבדוק ברשימת השיחות או לנסות שוב."
          : "הסתרת השיחה נכשלה",
      );
      return;
    }

    setDeleteOpen(false);
    toast.success("השיחה הוסתרה מהרשימה שלך");
    navigate({ to: "/app/conversations" });
  };

  if (loading) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-background">
        <div className="h-8 w-8 rounded-full border-2 border-primary border-t-transparent animate-spin" />
      </div>
    );
  }

  const character = conv?.characters;
  const characterTyping = typingUsers.some((presence) => presence.role === "character");
  const operatorLastReadAt = readSummary?.operator_last_read_at
    ? new Date(readSummary.operator_last_read_at).toLocaleTimeString("he-IL", {
        hour: "2-digit",
        minute: "2-digit",
      })
    : null;

  return (
    <div className="flex flex-col h-[calc(100dvh-5rem)] md:h-screen bg-background" dir="rtl">
      {/* Header */}
      <header className="h-16 px-4 flex items-center gap-3 border-b border-border bg-card shrink-0">
        <Button
          variant="ghost"
          size="icon"
          aria-label="חזרה לרשימת השיחות"
          onClick={() => navigate({ to: "/app/conversations" })}
        >
          <ArrowRight className="h-5 w-5" />
        </Button>
        <div className="h-10 w-10 rounded-full bg-muted overflow-hidden shrink-0">
          {character?.avatar_url ? (
            <img
              src={character.avatar_url}
              alt={character.name}
              className="h-full w-full object-cover"
            />
          ) : (
            <div className="h-full w-full flex items-center justify-center font-semibold">
              {character?.name?.[0] ?? "?"}
            </div>
          )}
        </div>
        <div className="flex-1 min-w-0">
          <h2 className="font-semibold truncate">{character?.name ?? "—"}</h2>
          <div className="flex items-center gap-2 text-xs text-muted-foreground">
            <span>
              {characterAvailability.isLoading
                ? "בודק/ת זמינות…"
                : characterAvailability.isError
                  ? "זמינות לא זמינה"
                  : characterAvailability.data === "available"
                    ? "זמין/ה עכשיו"
                    : "לא זמין/ה כעת"}
            </span>
            {characterAvailability.isError && (
              <button
                type="button"
                className="font-medium text-primary hover:underline"
                onClick={() => void characterAvailability.refetch()}
              >
                נסה שוב
              </button>
            )}
          </div>
        </div>
        <ReportDialog
          open={reportOpen}
          onOpenChange={setReportOpen}
          conversationId={conversationId}
          userId={user?.id}
          trigger={
            <Button variant="ghost" size="icon" aria-label="דיווח על השיחה">
              <Flag className="h-5 w-5" />
            </Button>
          }
        />
        <DeleteConversationDialog
          open={deleteOpen}
          onOpenChange={setDeleteOpen}
          onConfirm={deleteConversation}
          deleting={deleting}
          trigger={
            <Button variant="ghost" size="icon" aria-label="הסרת השיחה מהרשימה">
              <EyeOff className="h-5 w-5" />
            </Button>
          }
        />
      </header>

      {/* Messages */}
      <div
        ref={scrollRef}
        onScroll={(event) => {
          const target = event.currentTarget;
          shouldStickToBottomRef.current = isNearScrollBottom(target);
          if (target.scrollTop < 80) void loadOlderMessages();
        }}
        className="flex-1 min-h-0 overflow-y-auto p-3 sm:p-4 space-y-3"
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
          <div className="text-center text-muted-foreground py-8 text-sm">
            פתח את השיחה — שלח הודעה ראשונה
          </div>
        )}
        {messages.map((m) => {
          const mine = m.sender_type === "client";
          const system = m.sender_type === "system";
          if (system) {
            return (
              <div key={m.id} className="text-center">
                <span className="text-xs text-muted-foreground bg-muted px-3 py-1 rounded-full">
                  {m.content}
                </span>
              </div>
            );
          }
          const avatarUrl = mine ? clientAvatarUrl : character?.avatar_url;
          const avatarName = mine ? clientDisplayName : character?.name;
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
              className={`flex items-end gap-2 ${mine ? "justify-start" : "justify-end"}`}
            >
              <ChatAvatar src={avatarUrl} name={avatarName} />
              <div
                className={`max-w-[85%] sm:max-w-[75%] rounded-2xl px-4 py-2 ${
                  mine
                    ? "bg-primary text-primary-foreground rounded-bl-sm"
                    : "bg-card border border-border rounded-br-sm"
                }`}
              >
                {showContent && (
                  <p className="text-sm whitespace-pre-wrap break-words">{m.content}</p>
                )}
                {m.message_attachments?.map((attachment) => (
                  <MessageAttachment
                    key={attachment.id}
                    actorUserId={user?.id}
                    attachment={attachment}
                    access={attachmentAccess.accessByAttachmentId[attachment.id] ?? null}
                    accessStatus={attachmentAccess.getAccessStatus(attachment.id)}
                    refreshAccess={() => attachmentAccess.refreshAttachment(attachment.id)}
                    onBalanceChange={setCreditBalance}
                    conversationId={conversationId}
                    onGiftSent={(message) => {
                      if (
                        message.conversation_id !== conversationId ||
                        message.sender_id !== user?.id
                      )
                        return;
                      setMessages((prev) => mergeMessagesById(prev, [message]));
                      void hydrateMessageDecorations(message).then((hydrated) => {
                        if (mounted.current)
                          setMessages((prev) => mergeMessagesById(prev, [hydrated]));
                      });
                    }}
                  />
                ))}
                {stickerHydrationPending && <StickerHydrationPlaceholder />}
                {m.message_stickers && <MessageSticker sticker={m.message_stickers} />}
                <p
                  className={`text-[10px] mt-1 ${mine ? "text-primary-foreground/70" : "text-muted-foreground"}`}
                >
                  {new Date(m.created_at).toLocaleTimeString("he-IL", {
                    hour: "2-digit",
                    minute: "2-digit",
                  })}
                  {mine && <span className="ms-2">{m.is_read ? "נראה" : "נשלח"}</span>}
                </p>
              </div>
            </div>
          );
        })}
        {operatorLastReadAt && (
          <div className="text-center text-[11px] text-muted-foreground">
            נראה לאחרונה {operatorLastReadAt}
          </div>
        )}
        {characterTyping && (
          <div className="flex justify-end">
            <div className="rounded-full border border-border bg-card px-3 py-1 text-xs text-muted-foreground">
              הדמות מקלידה...
            </div>
          </div>
        )}
      </div>

      {/* Composer */}
      <div className="border-t border-border bg-card p-3 shrink-0">
        <p className="mb-2 text-xs text-muted-foreground">
          הודעת טקסט, אימוג׳י או תמונה: {MESSAGE_CREDITS} קרדיטים לשליחה
        </p>
        {creditBalance !== null && (
          <p className="text-xs text-muted-foreground mb-2 text-end">
            יתרת קרדיטים: {creditBalance}
          </p>
        )}
        <div className="flex flex-wrap gap-2 items-end">
          <Textarea
            aria-label="הודעה"
            value={input}
            readOnly={sending}
            onChange={(e) => {
              const next = e.target.value;
              if (next.trim() !== pendingText.current?.content) pendingText.current = null;
              setInput(next);
              if (next.trim()) startTyping();
              else stopTyping();
            }}
            onBlur={stopTyping}
            onKeyDown={(e) => {
              if (e.key === "Enter" && !e.shiftKey) {
                e.preventDefault();
                send();
              }
            }}
            placeholder="הקלד הודעה..."
            rows={1}
            maxLength={2000}
            className="min-w-0 flex-1 resize-none min-h-[40px] max-h-32"
          />
          {user && (
            <ClientMediaUploadButton
              conversationId={conversationId}
              identityKey={user.id}
              disabled={sending}
              onSent={handleClientMediaSent}
            />
          )}
          <Tooltip>
            <TooltipTrigger asChild>
              <Button
                type="button"
                variant="outline"
                size="icon"
                className="h-10 w-10 shrink-0"
                onClick={() => setStickerPickerOpen(true)}
                aria-label="בחירת מתנה לשליחה"
              >
                <Smile className="h-4 w-4" />
              </Button>
            </TooltipTrigger>
            <TooltipContent>בחירת מתנה</TooltipContent>
          </Tooltip>
          <Tooltip>
            <TooltipTrigger asChild>
              <span className="shrink-0">
                <Button
                  className="h-10 w-10"
                  onClick={send}
                  disabled={sending || !input.trim()}
                  size="icon"
                  aria-label="שליחת הודעה"
                  aria-busy={sending}
                >
                  <Send className="h-4 w-4" />
                </Button>
              </span>
            </TooltipTrigger>
            <TooltipContent>שליחת הודעה</TooltipContent>
          </Tooltip>
        </div>
        <p className="text-[10px] text-muted-foreground mt-1 text-end">{input.length}/2000</p>
      </div>

      <StickerPicker
        conversationId={conversationId}
        actorUserId={user?.id}
        open={stickerPickerOpen}
        onOpenChange={setStickerPickerOpen}
        role="client"
        onSent={handleStickerSent}
        creditBalance={creditBalance}
      />
    </div>
  );
}

function DeleteConversationDialog({
  open,
  onOpenChange,
  onConfirm,
  deleting,
  trigger,
}: {
  open: boolean;
  onOpenChange: (v: boolean) => void;
  onConfirm: () => void;
  deleting: boolean;
  trigger: ReactElement;
}) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogTrigger asChild>{trigger}</DialogTrigger>
      <DialogContent dir="rtl">
        <DialogHeader>
          <DialogTitle>הסתרת שיחה מהרשימה</DialogTitle>
        </DialogHeader>
        <DialogDescription className="leading-6">
          השיחה תוסתר רק מהרשימה שלך. ההסתרה לא מוחקת את ההיסטוריה. אפשר לחזור לשיחה דרך אותה דמות.
        </DialogDescription>
        <DialogFooter>
          <Button variant="outline" onClick={() => onOpenChange(false)} disabled={deleting}>
            ביטול
          </Button>
          <Button onClick={onConfirm} disabled={deleting}>
            {deleting ? "מסתיר..." : "הסתר שיחה"}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function ReportDialog({
  open,
  onOpenChange,
  conversationId,
  userId,
  trigger,
}: {
  open: boolean;
  onOpenChange: (v: boolean) => void;
  conversationId: string;
  userId: string | undefined;
  trigger: ReactElement;
}) {
  const reportId = useId();
  const [reason, setReason] = useState("");
  const [details, setDetails] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const inFlight = useRef(false);
  const pending = useRef<{ id: string; reason: string; details: string | null } | null>(null);

  const submit = async () => {
    if (inFlight.current) return;
    const brief = reason.trim().slice(0, 200);
    const note = details.trim().slice(0, 1000) || null;
    if (!userId || !brief) {
      toast.error("יש לציין סיבה");
      return;
    }
    const request =
      pending.current?.reason === brief && pending.current.details === note
        ? pending.current
        : { id: createChatUuid(), reason: brief, details: note };
    pending.current = request;
    inFlight.current = true;
    setSubmitting(true);
    const unconfirmed = "לא התקבל אישור לדיווח. אפשר לנסות שוב בלי לערוך את הדיווח.";
    try {
      const { data, error, status } = await supabase.rpc("submit_client_conversation_report", {
        _conversation_id: conversationId,
        _request_id: request.id,
        _reason: request.reason,
        _details: request.details,
      });
      if (error || data !== request.id) {
        toast.error(
          !error || status === 0 || status === 408 || status >= 500
            ? unconfirmed
            : "שליחת הדיווח נכשלה",
        );
        return;
      }
      pending.current = null;
      toast.success("הדיווח נשלח, נבדוק בהקדם");
      setReason("");
      setDetails("");
      onOpenChange(false);
    } catch {
      toast.error(unconfirmed);
    } finally {
      inFlight.current = false;
      setSubmitting(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogTrigger asChild>{trigger}</DialogTrigger>
      <DialogContent dir="rtl" aria-describedby={undefined}>
        <DialogHeader>
          <DialogTitle>דיווח על שיחה</DialogTitle>
        </DialogHeader>
        <div className="space-y-3">
          <div className="space-y-2">
            <label className="text-sm font-medium" htmlFor={`${reportId}-reason`}>
              סיבה
            </label>
            <Input
              id={`${reportId}-reason`}
              value={reason}
              disabled={submitting}
              onChange={(e) => {
                const next = e.target.value;
                if (next.trim() !== pending.current?.reason) pending.current = null;
                setReason(next);
              }}
              maxLength={200}
              placeholder="למשל: תוכן פוגעני"
            />
          </div>
          <div className="space-y-2">
            <label className="text-sm font-medium" htmlFor={`${reportId}-details`}>
              פירוט (אופציונלי)
            </label>
            <Textarea
              id={`${reportId}-details`}
              value={details}
              disabled={submitting}
              onChange={(e) => {
                const next = e.target.value;
                if ((next.trim() || null) !== pending.current?.details) pending.current = null;
                setDetails(next);
              }}
              maxLength={1000}
              rows={4}
            />
          </div>
        </div>
        <DialogFooter>
          <Button variant="ghost" onClick={() => onOpenChange(false)}>
            ביטול
          </Button>
          <Button onClick={submit} disabled={submitting}>
            {submitting ? "שולח..." : "שלח דיווח"}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
