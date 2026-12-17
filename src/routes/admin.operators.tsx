import { createFileRoute } from "@tanstack/react-router";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useServerFn } from "@tanstack/react-start";
import { useCallback, useEffect, useRef, useState } from "react";
import {
  Activity,
  BarChart3,
  Clock3,
  Coins,
  Copy,
  Edit,
  Link as LinkIcon,
  Mail,
  Plus,
  RefreshCw,
  RotateCcw,
  Search,
  Undo2,
  UserPlus,
  UserRoundPlus,
  UserX,
} from "lucide-react";
import { PageHeader, StatusBadge } from "@/components/admin/AdminLayout";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { Skeleton } from "@/components/ui/skeleton";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogFooter,
  DialogDescription,
} from "@/components/ui/dialog";
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { toast } from "sonner";
import { watchQueueAssignments } from "@/hooks/useOperatorNewQueue";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/lib/auth";
import { AnalyticsContent } from "@/routes/operator.analytics";
import { fetchOperatorPerformance } from "@/lib/operatorPerformance";
import {
  createOperatorPointAdjustmentRequests,
  creditAdjustmentUnconfirmed,
  isAdminCreditAdjustmentReceipt,
} from "@/lib/admin-credit-adjustment";
import { adminCreateInvite } from "@/lib/invites.functions";
import { adminSendPasswordReset } from "@/lib/impersonation.functions";
import {
  adminConvertOperatorToClient,
  adminCreateOperatorUser,
  adminArchiveOperator,
  adminListOperators,
  adminPromoteClientToOperator,
  adminRestoreOperator,
  adminSetOperatorPassword,
  adminUpdateOperator,
} from "@/lib/admin-operators.functions";

export const Route = createFileRoute("/admin/operators")({
  component: OperatorsPage,
});

type Operator = {
  id: string;
  user_id: string;
  full_name: string;
  email: string | null;
  role: "admin" | "operator";
  is_active: boolean;
  availability_status: "available" | "busy" | "offline";
  created_at: string;
  deleted_at?: string | null;
  chars: number;
  active: number;
  credit_balance: number;
};

type CharacterRow = {
  id: string;
  name: string;
  avatar_url?: string | null;
  is_active?: boolean | null;
};

type HeldConversation = {
  conversation_id: string;
  character_name: string | null;
  client_display_name: string | null;
  status: string;
  last_activity_at: string;
};

type OperatorPresenceOverview = {
  operator_id: string;
  presence_status: "online" | "idle" | "offline";
  last_seen_at: string | null;
  active_work_item_count: number;
  eligible_new_queue_count: number;
  stale_returned_count: number;
  held_conversations: HeldConversation[];
};

type NewQueueOverview = {
  character_id: string;
  character_name: string;
  new_queue_count: number;
  waiting_long_count: number;
  returned_to_queue_count: number;
};

type AdminNewSlaSummary = {
  character_id: string;
  character_name: string;
  total_new: number;
  warning_count: number;
  critical_count: number;
  oldest_wait_seconds: number;
  eligible_operator_count: number;
};

function formatLastSeen(value: string | null) {
  if (!value) return "לא נצפה";

  const minutes = Math.max(0, Math.floor((Date.now() - new Date(value).getTime()) / 60_000));
  if (minutes < 1) return "נראה כעת";
  if (minutes < 60) return `לפני ${minutes} דק׳`;

  const hours = Math.floor(minutes / 60);
  return hours < 24 ? `לפני ${hours} שע׳` : new Date(value).toLocaleDateString("he-IL");
}

function formatWaitSeconds(value: number) {
  if (value < 60) return `${value} שנ׳`;
  const minutes = Math.floor(value / 60);
  if (minutes < 60) return `${minutes} דק׳`;
  return `${Math.floor(minutes / 60)} שע׳`;
}

function PresenceBadge({ status }: { status: OperatorPresenceOverview["presence_status"] }) {
  const labels = { online: "מחובר", idle: "לא פעיל", offline: "מנותק" } as const;
  const classes = {
    online: "bg-emerald-500/10 text-emerald-700 dark:text-emerald-300",
    idle: "bg-amber-500/10 text-amber-700 dark:text-amber-300",
    offline: "bg-muted text-muted-foreground",
  } as const;

  return (
    <span className={`inline-flex rounded-full px-2 py-0.5 text-xs font-medium ${classes[status]}`}>
      {labels[status]}
    </span>
  );
}

function OperatorsPage() {
  const { session, user, role, loading } = useAuth();
  const adminId =
    !loading && role === "admin" && user && session?.user.id === user.id ? user.id : null;

  return adminId ? (
    <OperatorWorkspace key={adminId} adminId={adminId} />
  ) : (
    <p role="status">נדרש חיבור מנהל מאומת.</p>
  );
}

