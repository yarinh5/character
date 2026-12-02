import { createFileRoute, Link } from "@tanstack/react-router";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useEffect, useMemo, useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import type { Database } from "@/integrations/supabase/types";
import { useAuth } from "@/lib/auth";
import { fetchDirectoryPage, useDirectoryNavigation } from "@/lib/conversationDirectory";
import { fetchUnreadCounts, logSupabaseError } from "@/lib/readStates";
import { fetchSlaRiskConversations } from "@/lib/slaMonitoring";
import { useOperator, ConversationStatusBadge } from "@/components/operator/OperatorLayout";
import { Card } from "@/components/ui/card";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Coins, Search, MessageCircle, RefreshCw } from "lucide-react";

export const Route = createFileRoute("/operator/conversations")({
  component: OperatorConversationsPage,
});

type OnlineContext =
  Database["public"]["Functions"]["get_operator_online_context"]["Returns"][number];

type Row = {
  id: string;
  status: string;
  last_message_at: string | null;
  last_message_preview: string | null;
  operator_unread_count: number;
  client_id: string;
  is_sla_risk?: boolean;
  sla_minutes_waiting?: number;
  characters: { id: string; name: string; avatar_url: string | null } | null;
  profiles: { display_name: string | null; avatar_url: string | null } | null;
  client_context: OnlineContext;
};

const FILTERS = [
  { value: "all", label: "הכל" },
  { value: "waiting", label: "ממתינות" },
  { value: "open", label: "פתוחות" },
  { value: "answered", label: "נענו" },
  { value: "closed", label: "סגורות" },
] as const;

function formatTime(iso: string | null) {
  if (!iso) return "";
  const d = new Date(iso);
  const today = new Date();
  if (d.toDateString() === today.toDateString()) {
    return d.toLocaleTimeString("he-IL", { hour: "2-digit", minute: "2-digit" });
  }
  return d.toLocaleDateString("he-IL", { day: "2-digit", month: "2-digit" });
}