function OperatorWorkspace({ adminId }: { adminId: string }) {
  const qc = useQueryClient();
  const [beginPointAdjustment] = useState(() => createOperatorPointAdjustmentRequests(adminId));
  const listOperators = useServerFn(adminListOperators);
  const [createOpen, setCreateOpen] = useState(false);
  const [inviteOpen, setInviteOpen] = useState(false);
  const [promoteOpen, setPromoteOpen] = useState(false);
  const [editing, setEditing] = useState<Operator | null>(null);
  const [assignOp, setAssignOp] = useState<Operator | null>(null);
  const [performanceOp, setPerformanceOp] = useState<Operator | null>(null);
  const [monitoringOp, setMonitoringOp] = useState<Operator | null>(null);
  const [creditsOp, setCreditsOp] = useState<Operator | null>(null);
  const [resetOp, setResetOp] = useState<Operator | null>(null);
  const [archiveOp, setArchiveOp] = useState<Operator | null>(null);
  const [restoreOp, setRestoreOp] = useState<Operator | null>(null);
  const [convertOp, setConvertOp] = useState<Operator | null>(null);
  const [createdInvite, setCreatedInvite] = useState<{ token: string; email: string } | null>(null);
  const [showArchived, setShowArchived] = useState(false);
  const [search, setSearch] = useState("");
  const [activityFilter, setActivityFilter] = useState<"all" | "active" | "inactive">("all");

  const listQuery = useQuery({
    queryKey: ["admin-operators", adminId, showArchived],
    queryFn: async () =>
      (await listOperators({ data: { show_archived_only: showArchived } })) as Operator[],
  });

  const presenceQuery = useQuery({
    queryKey: ["admin-operator-presence-overview", adminId],
    queryFn: async () => {
      const { data, error } = await supabase.rpc("get_admin_operator_presence_overview");
      if (error) throw error;
      return (data ?? []) as OperatorPresenceOverview[];
    },
    refetchInterval: 30_000,
  });

  const newQueueQuery = useQuery({
    queryKey: ["admin-new-queue-overview", adminId],
    queryFn: async () => {
      const { data, error } = await supabase.rpc("get_admin_new_queue_overview");
      if (error) throw error;
      return (data ?? []) as NewQueueOverview[];
    },
    refetchInterval: 30_000,
  });

  const newSlaQuery = useQuery({
    queryKey: ["admin-new-sla-summary", adminId],
    queryFn: async () => {
      const { data, error } = await supabase.rpc("get_admin_new_sla_summary");
      if (error) throw error;
      return (data ?? []) as AdminNewSlaSummary[];
    },
    refetchInterval: 30_000,
  });

  const refresh = useCallback(() => {
    qc.invalidateQueries({ queryKey: ["admin-operators"] });
    qc.invalidateQueries({ queryKey: ["admin-users"] });
  }, [qc]);

  const refreshCreditData = useCallback(() => {
    refresh();
    qc.invalidateQueries({ queryKey: ["admin-operator-performance"] });
    qc.invalidateQueries({ queryKey: ["admin-operator-credits"] });
  }, [qc, refresh]);

  const refreshMonitoring = useCallback(() => {
    qc.invalidateQueries({ queryKey: ["admin-operator-presence-overview"] });
    qc.invalidateQueries({ queryKey: ["admin-new-queue-overview"] });
    qc.invalidateQueries({ queryKey: ["admin-new-sla-summary"] });
  }, [qc]);

  useEffect(() => {
    const walletChannel = supabase
      .channel(`admin-operator-points-${adminId}`)
      .on(
        "postgres_changes",
        { event: "UPDATE", schema: "public", table: "operator_point_wallets" },
        refreshCreditData,
      )
      .subscribe();
    const stopMonitoring = watchQueueAssignments(
      `admin-operator-monitoring-${adminId}`,
      refreshMonitoring,
    );

    return () => {
      void supabase.removeChannel(walletChannel);
      stopMonitoring();
    };
  }, [adminId, refreshCreditData, refreshMonitoring]);

  const operators = listQuery.data ?? [];
  const normalizedSearch = search.trim().toLocaleLowerCase("he");
  const filteredOperators = operators.filter((operator) => {
    const matchesSearch =
      !normalizedSearch ||
      [operator.full_name, operator.email]
        .filter(Boolean)
        .some((value) => value!.toLocaleLowerCase("he").includes(normalizedSearch));
    const matchesActivity =
      activityFilter === "all" ||
      (activityFilter === "active" ? operator.is_active : !operator.is_active);
    return matchesSearch && matchesActivity;
  });
  const filtersActive = Boolean(normalizedSearch || activityFilter !== "all");
  const resetFilters = () => {
    setSearch("");
    setActivityFilter("all");
  };

  const presenceData = presenceQuery.data;
  const newQueueData = newQueueQuery.data;
  const newSlaData = newSlaQuery.data;
  const presenceByOperator = new Map((presenceData ?? []).map((item) => [item.operator_id, item]));
  const newQueueTotals = (newQueueData ?? []).reduce(
    (totals, item) => ({
      total: totals.total + item.new_queue_count,
      waiting: totals.waiting + item.waiting_long_count,
      returned: totals.returned + item.returned_to_queue_count,
    }),
    { total: 0, waiting: 0, returned: 0 },
  );
  const newSlaTotals = (newSlaData ?? []).reduce(
    (totals, item) => ({
      total: totals.total + item.total_new,
      warning: totals.warning + item.warning_count,
      critical: totals.critical + item.critical_count,
      oldest: Math.max(totals.oldest, item.oldest_wait_seconds),
    }),
    { total: 0, warning: 0, critical: 0, oldest: 0 },
  );
  const onlineOperators = presenceData
    ? presenceData.filter((item) => item.presence_status === "online").length
    : null;

  return (
    <div className="max-w-7xl mx-auto p-4 md:p-8" dir="rtl">
      <PageHeader
        title="עובדים"
        description="ניהול עובדים, הזמנות, סטטוס ושיוך לדמויות ממקום אחד"
        actions={
          <div className="flex flex-wrap gap-2">
            <Button variant="outline" onClick={() => setPromoteOpen(true)}>
              <UserRoundPlus className="h-4 w-4 ml-1" /> הפוך לקוח לעובד
            </Button>
            <Button variant="outline" onClick={() => setInviteOpen(true)}>
              <Mail className="h-4 w-4 ml-1" /> הזמן עובד
            </Button>
            <Button onClick={() => setCreateOpen(true)}>
              <Plus className="h-4 w-4 ml-1" /> צור עובד חדש
            </Button>
          </div>
        }
      />

      <div className="mb-6 grid grid-cols-2 gap-3 md:grid-cols-3 xl:grid-cols-6">
        <MonitoringStat
          label="עובדים מחוברים"
          value={onlineOperators ?? (presenceQuery.isLoading ? "טוען..." : "לא זמין")}
        />
        <MonitoringStat
          label="פניות NEW"
          value={newSlaData ? newSlaTotals.total : newSlaQuery.isLoading ? "טוען..." : "לא זמין"}
        />
        <MonitoringStat
          label="אזהרת SLA"
          value={newSlaData ? newSlaTotals.warning : newSlaQuery.isLoading ? "טוען..." : "לא זמין"}
        />
        <MonitoringStat
          label="חריגה קריטית"
          value={newSlaData ? newSlaTotals.critical : newSlaQuery.isLoading ? "טוען..." : "לא זמין"}
        />
        <MonitoringStat
          label="הוותיקה ביותר"
          value={
            newSlaData
              ? formatWaitSeconds(newSlaTotals.oldest)
              : newSlaQuery.isLoading
                ? "טוען..."
                : "לא זמין"
          }
        />
        <MonitoringStat
          label="חזרו לתור"
          value={
            newQueueData ? newQueueTotals.returned : newQueueQuery.isLoading ? "טוען..." : "לא זמין"
          }
        />
      </div>

      <div className="mb-6 grid gap-3 lg:grid-cols-3">
        <MonitoringSourceState
          label="נוכחות עובדים"
          retryLabel="נוכחות"
          dataAvailable={presenceData !== undefined}
          query={presenceQuery}
        />
        <MonitoringSourceState
          label="תור NEW"
          retryLabel="תור NEW"
          dataAvailable={newQueueData !== undefined}
          query={newQueueQuery}
        />
        <MonitoringSourceState
          label="סיכום SLA"
          retryLabel="SLA"
          dataAvailable={newSlaData !== undefined}
          query={newSlaQuery}
        />
      </div>

      <Card>
        <CardContent className="p-0">
          <div className="flex flex-wrap items-center justify-between gap-3 border-b px-4 py-3">
            <div>
              <div className="text-sm font-medium">טבלת עובדים</div>
              <div className="text-xs text-muted-foreground">
                במצב רגיל מוצגים עובדים פעילים/לא פעילים בלבד. במצב ארכיון מוצגים רק עובדים שנמחקו.
              </div>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              <Button
                type="button"
                variant="outline"
                size="sm"
                onClick={() => void listQuery.refetch()}
                disabled={listQuery.isFetching}
              >
                <RefreshCw className={`h-4 w-4 ${listQuery.isFetching ? "animate-spin" : ""}`} />
                רענן רשימה
              </Button>
              <label className="flex items-center gap-2 text-sm">
                <span>הצג עובדים שנמחקו בלבד</span>
                <Switch checked={showArchived} onCheckedChange={setShowArchived} />
              </label>
            </div>
          </div>

          <div className="grid gap-3 border-b px-4 py-4 md:grid-cols-[minmax(0,1fr)_auto_auto] md:items-center">
            <label className="relative block">
              <Search className="pointer-events-none absolute right-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
              <Input
                type="search"
                value={search}
                onChange={(event) => setSearch(event.target.value)}
                placeholder="חיפוש לפי שם או אימייל"
                aria-label="חיפוש לפי שם או אימייל"
                className="pr-9"
              />
            </label>
            <div role="group" aria-label="סינון פעילות" className="flex flex-wrap gap-2">
              <Button
                type="button"
                size="sm"
                variant={activityFilter === "all" ? "default" : "outline"}
                onClick={() => setActivityFilter("all")}
              >
                הכול
              </Button>
              <Button
                type="button"
                size="sm"
                variant={activityFilter === "active" ? "default" : "outline"}
                onClick={() => setActivityFilter("active")}
              >
                פעילים
              </Button>
              <Button
                type="button"
                size="sm"
                variant={activityFilter === "inactive" ? "default" : "outline"}
                onClick={() => setActivityFilter("inactive")}
              >
                לא פעילים
              </Button>
            </div>
            <Button
              type="button"
              variant="ghost"
              size="sm"
              onClick={resetFilters}
              disabled={!filtersActive}
            >
              איפוס מסננים
            </Button>
            <p className="text-xs text-muted-foreground md:col-span-3">
              {filteredOperators.length} מתוך {operators.length} עובדים ברשימה שנטענה
            </p>
          </div>

          {listQuery.isLoading && listQuery.data === undefined && (
            <div className="p-6" role="status" aria-label="טוען רשימת עובדים">
              <Skeleton className="h-32" />
            </div>
          )}
          {listQuery.isError && listQuery.data === undefined && (
            <ReadError
              label="שגיאת טעינת רשימת העובדים"
              message="טעינת רשימת העובדים נכשלה."
              retryLabel="נסה לטעון שוב"
              busy={listQuery.isFetching}
              onRetry={() => void listQuery.refetch()}
            />
          )}
          {listQuery.data !== undefined && listQuery.isError && (
            <ReadError
              cached
              label="שגיאת רענון רשימת העובדים"
              message="רענון רשימת העובדים נכשל. הנתונים השמורים עדיין מוצגים."
              retryLabel="נסה לרענן שוב"
              busy={listQuery.isFetching}
              onRetry={() => void listQuery.refetch()}
            />
          )}
          {listQuery.data !== undefined && listQuery.isFetching && !listQuery.isError && (
            <p role="status" className="border-b px-4 py-3 text-sm text-muted-foreground">
              מרענן את רשימת העובדים...
            </p>
          )}
          {listQuery.data !== undefined && operators.length === 0 && (
            <p className="text-center text-muted-foreground py-12">
              {showArchived ? "אין עובדים שנמחקו" : "אין עובדים עדיין"}
            </p>
          )}
          {listQuery.data !== undefined &&
            operators.length > 0 &&
            filteredOperators.length === 0 && (
              <div className="py-12 text-center">
                <p className="text-sm text-muted-foreground">לא נמצאו עובדים התואמים למסננים</p>
              </div>
            )}
          {listQuery.data !== undefined && filteredOperators.length > 0 && (
            <div className="divide-y">
              {filteredOperators.map((operator) => {
                const monitoring = presenceByOperator.get(operator.id);
                return (
                  <div
                    key={operator.id}
                    role="article"
                    aria-label={operator.full_name}
                    className="grid grid-cols-[40px_minmax(100px,0.75fr)_minmax(160px,1fr)_minmax(120px,auto)_minmax(420px,auto)] items-center gap-x-4 gap-y-3 p-4 max-xl:grid-cols-[auto_minmax(0,1fr)_auto] max-md:grid-cols-[auto_minmax(0,1fr)]"
                  >
                    <div className="h-10 w-10 rounded-full bg-muted overflow-hidden justify-self-start">
                      <div className="h-full w-full flex items-center justify-center text-sm font-medium">
                        {(operator.full_name ?? operator.email ?? "?")[0]?.toUpperCase()}
                      </div>
                    </div>

                    <div className="min-w-0 justify-self-stretch">
                      <div className="font-medium truncate">{operator.full_name}</div>
                      <div className="mt-1 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-muted-foreground">
                        {monitoring ? (
                          <>
                            <PresenceBadge status={monitoring.presence_status} />
                            <span>{formatLastSeen(monitoring.last_seen_at)}</span>
                            <span>{monitoring.active_work_item_count} בטיפול</span>
                          </>
                        ) : (
                          <span>ניטור לא זמין</span>
                        )}
                      </div>
                    </div>

                    <div
                      className="min-w-0 justify-self-stretch truncate text-left text-xs text-muted-foreground"
                      dir="ltr"
                    >
                      {operator.email ?? "-"}
                    </div>

                    <div className="min-w-0 justify-self-stretch">
                      {operator.role === "admin" && (
                        <span className="inline-flex w-fit text-xs px-2 py-0.5 rounded-full font-medium bg-primary/10 text-primary">
                          מנהל שפועל גם כעובד
                        </span>
                      )}
                    </div>

                    <div className="flex flex-wrap items-center justify-end gap-3 min-w-0 max-xl:col-span-2 max-xl:col-start-2 max-xl:row-start-2 max-xl:justify-start max-md:col-span-2 max-md:col-start-1">
                      <div className="shrink-0">
                        {operator.deleted_at ? (
                          <StatusBadge status="archived" />
                        ) : (
                          <OperatorActiveToggle operator={operator} onDone={refresh} />
                        )}
                      </div>
                      <div className="flex min-w-0 max-w-full flex-wrap items-center justify-end gap-2">
                        <Button
                          size="icon"
                          variant="ghost"
                          onClick={() => setMonitoringOp(operator)}
                          title={`ניטור עובד: ${operator.full_name}`}
                          aria-label={`ניטור עובד: ${operator.full_name}`}
                        >
                          <Activity className="h-4 w-4" />
                        </Button>
                        <Button
                          size="icon"
                          variant="ghost"
                          onClick={() => setPerformanceOp(operator)}
                          title={`ביצועי עובד: ${operator.full_name}`}
                          aria-label={`ביצועי עובד: ${operator.full_name}`}
                        >
                          <BarChart3 className="h-4 w-4" />
                        </Button>
                        <Button
                          size="sm"
                          variant="outline"
                          className="shrink-0 whitespace-nowrap"
                          onClick={() => setCreditsOp(operator)}
                          aria-label={`ניהול נקודות עבור ${operator.full_name}`}
                        >
                          <Coins className="h-4 w-4 ml-1" /> ניהול נקודות
                        </Button>
                        <Button
                          size="icon"
                          variant="ghost"
                          onClick={() => setAssignOp(operator)}
                          title="שיוך דמויות"
                          aria-label={`שיוך דמויות עבור ${operator.full_name}`}
                        >
                          <LinkIcon className="h-4 w-4" />
                        </Button>
                        <Button
                          size="icon"
                          variant="ghost"
                          onClick={() => setEditing(operator)}
                          title="עריכת עובד"
                          aria-label={`עריכת ${operator.full_name}`}
                        >
                          <Edit className="h-4 w-4" />
                        </Button>
                        {operator.role !== "admin" && !operator.deleted_at && (
                          <Button
                            size="icon"
                            variant="ghost"
                            onClick={() => setResetOp(operator)}
                            title="איפוס סיסמה"
                            aria-label={`איפוס סיסמה עבור ${operator.full_name}`}
                          >
                            <RotateCcw className="h-4 w-4" />
                          </Button>
                        )}
                        {operator.deleted_at && (
                          <Button
                            size="icon"
                            variant="ghost"
                            onClick={() => setRestoreOp(operator)}
                            title="שחזר עובד"
                            aria-label={`שחזור ${operator.full_name}`}
                          >
                            <Undo2 className="h-4 w-4" />
                          </Button>
                        )}
                        <Button
                          size="icon"
                          variant="ghost"
                          onClick={() => setArchiveOp(operator)}
                          disabled={Boolean(operator.deleted_at) || operator.role === "admin"}
                          title={operator.role === "admin" ? "לא ניתן לארכב מנהל" : "השבתת עובד"}
                          aria-label={`${
                            operator.role === "admin" ? "לא ניתן לארכב מנהל" : "השבתת"
                          } ${operator.full_name}`}
                        >
                          <UserX className="h-4 w-4" />
                        </Button>
                        {operator.role !== "admin" && !operator.deleted_at && (
                          <Button
                            size="icon"
                            variant="ghost"
                            onClick={() => setConvertOp(operator)}
                            title="הפוך ללקוח"
                            aria-label={`הפיכת ${operator.full_name} ללקוח`}
                          >
                            <UserPlus className="h-4 w-4" />
                          </Button>
                        )}
                      </div>
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </CardContent>
      </Card>

      {createOpen && (
        <CreateOperatorDialog
          adminId={adminId}
          onClose={() => setCreateOpen(false)}
          onDone={() => {
            setCreateOpen(false);
            refresh();
          }}
        />
      )}
      {inviteOpen && (
        <CreateInviteDialog
          adminId={adminId}
          onClose={() => setInviteOpen(false)}
          onCreated={(token, email) => {
            setInviteOpen(false);
            setCreatedInvite({ token, email });
          }}
        />
      )}
      {createdInvite && (
        <InviteLinkDialog
          token={createdInvite.token}
          email={createdInvite.email}
          onClose={() => setCreatedInvite(null)}
        />
      )}
      {promoteOpen && (
        <PromoteClientDialog
          adminId={adminId}
          onClose={() => setPromoteOpen(false)}
          onDone={() => {
            setPromoteOpen(false);
            refresh();
          }}
        />
      )}
      {editing && (
        <EditOperatorDialog
          operator={editing}
          onClose={() => setEditing(null)}
          onDone={() => {
            setEditing(null);
            refresh();
          }}
        />
      )}
      {assignOp && (
        <AssignCharactersDialog
          adminId={adminId}
          operator={assignOp}
          onClose={() => setAssignOp(null)}
          onDone={() => {
            setAssignOp(null);
            refresh();
          }}
        />
      )}
      {performanceOp && (
        <OperatorPerformanceDialog
          key={`${adminId}:${performanceOp.id}`}
          adminId={adminId}
          operator={performanceOp}
          onClose={() => setPerformanceOp(null)}
        />
      )}
      {monitoringOp && (
        <OperatorMonitoringDialog
          operator={monitoringOp}
          overview={presenceByOperator.get(monitoringOp.id)}
          loading={presenceQuery.isLoading && presenceData === undefined}
          refreshing={presenceQuery.isFetching}
          error={presenceQuery.isError}
          dataAvailable={presenceData !== undefined}
          onRetry={() => void presenceQuery.refetch()}
          onClose={() => setMonitoringOp(null)}
        />
      )}
      {creditsOp && (
        <OperatorCreditsDialog
          adminId={adminId}
          operator={creditsOp}
          beginAdjustment={beginPointAdjustment}
          onClose={() => setCreditsOp(null)}
          onChanged={refreshCreditData}
        />
      )}
      {resetOp && <ResetPasswordDialog operator={resetOp} onClose={() => setResetOp(null)} />}
      {archiveOp && (
        <ArchiveOperatorConfirm
          operator={archiveOp}
          onClose={() => setArchiveOp(null)}
          onDone={() => {
            setArchiveOp(null);
            refresh();
          }}
        />
      )}
      {restoreOp && (
        <RestoreOperatorConfirm
          operator={restoreOp}
          onClose={() => setRestoreOp(null)}
          onDone={() => {
            setRestoreOp(null);
            refresh();
          }}
        />
      )}
      {convertOp && (
        <ConvertOperatorConfirm
          operator={convertOp}
          onClose={() => setConvertOp(null)}
          onDone={() => {
            setConvertOp(null);
            refresh();
          }}
        />
      )}
    </div>
  );
}

function ReadError({
  label,
  message,
  retryLabel,
  busy,
  onRetry,
  cached = false,
}: {
  label: string;
  message: string;
  retryLabel: string;
  busy: boolean;
  onRetry: () => void;
  cached?: boolean;
}) {
  return (
    <div
      role="alert"
      aria-label={label}
      className={`m-4 rounded-md border p-4 text-sm ${
        cached
          ? "border-amber-500/30 bg-amber-500/5 text-amber-800 dark:text-amber-200"
          : "border-destructive/30 bg-destructive/5 text-destructive"
      }`}
    >
      <p>{message}</p>
      <Button
        type="button"
        variant="outline"
        size="sm"
        className="mt-3"
        onClick={onRetry}
        disabled={busy}
      >
        <RefreshCw className={`h-4 w-4 ${busy ? "animate-spin" : ""}`} />
        {busy ? "מנסה שוב" : retryLabel}
      </Button>
    </div>
  );
}

function MonitoringSourceState({
  label,
  retryLabel,
  dataAvailable,
  query,
}: {
  label: string;
  retryLabel: string;
  dataAvailable: boolean;
  query: {
    isLoading: boolean;
    isFetching: boolean;
    isError: boolean;
    refetch: () => unknown;
  };
}) {
  if (query.isLoading && !dataAvailable) {
    return (
      <div role="status" aria-label={`טוען ${label}`} className="rounded-md border p-3">
        <Skeleton className="h-10" />
      </div>
    );
  }
  if (query.isError) {
    return (
      <ReadError
        cached={dataAvailable}
        label={`שגיאת ${dataAvailable ? "רענון" : "טעינת"} ${label}`}
        message={
          dataAvailable
            ? `רענון ${label} נכשל. המידע השמור עדיין מוצג.`
            : `טעינת ${label} נכשלה. מקורות הניטור האחרים נשארים זמינים.`
        }
        retryLabel={`נסה ${dataAvailable ? "לרענן" : "לטעון"} ${retryLabel} שוב`}
        busy={query.isFetching}
        onRetry={() => void query.refetch()}
      />
    );
  }
  if (dataAvailable && query.isFetching) {
    return (
      <p role="status" className="rounded-md border p-3 text-sm text-muted-foreground">
        מרענן {label}...
      </p>
    );
  }
  return null;
}

type OperatorCreditTransaction = {
  id: string;
  amount: number;
  balance_after: number;
  event_type: string;
  reason: string | null;
  created_at: string;
  metadata: unknown | null;
};

function MonitoringStat({ label, value }: { label: string; value: number | string }) {
  return (
    <Card aria-label={`${label}: ${value}`}>
      <CardContent className="p-4">
        <div className="text-2xl font-semibold tabular-nums">{value}</div>
        <div className="mt-1 text-xs text-muted-foreground">{label}</div>
      </CardContent>
    </Card>
  );
}

function OperatorMonitoringDialog({
  operator,
  overview,
  loading,
  refreshing,
  error,
  dataAvailable,
  onRetry,
  onClose,
}: {
  operator: Operator;
  overview: OperatorPresenceOverview | undefined;
  loading: boolean;
  refreshing: boolean;
  error: boolean;
  dataAvailable: boolean;
  onRetry: () => void;
  onClose: () => void;
}) {
  const heldConversations = overview?.held_conversations ?? [];

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-2xl" dir="rtl">
        <DialogHeader>
          <DialogTitle className="flex items-center gap-2">
            <Activity className="h-5 w-5" /> ניטור עובד: {operator.full_name}
          </DialogTitle>
          <DialogDescription>
            תצוגת מעקב בלבד. אין פעולות הקצאה או שינוי שיחה במסך זה.
          </DialogDescription>
        </DialogHeader>

        {loading && (
          <div role="status" aria-label="טוען ניטור עובד">
            <Skeleton className="h-44" />
          </div>
        )}
        {!loading && error && !overview && (
          <ReadError
            label={`שגיאת ${dataAvailable ? "רענון" : "טעינת"} נוכחות עובדים`}
            message={
              dataAvailable
                ? "רענון נתוני נוכחות העובד נכשל ואין מידע זמין להצגה."
                : "נתוני נוכחות העובד אינם זמינים כרגע."
            }
            retryLabel={dataAvailable ? "נסה לרענן נוכחות שוב" : "נסה לטעון נוכחות שוב"}
            busy={refreshing}
            onRetry={onRetry}
          />
        )}
        {!loading && !error && dataAvailable && !overview && (
          <div className="rounded-md border p-4 text-sm text-muted-foreground">
            <p>נתוני נוכחות העובד אינם זמינים.</p>
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="mt-3"
              onClick={onRetry}
              disabled={refreshing}
            >
              <RefreshCw className={`h-4 w-4 ${refreshing ? "animate-spin" : ""}`} />
              {refreshing ? "מנסה שוב" : "נסה לטעון נוכחות שוב"}
            </Button>
          </div>
        )}
        {overview && (
          <div className="space-y-5">
            {error && (
              <ReadError
                cached
                label="שגיאת רענון נוכחות עובדים"
                message="רענון נוכחות העובד נכשל. המידע השמור עדיין מוצג."
                retryLabel="נסה לרענן נוכחות שוב"
                busy={refreshing}
                onRetry={onRetry}
              />
            )}
            <div className="flex flex-wrap items-center gap-3 text-sm">
              <PresenceBadge status={overview.presence_status} />
              <span className="inline-flex items-center gap-1 text-muted-foreground">
                <Clock3 className="h-4 w-4" /> {formatLastSeen(overview.last_seen_at)}
              </span>
            </div>

            <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
              <MonitoringStat label="שיחות בטיפול" value={overview.active_work_item_count} />
              <MonitoringStat label="פניות NEW מתאימות" value={overview.eligible_new_queue_count} />
              <MonitoringStat label="timeout שחזרו (24ש)" value={overview.stale_returned_count} />
            </div>

            <div>
              <div className="mb-2 text-sm font-medium">שיחות שהעובד מחזיק כעת</div>
              {heldConversations.length === 0 ? (
                <p className="text-sm text-muted-foreground">אין שיחות פעילות בטיפול העובד.</p>
              ) : (
                <div className="divide-y rounded-md border">
                  {heldConversations.map((conversation) => (
                    <div
                      key={conversation.conversation_id}
                      className="flex flex-wrap items-center justify-between gap-2 p-3 text-sm"
                    >
                      <div>
                        <div className="font-medium">{conversation.character_name ?? "דמות"}</div>
                        <div className="text-xs text-muted-foreground">
                          {conversation.client_display_name ?? "לקוח"}
                        </div>
                      </div>
                      <div className="text-left text-xs text-muted-foreground">
                        <div>{conversation.status}</div>
                        <div>{formatLastSeen(conversation.last_activity_at)}</div>
                      </div>
                    </div>
                  ))}
                </div>
              )}
            </div>
          </div>
        )}
      </DialogContent>
    </Dialog>
  );
}

function OperatorCreditsDialog({
  adminId,
  operator,
  beginAdjustment,
  onClose,
  onChanged,
}: {
  adminId: string;
  operator: Operator;
  beginAdjustment: ReturnType<typeof createOperatorPointAdjustmentRequests>;
  onClose: () => void;
  onChanged: () => void;
}) {
  const qc = useQueryClient();
  const [amount, setAmount] = useState("");
  const [reason, setReason] = useState("");
  const [busy, setBusy] = useState(false);
  const inFlight = useRef(false);

  const { data, isLoading, error } = useQuery({
    queryKey: ["admin-operator-credits", adminId, operator.id],
    queryFn: async () => {
      const [walletResult, transactionsResult] = await Promise.all([
        supabase
          .from("operator_point_wallets")
          .select("balance, lifetime_earned, lifetime_adjusted")
          .eq("operator_id", operator.id)
          .maybeSingle(),
        supabase
          .from("operator_point_transactions")
          .select("id, amount, balance_after, event_type, reason, created_at, metadata")
          .eq("operator_id", operator.id)
          .order("created_at", { ascending: false })
          .limit(30),
      ]);

      if (walletResult.error) throw walletResult.error;
      if (transactionsResult.error) throw transactionsResult.error;

      return {
        wallet: walletResult.data ?? { balance: 0, lifetime_earned: 0, lifetime_adjusted: 0 },
        transactions: (transactionsResult.data ?? []) as OperatorCreditTransaction[],
      };
    },
  });

  const adjust = async () => {
    if (inFlight.current) return;
    const parsedAmount = Number(amount);
    if (!Number.isFinite(parsedAmount) || parsedAmount === 0) {
      toast.error("יש להזין כמות נקודות תקינה ושונה מאפס");
      return;
    }
    if (reason.trim().length < 3) {
      toast.error("חובה להזין סיבה לפעולה");
      return;
    }

    inFlight.current = true;
    setBusy(true);
    try {
      const request = await beginAdjustment(operator.id, parsedAmount, reason.trim());
      const { data: receipt, error } = await supabase.rpc("admin_adjust_operator_points", {
        _operator_id: operator.id,
        _amount: parsedAmount,
        _reason: reason.trim(),
        _idempotency_key: request.key,
      });
      if (error) {
        if (error.message.includes("insufficient_operator_points")) {
          toast.error("לא ניתן להפחית נקודות מתחת לאפס");
        } else {
          toast.error("עדכון נקודות העובד נכשל: " + error.message);
        }
        return;
      }

      if (!isAdminCreditAdjustmentReceipt(receipt, request.key)) {
        toast.error(creditAdjustmentUnconfirmed);
        return;
      }
      request.confirm();
      toast.success(parsedAmount > 0 ? "נקודות נוספו לעובד" : "נקודות הופחתו מהעובד");
      setAmount("");
      setReason("");
      onChanged();
      qc.invalidateQueries({ queryKey: ["admin-operator-credits", adminId, operator.id] });
    } catch {
      toast.error(creditAdjustmentUnconfirmed);
    } finally {
      inFlight.current = false;
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-3xl max-h-[88vh] overflow-y-auto" dir="rtl">
        <DialogHeader>
          <DialogTitle>ניהול נקודות - {operator.full_name}</DialogTitle>
          <DialogDescription>
            התאמות נרשמות ב־Operator Points וביומן הביקורת, ללא יחס כספי.
          </DialogDescription>
        </DialogHeader>

        {isLoading && <Skeleton className="h-72" />}
        {!isLoading && error && (
          <p className="text-sm text-destructive text-center py-8">טעינת נקודות העובד נכשלה.</p>
        )}
        {!isLoading && data && (
          <div className="space-y-5">
            <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 text-sm">
              <CreditStat label="נקודות זמינות" value={data.wallet.balance} />
              <CreditStat label="סך הכל נצברו" value={data.wallet.lifetime_earned} />
              <CreditStat label="התאמות מנהל" value={data.wallet.lifetime_adjusted} />
            </div>

            <div className="grid gap-3 rounded-md border p-4">
              <div>
                <Label htmlFor="operator-credit-amount">כמות לשינוי</Label>
                <Input
                  id="operator-credit-amount"
                  type="number"
                  value={amount}
                  onChange={(event) => setAmount(event.target.value)}
                  placeholder="לדוגמה 10 או -5"
                  dir="ltr"
                />
              </div>
              <div>
                <Label htmlFor="operator-credit-reason">סיבה לפעולה</Label>
                <Input
                  id="operator-credit-reason"
                  value={reason}
                  onChange={(event) => setReason(event.target.value)}
                  placeholder="חובה לתיעוד ביומן הביקורת"
                />
              </div>
              <Button onClick={adjust} disabled={busy}>
                <Coins className="h-4 w-4 ml-1" />
                {busy ? "מעדכן..." : "עדכן נקודות"}
              </Button>
            </div>

            <div>
              <h3 className="text-sm font-medium mb-2">פעולות נקודות אחרונות</h3>
              {data.transactions.length === 0 && (
                <p className="text-sm text-muted-foreground py-4">אין פעולות נקודות להצגה.</p>
              )}
              {data.transactions.length > 0 && (
                <div className="space-y-2">
                  {data.transactions.map((transaction) => (
                    <div key={transaction.id} className="rounded-md border p-3 text-sm">
                      <div className="flex items-center justify-between gap-3">
                        <span
                          className={
                            transaction.amount >= 0
                              ? "font-semibold text-success"
                              : "font-semibold text-destructive"
                          }
                        >
                          {transaction.amount > 0 ? "+" : ""}
                          {transaction.amount}
                        </span>
                        <span className="text-xs text-muted-foreground">
                          {new Date(transaction.created_at).toLocaleString("he-IL")}
                        </span>
                      </div>
                      <div className="mt-1 text-xs text-muted-foreground">
                        {transaction.event_type} · יתרה אחרי: {transaction.balance_after}
                      </div>
                      {transaction.reason && <p className="mt-1">{transaction.reason}</p>}
                      {getTransactionSource(transaction.metadata) && (
                        <p className="mt-1 text-xs text-muted-foreground">
                          מקור: {getTransactionSource(transaction.metadata)}
                        </p>
                      )}
                    </div>
                  ))}
                </div>
              )}
            </div>
          </div>
        )}
      </DialogContent>
    </Dialog>
  );
}

function CreditStat({ label, value }: { label: string; value: number }) {
  return (
    <div className="rounded-md border p-3">
      <div className="text-xs text-muted-foreground">{label}</div>
      <div className="mt-1 text-xl font-semibold">{value.toLocaleString("he-IL")}</div>
    </div>
  );
}

function getTransactionSource(metadata: unknown) {
  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) return null;
  const source = (metadata as { source?: unknown }).source;
  return typeof source === "string" ? source : null;
}

function OperatorPerformanceDialog({
  adminId,
  operator,
  onClose,
}: {
  adminId: string;
  operator: Operator;
  onClose: () => void;
}) {
  const performanceQuery = useQuery({
    queryKey: ["admin-operator-performance", adminId, operator.id],
    queryFn: () => fetchOperatorPerformance(operator.id),
  });
  const currentData =
    performanceQuery.data?.operator?.id === operator.id ? performanceQuery.data : undefined;
  const initialLoading = performanceQuery.isLoading && performanceQuery.data === undefined;
  const initialError = performanceQuery.isError && performanceQuery.data === undefined;
  const refreshError = performanceQuery.isError && currentData !== undefined;
  const missingRefreshError =
    performanceQuery.isError && performanceQuery.data !== undefined && !currentData;
  const unavailable =
    performanceQuery.isSuccess && performanceQuery.data !== undefined && !currentData;

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-5xl max-h-[88vh] overflow-y-auto" dir="rtl">
        <DialogHeader>
          <DialogTitle>ביצועי עובד - {operator.full_name}</DialogTitle>
          <DialogDescription>ביצועים חודשיים, מכירות מתנות ולקוחות משלמים.</DialogDescription>
        </DialogHeader>
        {initialLoading && (
          <div role="status" aria-label="טוען ביצועי עובד">
            <Skeleton className="h-96" />
          </div>
        )}
        {initialError && (
          <ReadError
            label="שגיאת טעינת ביצועי עובד"
            message="טעינת ביצועי העובד נכשלה."
            retryLabel="נסה לטעון שוב"
            busy={performanceQuery.isFetching}
            onRetry={() => void performanceQuery.refetch()}
          />
        )}
        {missingRefreshError && (
          <ReadError
            label="שגיאת רענון ביצועי עובד"
            message="רענון ביצועי העובד נכשל ואין נתונים זמינים להצגה."
            retryLabel="נסה לרענן שוב"
            busy={performanceQuery.isFetching}
            onRetry={() => void performanceQuery.refetch()}
          />
        )}
        {unavailable && (
          <div className="rounded-md border py-12 text-center text-sm text-muted-foreground">
            לא נמצאו נתוני עובד עבור העובד שנבחר.
          </div>
        )}
        {currentData && (
          <>
            {performanceQuery.isFetching && !refreshError && (
              <p role="status" className="rounded-md border p-3 text-sm text-muted-foreground">
                מרענן את ביצועי העובד...
              </p>
            )}
            {refreshError && (
              <ReadError
                cached
                label="שגיאת רענון ביצועי עובד"
                message="רענון ביצועי העובד נכשל. הנתונים השמורים עדיין מוצגים."
                retryLabel="נסה לרענן שוב"
                busy={performanceQuery.isFetching}
                onRetry={() => void performanceQuery.refetch()}
              />
            )}
            <AnalyticsContent data={currentData} viewer={{ role: "admin", userId: adminId }} />
          </>
        )}
      </DialogContent>
    </Dialog>
  );
}

function OperatorActiveToggle({ operator, onDone }: { operator: Operator; onDone: () => void }) {
  const update = useServerFn(adminUpdateOperator);
  const [busy, setBusy] = useState(false);
  const isProtectedAdmin = operator.role === "admin";

  const toggle = async (checked: boolean) => {
    if (isProtectedAdmin && !checked) {
      toast.error("לא ניתן להשבית חשבון מנהל");
      return;
    }

    setBusy(true);
    try {
      await update({
        data: {
          operator_id: operator.id,
          full_name: operator.full_name,
          is_active: checked,
          availability_status: checked ? "available" : "offline",
        },
      });
      toast.success(checked ? "העובד הופעל" : "העובד הושבת");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <label
      className="inline-flex shrink-0 items-center gap-2 rounded-md border px-3 py-1.5 text-xs"
      title={isProtectedAdmin ? "לא ניתן להשבית מנהל" : undefined}
    >
      <span className="min-w-12 whitespace-nowrap text-center">
        {operator.is_active ? "פעיל" : "לא פעיל"}
      </span>
      <Switch
        checked={operator.is_active}
        onCheckedChange={toggle}
        disabled={busy || isProtectedAdmin}
      />
    </label>
  );
}

// The API may return fewer rows than requested. A partial list must never be
// submitted as a whole-roster selection.
async function readRoster<T>(
  page: (
    from: number,
    to: number,
  ) => PromiseLike<{
    data: T[] | null;
    count: number | null;
    error: unknown;
  }>,
) {
  const rows: T[] = [];
  let total: number | undefined;
  for (;;) {
    const { data, count, error } = await page(rows.length, rows.length + 499);
    if (error) throw error;
    if (
      !data ||
      count === null ||
      !Number.isInteger(count) ||
      (total !== undefined && total !== count) ||
      rows.length + data.length > count ||
      (!data.length && rows.length < count)
    ) {
      throw new Error("incomplete_assignment_roster");
    }
    total = count;
    rows.push(...data);
    if (rows.length === total) return rows;
  }
}

function readAssignmentCharacters() {
  return readRoster<CharacterRow>((from, to) =>
    supabase
      .from("characters")
      .select("id, name, avatar_url, is_active", { count: "exact" })
      .order("name")
      .order("id")
      .range(from, to),
  );
}

function useInitialAssignments(queryKey: string, adminId: string, explicitExclusions = false) {
  const {
    data: chars,
    isFetching,
    isPending,
    isError,
  } = useQuery({
    queryKey: [queryKey, adminId],
    queryFn: readAssignmentCharacters,
  });
  const [excluded, setExcluded] = useState(new Set<string>());
  const selectedChars = new Set(
    chars?.filter((char) => char.is_active && !excluded.has(char.id)).map((char) => char.id),
  );
  const toggle = (id: string) => {
    const next = new Set(excluded);
    if (next.has(id)) next.delete(id);
    else next.add(id);
    setExcluded(next);
  };
  // On onboarding only, an empty list means resolve defaults at activation,
  // including characters added while an invitation was pending.
  const characterIds = excluded.size ? Array.from(selectedChars).sort() : [];
  const error = isError
    ? "טעינת הדמויות נכשלה"
    : !explicitExclusions && excluded.size && characterIds.length === 0
      ? "בשיוך ידני יש לבחור לפחות דמות אחת"
      : null;
  return {
    chars,
    isLoading: isFetching || isPending,
    selectedChars,
    toggle,
    characterIds,
    excludedIds: Array.from(excluded).sort(),
    error,
  };
}

function CharacterChecklist({
  chars,
  selected,
  onToggle,
  activeOnly = false,
  disabled,
}: {
  chars: CharacterRow[];
  selected: Set<string>;
  onToggle: (id: string) => void;
  activeOnly?: boolean;
  disabled?: (char: CharacterRow) => boolean;
}) {
  const visible = activeOnly ? chars.filter((char) => char.is_active) : chars;

  return (
    <div className="border rounded-md max-h-56 overflow-y-auto p-2 space-y-1">
      {visible.map((char) => (
        <label
          key={char.id}
          className="flex items-center gap-3 p-2 rounded hover:bg-accent cursor-pointer"
        >
          <Checkbox
            checked={selected.has(char.id)}
            disabled={disabled?.(char)}
            onCheckedChange={() => onToggle(char.id)}
          />
          <div className="h-8 w-8 rounded-full bg-muted overflow-hidden">
            {char.avatar_url ? (
              <img src={char.avatar_url} alt="" className="h-full w-full object-cover" />
            ) : (
              <div className="h-full w-full flex items-center justify-center text-xs">
                {char.name[0]}
              </div>
            )}
          </div>
          <span className="text-sm">{char.name}</span>
          {char.is_active === false && (
            <span className="text-xs text-muted-foreground mr-auto">לא פעילה</span>
          )}
        </label>
      ))}
      {visible.length === 0 && (
        <div className="text-xs text-muted-foreground text-center py-3">אין דמויות זמינות</div>
      )}
    </div>
  );
}

function CreateOperatorDialog({
  adminId,
  onClose,
  onDone,
}: {
  adminId: string;
  onClose: () => void;
  onDone: () => void;
}) {
  const create = useServerFn(adminCreateOperatorUser);
  const {
    chars,
    isLoading,
    selectedChars,
    toggle,
    characterIds,
    error: assignmentError,
  } = useInitialAssignments("admin-create-operator-chars", adminId);
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [fullName, setFullName] = useState("");
  const [isActive, setIsActive] = useState(true);
  const [busy, setBusy] = useState(false);

  const submit = async () => {
    if (isLoading || assignmentError) return;
    if (!email.trim() || !password || !fullName.trim())
      return toast.error("נא למלא שם, אימייל וסיסמה זמנית");
    if (password.length < 8) return toast.error("הסיסמה חייבת להיות לפחות 8 תווים");
    const operationSlot = `operator-provision:${adminId}:${email.trim().toLowerCase()}`;
    let operationId: string;
    try {
      operationId = sessionStorage.getItem(operationSlot) ?? crypto.randomUUID();
      sessionStorage.setItem(operationSlot, operationId);
    } catch {
      return toast.error("לא ניתן לשמור את מזהה הפעולה לצורך ניסיון חוזר");
    }
    setBusy(true);
    try {
      await create({
        data: {
          email: email.trim(),
          password,
          full_name: fullName.trim(),
          is_active: isActive,
          character_ids: characterIds,
          operation_id: operationId,
        },
      });
      try {
        if (sessionStorage.getItem(operationSlot) === operationId)
          sessionStorage.removeItem(operationSlot);
      } catch {
        // The confirmed server receipt remains authoritative.
      }
      toast.success("עובד חדש נוצר בצורה מאובטחת");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent dir="rtl" className="max-w-lg max-h-[90vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>יצירת עובד חדש</DialogTitle>
          <DialogDescription>
            יצירת משתמש Auth ועובד מתבצעת דרך server function עם בדיקת מנהל. הסיסמה זמנית וניתן
            לשלוח איפוס לאחר מכן.
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-3">
          <div>
            <Label htmlFor="operator-create-full-name">שם מלא</Label>
            <Input
              id="operator-create-full-name"
              value={fullName}
              onChange={(event) => setFullName(event.target.value)}
            />
          </div>
          <div>
            <Label htmlFor="operator-create-email">אימייל</Label>
            <Input
              id="operator-create-email"
              type="email"
              dir="ltr"
              value={email}
              onChange={(event) => setEmail(event.target.value)}
            />
          </div>
          <div>
            <Label htmlFor="operator-create-password">סיסמה זמנית</Label>
            <Input
              id="operator-create-password"
              type="password"
              dir="ltr"
              value={password}
              onChange={(event) => setPassword(event.target.value)}
            />
          </div>
          <div className="flex items-center justify-between">
            <Label htmlFor="operator-create-active">חשבון פעיל</Label>
            <Switch id="operator-create-active" checked={isActive} onCheckedChange={setIsActive} />
          </div>
          <div role="group" aria-labelledby="operator-create-characters-label">
            <p id="operator-create-characters-label" className="text-sm font-medium leading-none">
              שיוך לדמויות פעילות (למעט החרגות קודמות)
            </p>
            {assignmentError && (
              <p role="alert" className="text-sm text-destructive">
                {assignmentError}
              </p>
            )}
            {isLoading ? (
              <Skeleton className="h-32 mt-2" />
            ) : (
              <CharacterChecklist
                chars={chars ?? []}
                selected={selectedChars}
                onToggle={toggle}
                activeOnly
              />
            )}
          </div>
        </div>
        <DialogFooter>
          <Button onClick={submit} disabled={busy || isLoading || !!assignmentError}>
            {busy ? "יוצר..." : "צור עובד"}
          </Button>
          <Button variant="outline" onClick={onClose}>
            ביטול
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function PromoteClientDialog({
  adminId,
  onClose,
  onDone,
}: {
  adminId: string;
  onClose: () => void;
  onDone: () => void;
}) {
  const promote = useServerFn(adminPromoteClientToOperator);
  const {
    chars,
    isLoading,
    selectedChars,
    toggle,
    characterIds,
    error: assignmentError,
  } = useInitialAssignments("admin-promote-client-chars", adminId);
  const [email, setEmail] = useState("");
  const [fullName, setFullName] = useState("");
  const [isActive, setIsActive] = useState(true);
  const [busy, setBusy] = useState(false);

  const submit = async () => {
    if (isLoading || assignmentError) return;
    if (!email.trim() || !fullName.trim()) return toast.error("נא למלא שם ואימייל");
    setBusy(true);
    try {
      await promote({
        data: {
          email: email.trim(),
          full_name: fullName.trim(),
          is_active: isActive,
          character_ids: characterIds,
        },
      });
      toast.success("הלקוח הועבר לתפקיד עובד");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent dir="rtl" className="max-w-lg max-h-[90vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>הפיכת לקוח לעובד</DialogTitle>
          <DialogDescription>
            הפעולה תעדכן תפקיד בצורה עקבית ותיצור או תפעיל רשומת עובד, בלי למחוק היסטוריה קיימת.
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-3">
          <div>
            <Label htmlFor="operator-convert-email">אימייל של לקוח קיים</Label>
            <Input
              id="operator-convert-email"
              type="email"
              dir="ltr"
              value={email}
              onChange={(event) => setEmail(event.target.value)}
            />
          </div>
          <div>
            <Label htmlFor="operator-convert-full-name">שם עובד</Label>
            <Input
              id="operator-convert-full-name"
              value={fullName}
              onChange={(event) => setFullName(event.target.value)}
            />
          </div>
          <div className="flex items-center justify-between">
            <Label htmlFor="operator-convert-active">חשבון עובד פעיל</Label>
            <Switch id="operator-convert-active" checked={isActive} onCheckedChange={setIsActive} />
          </div>
          <div role="group" aria-labelledby="operator-convert-characters-label">
            <p id="operator-convert-characters-label" className="text-sm font-medium leading-none">
              שיוך לדמויות פעילות (למעט החרגות קודמות)
            </p>
            {assignmentError && (
              <p role="alert" className="text-sm text-destructive">
                {assignmentError}
              </p>
            )}
            {isLoading ? (
              <Skeleton className="h-32 mt-2" />
            ) : (
              <CharacterChecklist
                chars={chars ?? []}
                selected={selectedChars}
                onToggle={toggle}
                activeOnly
              />
            )}
          </div>
        </div>
        <DialogFooter>
          <Button onClick={submit} disabled={busy || isLoading || !!assignmentError}>
            {busy ? "שומר..." : "הפוך לעובד"}
          </Button>
          <Button variant="outline" onClick={onClose}>
            ביטול
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function CreateInviteDialog({
  adminId,
  onClose,
  onCreated,
}: {
  adminId: string;
  onClose: () => void;
  onCreated: (token: string, email: string) => void;
}) {
  const create = useServerFn(adminCreateInvite);
  const {
    chars,
    isLoading,
    selectedChars,
    toggle,
    characterIds,
    excludedIds,
    error: assignmentError,
  } = useInitialAssignments("admin-operator-invite-chars", adminId, true);
  const [email, setEmail] = useState("");
  const [fullName, setFullName] = useState("");
  const [busy, setBusy] = useState(false);

  const submit = async () => {
    if (isLoading || assignmentError) return;
    if (!email.trim() || !fullName.trim()) return toast.error("נא למלא שם ואימייל");
    setBusy(true);
    try {
      const result = await create({
        data: {
          email: email.trim(),
          full_name: fullName.trim(),
          character_ids: characterIds,
          excluded_character_ids: excludedIds,
        },
      });
      toast.success("הזמנה נוצרה");
      onCreated(result.token, email.trim());
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent dir="rtl" className="max-w-lg max-h-[90vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>הזמנת עובד במייל</DialogTitle>
          <DialogDescription>תיווצר הזמנה לעובד עם קישור אישי לקביעת סיסמה.</DialogDescription>
        </DialogHeader>
        <div className="space-y-3">
          <div>
            <Label htmlFor="operator-assign-full-name">שם מלא</Label>
            <Input
              id="operator-assign-full-name"
              value={fullName}
              onChange={(event) => setFullName(event.target.value)}
            />
          </div>
          <div>
            <Label htmlFor="operator-assign-email">אימייל</Label>
            <Input
              id="operator-assign-email"
              dir="ltr"
              type="email"
              value={email}
              onChange={(event) => setEmail(event.target.value)}
            />
          </div>
          <div role="group" aria-labelledby="operator-assign-characters-label">
            <p id="operator-assign-characters-label" className="text-sm font-medium leading-none">
              שיוך לדמויות פעילות (למעט החרגות קודמות)
            </p>
            {assignmentError && (
              <p role="alert" className="text-sm text-destructive">
                {assignmentError}
              </p>
            )}
            {isLoading ? (
              <Skeleton className="h-32 mt-2" />
            ) : (
              <CharacterChecklist
                chars={chars ?? []}
                selected={selectedChars}
                onToggle={toggle}
                activeOnly
              />
            )}
          </div>
        </div>
        <DialogFooter>
          <Button onClick={submit} disabled={busy || isLoading || !!assignmentError}>
            {busy ? "יוצר..." : "צור הזמנה"}
          </Button>
          <Button variant="outline" onClick={onClose}>
            ביטול
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function InviteLinkDialog({
  token,
  email,
  onClose,
}: {
  token: string;
  email: string;
  onClose: () => void;
}) {
  const url = `${window.location.origin}/accept-invite/${token}`;
  const copy = async () => {
    await navigator.clipboard.writeText(url);
    toast.success("קישור ההזמנה הועתק");
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent dir="rtl">
        <DialogHeader>
          <DialogTitle>הזמנה נוצרה</DialogTitle>
          <DialogDescription>
            שלח את הקישור הבא אל <strong dir="ltr">{email}</strong>. שליחת מייל אוטומטית תלויה
            בהגדרות SMTP.
          </DialogDescription>
        </DialogHeader>
        <div className="p-3 bg-muted rounded-md break-all text-xs font-mono" dir="ltr">
          {url}
        </div>
        <DialogFooter>
          <Button onClick={copy}>
            <Copy className="h-4 w-4 ml-1" /> העתק קישור
          </Button>
          <Button variant="outline" onClick={onClose}>
            סגור
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function EditOperatorDialog({
  operator,
  onClose,
  onDone,
}: {
  operator: Operator;
  onClose: () => void;
  onDone: () => void;
}) {
  const update = useServerFn(adminUpdateOperator);
  const [fullName, setFullName] = useState(operator.full_name);
  const [isActive, setIsActive] = useState(operator.is_active);
  const [status, setStatus] = useState(operator.availability_status);
  const [busy, setBusy] = useState(false);
  const isProtectedAdmin = operator.role === "admin";

  const submit = async () => {
    setBusy(true);
    try {
      const nextIsActive = isProtectedAdmin ? true : isActive;
      await update({
        data: {
          operator_id: operator.id,
          full_name: fullName.trim(),
          is_active: nextIsActive,
          availability_status: nextIsActive ? status : "offline",
        },
      });
      toast.success("העובד עודכן");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent dir="rtl">
        <DialogHeader>
          <DialogTitle>עריכת עובד</DialogTitle>
          <DialogDescription>
            אימייל מנוהל דרך Supabase Auth ולכן מוצג לקריאה בלבד בשלב הזה.
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-3">
          <div>
            <Label htmlFor="operator-edit-full-name">שם מלא</Label>
            <Input
              id="operator-edit-full-name"
              value={fullName}
              onChange={(event) => setFullName(event.target.value)}
            />
          </div>
          <div>
            <Label htmlFor="operator-edit-email">אימייל</Label>
            <Input
              id="operator-edit-email"
              value={operator.email ?? ""}
              readOnly
              dir="ltr"
              className="bg-muted"
            />
          </div>
          <div>
            <Label htmlFor="operator-edit-availability">סטטוס זמינות</Label>
            <Select
              value={status}
              onValueChange={(value) => setStatus(value as Operator["availability_status"])}
            >
              <SelectTrigger id="operator-edit-availability">
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="available">זמין</SelectItem>
                <SelectItem value="busy">עסוק</SelectItem>
                <SelectItem value="offline">לא מחובר</SelectItem>
              </SelectContent>
            </Select>
          </div>
          <div className="flex items-center justify-between">
            <Label htmlFor="operator-edit-active">חשבון עובד פעיל</Label>
            <Switch
              id="operator-edit-active"
              checked={isProtectedAdmin ? true : isActive}
              onCheckedChange={setIsActive}
              disabled={isProtectedAdmin}
            />
          </div>
        </div>
        <DialogFooter>
          <Button onClick={submit} disabled={busy}>
            {busy ? "שומר..." : "שמור"}
          </Button>
          <Button variant="outline" onClick={onClose}>
            ביטול
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function AssignCharactersDialog({
  adminId,
  operator,
  onClose,
  onDone,
}: {
  adminId: string;
  operator: Operator;
  onClose: () => void;
  onDone: () => void;
}) {
  const { data, isFetching, isError, refetch } = useQuery({
    queryKey: ["admin-op-chars", adminId, operator.id],
    queryFn: async () => {
      const [chars, assigns] = await Promise.all([
        readAssignmentCharacters(),
        readRoster<{ character_id: string }>((from, to) =>
          supabase
            .from("character_operator_assignments")
            .select("character_id", { count: "exact" })
            .eq("operator_id", operator.id)
            .order("character_id")
            .range(from, to),
        ),
      ]);
      return {
        chars,
        assigned: new Set(assigns.map((assignment) => assignment.character_id)),
      };
    },
  });

  const [changes, setChanges] = useState(new Map<string, boolean>());
  const [busy, setBusy] = useState(false);
  const current = new Set(data?.assigned);
  for (const [id, checked] of changes) {
    if (checked) current.add(id);
    else current.delete(id);
  }
  const toggle = (id: string) => {
    const next = new Map(changes);
    const checked = !current.has(id);
    if (checked === data?.assigned.has(id)) next.delete(id);
    else next.set(id, checked);
    setChanges(next);
  };

  const tooManyChanges = changes.size > 50;
  const saveDisabled = !data || isFetching || isError || busy || !changes.size || tooManyChanges;
  const save = async () => {
    if (saveDisabled) return;
    setBusy(true);
    try {
      const ids = Array.from(changes.keys());
      const { data: changed, error } = await supabase.rpc(
        "admin_change_operator_character_assignments",
        {
          _operator_id: operator.id,
          _add: ids.filter((id) => changes.get(id)),
          _remove: ids.filter((id) => !changes.get(id)),
        },
      );
      if (error) throw error;
      // A receipt of zero is valid on retry when the first write already committed.
      if (!Number.isInteger(changed) || changed < 0 || changed > ids.length) {
        throw new Error("operator_assignments_not_confirmed");
      }
      toast.success("שיוכי הדמויות נשמרו");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-lg max-h-[85vh] overflow-y-auto" dir="rtl">
        <DialogHeader>
          <DialogTitle>שיוך דמויות - {operator.full_name}</DialogTitle>
          <DialogDescription>
            הסרת שיוך תישמר גם לאחר הפעלה מחדש של העובד או הדמות.
          </DialogDescription>
        </DialogHeader>
        {isFetching && <Skeleton className="h-40" />}
        {isError && (
          <div role="alert" className="text-sm text-destructive">
            טעינת שיוכי הדמויות נכשלה
            <Button variant="ghost" disabled={isFetching} onClick={() => void refetch()}>
              נסה שוב
            </Button>
          </div>
        )}
        {!isFetching && !isError && data && (
          <CharacterChecklist
            chars={data.chars}
            selected={current}
            onToggle={toggle}
            disabled={(char) =>
              busy || ((!operator.is_active || !char.is_active) && !data.assigned.has(char.id))
            }
          />
        )}
        {tooManyChanges && (
          <p role="alert" className="text-sm text-destructive">
            ניתן לשמור עד 50 שינויים בכל פעם
          </p>
        )}
        <DialogFooter>
          <Button onClick={save} disabled={saveDisabled}>
            שמור
          </Button>
          <Button variant="outline" onClick={onClose}>
            ביטול
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function ResetPasswordDialog({ operator, onClose }: { operator: Operator; onClose: () => void }) {
  const send = useServerFn(adminSendPasswordReset);
  const setOperatorPassword = useServerFn(adminSetOperatorPassword);
  const [password, setPassword] = useState("");
  const [confirmation, setConfirmation] = useState("");
  const [busy, setBusy] = useState<"set" | "email" | null>(null);

  const submit = async (mode: "set" | "email") => {
    if (busy) return;
    if (mode === "set") {
      if (password.length < 8 || password.length > 128) {
        return toast.error("הסיסמה חייבת להכיל בין 8 ל־128 תווים");
      }
      if (password !== confirmation) return toast.error("הסיסמאות אינן זהות");
    }
    setBusy(mode);
    try {
      if (mode === "set") {
        await setOperatorPassword({ data: { operator_id: operator.id, password } });
        toast.success("הסיסמה החדשה נשמרה");
      } else {
        await send({ data: { user_id: operator.user_id } });
        toast.success("נשלח אימייל איפוס סיסמה");
      }
      onClose();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(null);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => !open && !busy && onClose()}>
      <DialogContent dir="rtl">
        <DialogHeader>
          <DialogTitle>איפוס סיסמה</DialogTitle>
          <DialogDescription>איפוס סיסמה לחשבון של {operator.full_name}.</DialogDescription>
        </DialogHeader>
        <Tabs
          dir="rtl"
          defaultValue="email"
          onValueChange={() => {
            setPassword("");
            setConfirmation("");
          }}
        >
          <TabsList aria-label="שיטת איפוס סיסמה" className="grid w-full grid-cols-2">
            <TabsTrigger value="email" disabled={!!busy}>
              איפוס במייל
            </TabsTrigger>
            <TabsTrigger value="set" disabled={!!busy}>
              קבע סיסמה
            </TabsTrigger>
          </TabsList>
          <TabsContent value="email" className="space-y-4 pt-2">
            <p className="text-sm text-muted-foreground">
              העובד יקבל קישור במייל ויבחר בעצמו סיסמה חדשה.
            </p>
            <DialogFooter>
              <Button type="button" onClick={() => void submit("email")} disabled={!!busy}>
                {busy === "email" ? "שולח..." : "שלח קישור איפוס במייל"}
              </Button>
              <Button type="button" variant="ghost" onClick={onClose} disabled={!!busy}>
                ביטול
              </Button>
            </DialogFooter>
          </TabsContent>
          <TabsContent value="set" className="pt-2">
            <form
              className="space-y-4"
              onSubmit={(event) => {
                event.preventDefault();
                void submit("set");
              }}
            >
              <div className="space-y-2">
                <Label htmlFor="operator-reset-password">סיסמה חדשה</Label>
                <Input
                  id="operator-reset-password"
                  type="password"
                  autoComplete="new-password"
                  value={password}
                  onChange={(event) => setPassword(event.target.value)}
                  minLength={8}
                  maxLength={128}
                  required
                  disabled={!!busy}
                />
              </div>
              <div className="space-y-2">
                <Label htmlFor="operator-reset-confirmation">אימות סיסמה</Label>
                <Input
                  id="operator-reset-confirmation"
                  type="password"
                  autoComplete="new-password"
                  value={confirmation}
                  onChange={(event) => setConfirmation(event.target.value)}
                  minLength={8}
                  maxLength={128}
                  required
                  disabled={!!busy}
                />
              </div>
              <DialogFooter>
                <Button type="submit" disabled={!!busy}>
                  {busy === "set" ? "שומר..." : "קבע סיסמה"}
                </Button>
                <Button type="button" variant="ghost" onClick={onClose} disabled={!!busy}>
                  ביטול
                </Button>
              </DialogFooter>
            </form>
          </TabsContent>
        </Tabs>
      </DialogContent>
    </Dialog>
  );
}

function ArchiveOperatorConfirm({
  operator,
  onClose,
  onDone,
}: {
  operator: Operator;
  onClose: () => void;
  onDone: () => void;
}) {
  const archive = useServerFn(adminArchiveOperator);
  const [busy, setBusy] = useState(false);

  const submit = async () => {
    setBusy(true);
    try {
      await archive({
        data: { operator_id: operator.id },
      });
      toast.success("העובד הושבת");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <AlertDialog open onOpenChange={(open) => !open && onClose()}>
      <AlertDialogContent dir="rtl">
        <AlertDialogHeader>
          <AlertDialogTitle>השבתת עובד</AlertDialogTitle>
          <AlertDialogDescription>
            העובד {operator.full_name} יישאר בהיסטוריה, בהודעות, בניקוד ובהערות, אבל לא יוכל לפעול
            כעובד פעיל.
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel>ביטול</AlertDialogCancel>
          <AlertDialogAction
            onClick={submit}
            disabled={busy}
            className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
          >
            {busy ? "משבית..." : "השבת עובד"}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  );
}

function RestoreOperatorConfirm({
  operator,
  onClose,
  onDone,
}: {
  operator: Operator;
  onClose: () => void;
  onDone: () => void;
}) {
  const restore = useServerFn(adminRestoreOperator);
  const [busy, setBusy] = useState(false);

  const submit = async () => {
    setBusy(true);
    try {
      await restore({
        data: { operator_id: operator.id },
      });
      toast.success("העובד שוחזר כלא פעיל");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <AlertDialog open onOpenChange={(open) => !open && onClose()}>
      <AlertDialogContent dir="rtl">
        <AlertDialogHeader>
          <AlertDialogTitle>שחזור עובד</AlertDialogTitle>
          <AlertDialogDescription>
            העובד {operator.full_name} יחזור לרשימת העובדים הרגילה, אך יישאר לא פעיל עד שתפעיל אותו
            ידנית. כל ההיסטוריה, ההודעות, הניקוד וההערות נשמרים ללא שינוי.
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel>ביטול</AlertDialogCancel>
          <AlertDialogAction onClick={submit} disabled={busy}>
            {busy ? "משחזר..." : "שחזר עובד"}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  );
}

function ConvertOperatorConfirm({
  operator,
  onClose,
  onDone,
}: {
  operator: Operator;
  onClose: () => void;
  onDone: () => void;
}) {
  const convert = useServerFn(adminConvertOperatorToClient);
  const [busy, setBusy] = useState(false);

  const submit = async () => {
    setBusy(true);
    try {
      await convert({ data: { operator_id: operator.id } });
      toast.success("העובד הועבר לתפקיד לקוח");
      onDone();
    } catch (error) {
      toast.error((error as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <AlertDialog open onOpenChange={(open) => !open && onClose()}>
      <AlertDialogContent dir="rtl">
        <AlertDialogHeader>
          <AlertDialogTitle>הפיכת עובד ללקוח</AlertDialogTitle>
          <AlertDialogDescription>
            הפעולה תסיר את תפקיד העובד, תוודא שיש פרופיל לקוח, ותשאיר את כל ההיסטוריה ללא מחיקה
            פיזית.
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel>ביטול</AlertDialogCancel>
          <AlertDialogAction onClick={submit} disabled={busy}>
            {busy ? "שומר..." : "הפוך ללקוח"}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  );
}