export function OperatorConversationsPage() {
  const { operator, isAdmin, walletBalance } = useOperator();
  const { user } = useAuth();
  const qc = useQueryClient();
  const [filter, setFilter] = useState<(typeof FILTERS)[number]["value"]>("all");
  const [characterFilter, setCharacterFilter] = useState<string>("all");
  const [search, setSearch] = useState("");
  const [accessGeneration, setAccessGeneration] = useState(0);
  const [accessChannelState, setAccessChannelState] = useState<"checking" | "ready" | "error">(
    "checking",
  );
  const conversationQueryPrefix = useMemo(
    () => ["operator-conversations", user?.id ?? "anonymous"] as const,
    [user?.id],
  );
  const paging = useDirectoryNavigation(
    JSON.stringify([
      user?.id,
      isAdmin,
      operator?.id,
      search.trim(),
      filter,
      characterFilter,
      accessGeneration,
    ]),
  );
  const characterOptions = useQuery({
    queryKey: [...conversationQueryPrefix, "characters", operator?.id, isAdmin, accessGeneration],
    enabled: Boolean(user?.id) && accessChannelState === "ready",
    queryFn: async () => {
      if (isAdmin) {
        const { data, error } = await supabase.from("characters").select("id,name").order("name");
        if (error) throw error;
        return data ?? [];
      }
      if (!operator) return [];
      const { data, error } = await supabase
        .from("character_operator_assignments")
        .select("characters(id,name)")
        .eq("operator_id", operator.id);
      if (error) throw error;
      return (data ?? []).flatMap((row) => (row.characters ? [row.characters] : []));
    },
  });

  const { data, isLoading, isFetching, error, refetch } = useQuery({
    queryKey: [
      ...conversationQueryPrefix,
      operator?.id ?? "admin",
      isAdmin,
      accessGeneration,
      filter,
      characterFilter,
      search.trim(),
      paging.before,
    ],
    queryFn: async () => {
      const { keys, next } = await fetchDirectoryPage(
        true,
        search,
        filter,
        characterFilter,
        paging.before,
      );
      if (!keys.length) return { rows: [], next };
      const { data, error } = await supabase
        .from("conversations")
        .select(
          "id, status, last_message_at, last_message_preview, operator_unread_count, client_id, characters(id, name, avatar_url)",
        )
        .in(
          "id",
          keys.map((key) => key.conversation_id),
        );
      if (error) {
        logSupabaseError("operator.conversations conversations", error);
        throw error;
      }

      const clientIds = Array.from(new Set((data ?? []).map((c) => c.client_id)));
      let profileMap = new Map<
        string,
        { display_name: string | null; avatar_url: string | null }
      >();
      if (clientIds.length > 0) {
        const { data: profs, error: profilesError } = await supabase
          .from("profiles")
          .select("user_id, display_name, avatar_url")
          .in("user_id", clientIds);
        if (profilesError) logSupabaseError("operator.conversations profiles", profilesError);
        profileMap = new Map(
          (profs ?? []).map((p) => [
            p.user_id,
            { display_name: p.display_name, avatar_url: p.avatar_url },
          ]),
        );
      }

      const conversationIds = (data ?? []).map((c) => c.id);
      if (conversationIds.length === 0) return { rows: [], next };
      const [unread, slaRisks, context] = await Promise.all([
        fetchUnreadCounts(conversationIds),
        fetchSlaRiskConversations(100),
        supabase.rpc("get_operator_online_context", { _conversation_ids: conversationIds }),
      ]);
      if (context.error) throw context.error;
      const slaMap = new Map(slaRisks.map((risk) => [risk.conversation_id, risk]));
      const contextsByConversation = new Map(
        (context.data ?? []).map((row) => [row.conversation_id, row]),
      );
      const byId = new Map((data ?? []).map((row) => [row.id, row]));
      const rows = keys.flatMap((key): Row[] => {
        const c = byId.get(key.conversation_id);
        if (!c) return [];
        const clientContext = contextsByConversation.get(c.id);
        if (!clientContext) return [];
        return [
          {
            ...c,
            operator_unread_count: unread.get(c.id)?.unread_count ?? 0,
            is_sla_risk: slaMap.has(c.id),
            sla_minutes_waiting: slaMap.get(c.id)?.minutes_waiting,
            profiles: profileMap.get(c.client_id) ?? null,
            client_context: clientContext,
          },
        ];
      });
      return { rows, next };
    },
    enabled: Boolean(user?.id) && accessChannelState === "ready",
    refetchInterval: 30000,
  });

  useEffect(() => {
    if (!user?.id) {
      qc.removeQueries({ queryKey: ["operator-conversations"] });
      setAccessChannelState("checking");
      return;
    }
    const userQueryPrefix = ["operator-conversations", user.id] as const;
    let disposed = false;
    let joined = false;
    let readinessTimer: number | undefined;
    setAccessChannelState("checking");
    qc.removeQueries({ queryKey: userQueryPrefix });
    const invalidateCurrentUser = () => {
      qc.removeQueries({ queryKey: userQueryPrefix });
      setAccessGeneration((current) => current + 1);
    };
    const failAccess = () => {
      window.clearTimeout(readinessTimer);
      qc.removeQueries({ queryKey: userQueryPrefix });
      setAccessChannelState("error");
    };
    const ch = supabase
      .channel("operator-conversations-list")
      .on("postgres_changes", { event: "*", schema: "public", table: "conversations" }, () =>
        qc.invalidateQueries({ queryKey: userQueryPrefix }),
      )
      .on("postgres_changes", { event: "*", schema: "public", table: "messages" }, () =>
        qc.invalidateQueries({ queryKey: userQueryPrefix }),
      )
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "conversation_read_states",
          filter: user?.id ? `user_id=eq.${user.id}` : undefined,
        },
        () => qc.invalidateQueries({ queryKey: userQueryPrefix }),
      )
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "user_conversation_access_versions",
          filter: user?.id ? `user_id=eq.${user.id}` : undefined,
        },
        () => {
          invalidateCurrentUser();
        },
      )
      .on("system", {}, (payload: { extension?: string; status?: string }) => {
        if (disposed || !joined || payload.extension !== "postgres_changes") return;
        if (payload.status !== "ok") {
          failAccess();
          return;
        }
        window.clearTimeout(readinessTimer);
        invalidateCurrentUser();
        setAccessChannelState("ready");
      })
      .subscribe((status) => {
        if (disposed) return;
        if (status === "SUBSCRIBED") {
          joined = true;
          invalidateCurrentUser();
          setAccessChannelState("checking");
          window.clearTimeout(readinessTimer);
          readinessTimer = window.setTimeout(failAccess, 12_000);
          return;
        }
        if (status === "CHANNEL_ERROR" || status === "CLOSED" || status === "TIMED_OUT") {
          joined = false;
          failAccess();
        }
      });
    return () => {
      disposed = true;
      window.clearTimeout(readinessTimer);
      supabase.removeChannel(ch);
      qc.removeQueries({ queryKey: userQueryPrefix });
    };
  }, [qc, user?.id]);

  const characters = useMemo(() => {
    const map = new Map((characterOptions.data ?? []).map((row) => [row.id, row.name]));
    (data?.rows ?? []).forEach((c) => {
      if (c.characters) map.set(c.characters.id, c.characters.name);
    });
    return Array.from(map.entries());
  }, [data, characterOptions.data]);

  const filtered = data?.rows ?? [];

  const resetFilters = () => {
    setFilter("all");
    setCharacterFilter("all");
    setSearch("");
  };

  const hasConversations =
    filtered.length > 0 ||
    Boolean(search.trim()) ||
    filter !== "all" ||
    characterFilter !== "all" ||
    !!paging.before;

  return (
    <div className="max-w-4xl mx-auto p-4 md:p-8" dir="rtl">
      <header className="mb-6 flex items-center justify-between gap-3">
        <h1 className="text-2xl md:text-3xl font-bold">ONLINE</h1>
        {operator && (
          <div className="inline-flex shrink-0 items-center gap-2 rounded-md border bg-card px-3 py-2 text-sm font-medium shadow-sm">
            <Coins className="h-4 w-4 text-primary" />
            <span>{(walletBalance ?? 0).toLocaleString("he-IL")} קרדיטים</span>
          </div>
        )}
      </header>

      <div className="space-y-3 mb-4">
        <div className="relative">
          <Search className="absolute right-3 top-1/2 -translate-y-1/2 h-4 w-4 text-muted-foreground" />
          <Input
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            aria-label="חיפוש שיחות לפי שם, עיר או גיל"
            placeholder="שם, עיר או גיל"
            className="min-h-11 pr-9"
          />
        </div>
        <div className="flex flex-wrap gap-2">
          {FILTERS.map((f) => (
            <button
              key={f.value}
              type="button"
              onClick={() => setFilter(f.value)}
              aria-pressed={filter === f.value}
              className={`min-h-11 px-3 py-1.5 rounded-full text-sm border transition-colors ${
                filter === f.value
                  ? "bg-primary text-primary-foreground border-primary"
                  : "border-input hover:bg-accent"
              }`}
            >
              {f.label}
            </button>
          ))}
        </div>
        {characters.length > 1 && (
          <div className="flex flex-wrap gap-2">
            <button
              type="button"
              onClick={() => setCharacterFilter("all")}
              aria-pressed={characterFilter === "all"}
              className={`min-h-11 px-3 py-1 rounded-full text-xs border ${
                characterFilter === "all" ? "bg-secondary border-secondary" : "border-input"
              }`}
            >
              כל הדמויות
            </button>
            {characters.map(([id, name]) => (
              <button
                key={id}
                type="button"
                onClick={() => setCharacterFilter(id)}
                aria-pressed={characterFilter === id}
                className={`min-h-11 px-3 py-1 rounded-full text-xs border ${
                  characterFilter === id ? "bg-secondary border-secondary" : "border-input"
                }`}
              >
                {name}
              </button>
            ))}
          </div>
        )}
      </div>

      {(accessChannelState === "checking" || isLoading) && (
        <div className="space-y-2" role="status" aria-label="טוען שיחות">
          <span className="sr-only">טוען שיחות</span>
          {Array.from({ length: 5 }).map((_, i) => (
            <Skeleton key={i} className="h-20" />
          ))}
        </div>
      )}

      {accessChannelState !== "checking" && (accessChannelState === "error" || error) && (
        <div className="py-12 text-center" role="alert">
          <p className="font-medium text-destructive">לא ניתן לטעון את השיחות כרגע</p>
          <p className="mt-2 text-sm text-muted-foreground">
            {accessChannelState === "error"
              ? "החיבור המאובטח נותק. הרשימה הוסתרה עד לחיבור מחדש."
              : "אפשר לנסות שוב בעוד רגע."}
          </p>
          <Button
            variant="outline"
            className="mt-4 min-h-11"
            onClick={() => void refetch()}
            disabled={isFetching || accessChannelState !== "ready"}
          >
            <RefreshCw className={`ml-2 h-4 w-4 ${isFetching ? "animate-spin" : ""}`} />
            {isFetching ? "מנסה שוב" : "נסה שוב"}
          </Button>
        </div>
      )}

      {accessChannelState === "ready" && !isLoading && !error && !hasConversations && (
        <div className="text-center py-16">
          <MessageCircle className="h-12 w-12 mx-auto text-muted-foreground mb-3" />
          <p className="text-muted-foreground">אין שיחות</p>
        </div>
      )}

      {accessChannelState === "ready" &&
        !isLoading &&
        !error &&
        hasConversations &&
        filtered.length === 0 && (
          <div className="text-center py-16">
            <MessageCircle className="h-12 w-12 mx-auto text-muted-foreground mb-3" />
            <p className="text-muted-foreground">לא נמצאו שיחות תואמות</p>
            <Button variant="outline" className="mt-4 min-h-11" onClick={resetFilters}>
              איפוס מסננים
            </Button>
          </div>
        )}

      <div className="space-y-2">
        {accessChannelState === "ready" &&
          !isLoading &&
          !error &&
          filtered.map((c) => (
            <Link key={c.id} to="/operator/chat/$conversationId" params={{ conversationId: c.id }}>
              <Card
                className={`p-4 flex items-center gap-3 hover:bg-accent transition-colors ${c.is_sla_risk ? "border-warning/60" : ""}`}
              >
                <div className="flex -space-x-2 -space-x-reverse shrink-0">
                  <div className="h-11 w-11 rounded-full bg-muted overflow-hidden border-2 border-card">
                    {c.characters?.avatar_url ? (
                      <img
                        src={c.characters.avatar_url}
                        alt=""
                        className="h-full w-full object-cover"
                      />
                    ) : (
                      <div className="h-full w-full flex items-center justify-center font-semibold">
                        {c.characters?.name?.[0] ?? "?"}
                      </div>
                    )}
                  </div>
                  <div className="h-11 w-11 rounded-full bg-muted overflow-hidden border-2 border-card">
                    {c.profiles?.avatar_url ? (
                      <img
                        src={c.profiles.avatar_url}
                        alt=""
                        className="h-full w-full object-cover"
                      />
                    ) : (
                      <div className="h-full w-full flex items-center justify-center text-sm font-medium">
                        {c.profiles?.display_name?.[0] ?? "?"}
                      </div>
                    )}
                  </div>
                </div>
                <div className="flex-1 min-w-0">
                  <div className="flex items-center gap-2 flex-wrap">
                    <span className="font-semibold truncate">{c.characters?.name ?? "—"}</span>
                    <span className="text-xs text-muted-foreground">·</span>
                    <span className="text-xs text-muted-foreground truncate">
                      {c.profiles?.display_name ?? "לקוח"}
                    </span>
                    {c.client_context?.client_city && (
                      <span className="text-xs text-muted-foreground break-words">
                        {c.client_context.client_city}
                      </span>
                    )}
                    {c.client_context?.client_age != null && (
                      <span className="text-xs text-muted-foreground">
                        גיל {c.client_context.client_age}
                      </span>
                    )}
                    <span className="text-xs text-muted-foreground">
                      {c.client_context?.client_online === true
                        ? "פעילות לאחרונה"
                        : c.client_context?.client_online === false
                          ? "לא זוהתה פעילות"
                          : "נוכחות לא ידועה"}
                    </span>
                    <ConversationStatusBadge status={c.status} />
                    {c.client_context?.under_other_operator && (
                      <span className="text-xs font-medium">קריאה בלבד</span>
                    )}
                    {c.is_sla_risk && (
                      <span className="rounded-full bg-warning/15 px-2 py-0.5 text-[11px] font-medium text-warning">
                        בסיכון {c.sla_minutes_waiting} דק׳
                      </span>
                    )}
                  </div>
                  <div className="flex items-center justify-between gap-2 mt-1">
                    <p className="text-sm text-muted-foreground truncate">
                      {c.last_message_preview ?? "—"}
                    </p>
                    <span
                      className="text-xs text-muted-foreground shrink-0"
                      aria-label={`הודעה אחרונה: ${formatTime(c.last_message_at)}`}
                    >
                      הודעה אחרונה · {formatTime(c.last_message_at)}
                    </span>
                  </div>
                </div>
                {c.operator_unread_count > 0 && (
                  <span className="bg-primary text-primary-foreground text-xs rounded-full h-6 min-w-6 px-2 flex items-center justify-center shrink-0">
                    {c.operator_unread_count}
                  </span>
                )}
              </Card>
            </Link>
          ))}
      </div>
      {accessChannelState === "ready" && !isLoading && !error && (paging.before || data?.next) && (
        <nav className="mt-4 flex gap-2" aria-label="עמודי שיחות">
          <Button variant="outline" disabled={!paging.before} onClick={paging.previous}>
            הקודם
          </Button>
          <Button
            variant="outline"
            disabled={!data?.next}
            onClick={() => {
              if (data?.next) paging.next(data.next);
            }}
          >
            הבא
          </Button>
        </nav>
      )}
    </div>
  );
}
