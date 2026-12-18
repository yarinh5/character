import { Link } from "@tanstack/react-router";
import { useQuery } from "@tanstack/react-query";
import {
  AlertTriangle,
  ArrowLeft,
  CheckCircle2,
  Flag,
  Image,
  MessageCircle,
  RefreshCw,
  Timer,
  UsersRound,
  type LucideIcon,
} from "lucide-react";
import { supabase } from "@/integrations/supabase/client";
import type { Database } from "@/integrations/supabase/types";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip";
import { useAuth } from "@/lib/auth";

type OperationsSnapshot =
  Database["public"]["Functions"]["get_admin_operations_snapshot"]["Returns"][number];
type OperationalWaitSummary =
  Database["public"]["Functions"]["get_admin_operational_wait_summary"]["Returns"][number];
type CompletionExceptions =
  Database["public"]["Functions"]["get_admin_completion_exceptions"]["Returns"][number];

export function AdminOperationsSnapshot() {
  const { loading, role, user, session } = useAuth();
  const adminId =
    !loading && role === "admin" && user && session?.user.id === user.id ? user.id : null;

  if (!adminId) {
    return (
      <p role="status" className="mb-6 text-sm text-muted-foreground">
        נדרש חיבור מנהל מאומת להצגת המצב התפעולי.
      </p>
    );
  }

  return <AdminOperationsSnapshotContent key={adminId} adminId={adminId} />;
}

function AdminOperationsSnapshotContent({ adminId }: { adminId: string }) {
  const {
    data: snapshot,
    isLoading,
    isError,
    isFetching,
    refetch,
  } = useQuery({
    queryKey: ["admin-operations-snapshot", adminId],
    queryFn: async (): Promise<OperationsSnapshot> => {
      const { data, error } = await supabase.rpc("get_admin_operations_snapshot");
      if (error || !isValidSnapshot(data?.[0])) {
        throw new Error("admin_operations_snapshot_unavailable");
      }

      return data[0];
    },
    refetchInterval: 30_000,
    retry: false,
  });

  const {
    data: exceptions,
    isLoading: exceptionsLoading,
    isError: exceptionsError,
    isFetching: exceptionsFetching,
    refetch: refetchExceptions,
  } = useQuery({
    queryKey: ["admin-completion-exceptions", adminId],
    queryFn: async (): Promise<CompletionExceptions> => {
      const { data, error } = await supabase.rpc("get_admin_completion_exceptions");
      if (error || !isValidCompletionExceptions(data?.[0])) {
        throw new Error("admin_completion_exceptions_unavailable");
      }
      return data[0];
    },
    refetchInterval: 30_000,
    retry: false,
  });

  const {
    data: waitSummary,
    isLoading: waitSummaryLoading,
    isError: waitSummaryError,
    isFetching: waitSummaryFetching,
    refetch: refetchWaitSummary,
  } = useQuery({
    queryKey: ["admin-operational-wait-summary", adminId],
    queryFn: async (): Promise<OperationalWaitSummary> => {
      const { data, error } = await supabase.rpc("get_admin_operational_wait_summary");
      if (error || !isValidWaitSummary(data?.[0])) {
        throw new Error("admin_operational_wait_summary_unavailable");
      }

      return data[0];
    },
    refetchInterval: 30_000,
    retry: false,
  });

  return (
    <section className="mb-6" dir="rtl" aria-labelledby="admin-operations-title">
      <div className="mb-3 flex min-h-9 flex-wrap items-center justify-between gap-2">
        <div>
          <h2 id="admin-operations-title" className="text-xl font-bold md:text-2xl">
            מצב תפעולי
          </h2>
          {snapshot && (
            <p className="text-xs text-muted-foreground">
              {formatSnapshotTime(snapshot.generated_at)}
            </p>
          )}
        </div>

        <TooltipProvider>
          <Tooltip>
            <TooltipTrigger asChild>
              <Button
                type="button"
                variant="outline"
                size="icon"
                aria-label="רענון מצב תפעולי"
                className="size-11"
                onClick={() => void refetch()}
                disabled={isFetching}
              >
                <RefreshCw className={isFetching ? "animate-spin" : undefined} />
              </Button>
            </TooltipTrigger>
            <TooltipContent>רענון מצב תפעולי</TooltipContent>
          </Tooltip>
        </TooltipProvider>
      </div>

      {isLoading && !snapshot && <SnapshotSkeleton />}

      {isError && !snapshot && (
        <Card className="min-h-48" role="alert" aria-label="שגיאת טעינת מצב תפעולי">
          <CardContent className="flex min-h-48 flex-col items-center justify-center gap-3 p-6 text-center">
            <AlertTriangle className="h-5 w-5 text-destructive" aria-hidden="true" />
            <p className="text-sm text-muted-foreground">טעינת המצב התפעולי נכשלה.</p>
            <Button type="button" variant="outline" size="sm" onClick={() => void refetch()}>
              נסה שוב
            </Button>
          </CardContent>
        </Card>
      )}

      {waitSummaryError && (
        <div
          role="alert"
          aria-label={waitSummary ? "שגיאת רענון מדד זמן תגובה" : "שגיאת טעינת מדד זמן תגובה"}
          className="mb-3 flex flex-wrap items-center justify-between gap-2 rounded-md border border-warning/40 bg-warning/10 p-3 text-xs"
        >
          <span>
            {waitSummary
              ? "רענון מדד זמן התגובה נכשל. מוצגים הנתונים האחרונים שהתקבלו."
              : "טעינת מדד זמן התגובה נכשלה. שאר המדדים ממשיכים להיות זמינים."}
          </span>
          <Button
            type="button"
            variant="outline"
            size="sm"
            onClick={() => void refetchWaitSummary()}
            disabled={waitSummaryFetching}
          >
            נסה שוב
          </Button>
        </div>
      )}

      {snapshot && (
        <>
          {isError && (
            <div
              role="alert"
              aria-label="שגיאת רענון מצב תפעולי"
              className="mb-3 flex flex-wrap items-center justify-between gap-2 rounded-md border border-warning/40 bg-warning/10 p-3 text-xs"
            >
              <span>העדכון האחרון נכשל. מוצגים הנתונים האחרונים שהתקבלו.</span>
              <Button
                type="button"
                variant="outline"
                size="sm"
                onClick={() => void refetch()}
                disabled={isFetching}
              >
                נסה לרענן שוב
              </Button>
            </div>
          )}

          <div className="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-3">
            <OperationsGroup
              title="NEW ו-SLA"
              icon={Timer}
              to="/admin/operators"
              linkLabel="למסך עובדים"
            >
              <Metric label="סה״כ NEW" value={snapshot.new_total} />
              <Metric
                label="רגיל"
                value={snapshot.new_normal_count}
                icon={CheckCircle2}
                tone="normal"
              />
              <Metric
                label="אזהרה"
                value={snapshot.new_warning_count}
                icon={AlertTriangle}
                tone="warning"
              />
              <Metric
                label="קריטי"
                value={snapshot.new_critical_count}
                icon={AlertTriangle}
                tone="critical"
              />
              <Metric label="המתנה ותיקה" value={formatWait(snapshot.new_oldest_wait_seconds)} />
              <Metric label="חזרו ל-NEW" value={snapshot.new_returned_count} />
            </OperationsGroup>

            <OperationsGroup
              title="זמן תגובה תפעולי"
              subtitle="מדד עצמאי מחלון חוסר המענה"
              icon={Timer}
              to="/admin/operators"
              linkLabel="למסך עובדים"
            >
              {waitSummaryLoading && !waitSummary ? (
                <Skeleton className="col-span-full h-12 w-full" />
              ) : waitSummary ? (
                <>
                  <Metric label="ממתינות למענה" value={waitSummary.waiting_count} />
                  <Metric
                    label="עברו את היעד"
                    value={waitSummary.over_target_count}
                    tone={waitSummary.over_target_count > 0 ? "critical" : "normal"}
                  />
                  <Metric
                    label="המתנה תפעולית ותיקה"
                    value={formatWait(waitSummary.oldest_wait_seconds)}
                  />
                  <Metric label="יעד תפעולי" value={formatWait(waitSummary.target_seconds)} />
                </>
              ) : (
                <p className="col-span-full text-xs text-muted-foreground">המדד אינו זמין כרגע.</p>
              )}
            </OperationsGroup>

            <OperationsGroup
              title="כוח עבודה"
              icon={UsersRound}
              to="/admin/operators"
              linkLabel="למסך עובדים"
            >
              <Metric label="עובדים פעילים" value={snapshot.active_operator_count} />
              <Metric label="מחוברים" value={snapshot.online_operator_count} tone="normal" />
              <Metric label="לא מחוברים" value={snapshot.offline_operator_count} />
              <Metric label="מחזורי טיפול פעילים" value={snapshot.active_handling_cycle_count} />
            </OperationsGroup>

            <OperationsGroup
              title="פנייה יזומה היסטורית"
              subtitle="24 השעות האחרונות"
              icon={MessageCircle}
              to="/admin/operators"
              linkLabel="למסך עובדים"
            >
              <Metric label="פניות יזומות שנשלחו" value={snapshot.outreach_sent_count} />
              <Metric label="פניות יזומות שנענו" value={snapshot.outreach_replied_count} />
            </OperationsGroup>

            <OperationsGroup
              title="Moderation"
              icon={Flag}
              to="/admin/reports"
              linkLabel="לדיווחים"
            >
              <Metric label="דיווחי לקוחות פתוחים" value={snapshot.open_client_report_count} />
              <Metric label="דיווחי עובדים פתוחים" value={snapshot.open_operator_report_count} />
              <Metric label="חסימות פעילות" value={snapshot.active_operator_client_block_count} />
              <Metric label="לקוחות בארכיון" value={snapshot.archived_client_count} />
            </OperationsGroup>

            <OperationsGroup title="מדיה" icon={Image} to="/admin/characters" linkLabel="למדיה">
              <Metric label="סה״כ נכסים" value={snapshot.media_asset_total} />
              <Metric label="זמינים" value={snapshot.media_asset_available_count} tone="normal" />
              <Metric label="שמורים" value={snapshot.media_asset_reserved_count} />
              <Metric label="נשלחו" value={snapshot.media_asset_sent_count} />
              <Metric label="שוחזרו" value={snapshot.media_asset_restored_count} />
              <Metric label="מושבתים" value={snapshot.media_asset_disabled_count} />
              <Metric label="הזמנות פעילות" value={snapshot.active_media_reservation_count} />
              <Metric label="תגיות פעילות" value={snapshot.active_media_tag_count} />
            </OperationsGroup>

            <OperationsGroup
              title="חריגים פתוחים"
              subtitle="מקורות שרת; ללא אומדן בדפדפן"
              icon={AlertTriangle}
              to="/admin/exceptions"
              linkLabel="לפרטי חריגים"
            >
              {exceptionsLoading && !exceptions ? (
                <Skeleton className="col-span-full h-12 w-full" />
              ) : exceptions ? (
                <>
                  <Metric label="שיוך/הקצאה" value={exceptions.allocation_issue_count} />
                  <Metric label="חלוקת Gift נכשלה" value={exceptions.gift_reward_failure_count} />
                  <Metric label="Gift ללא זכאים" value={exceptions.gift_unallocated_event_count} />
                  <Metric label="ניקוי מדיה נכשל" value={exceptions.media_cleanup_failure_count} />
                  <Metric
                    label="מחיקות חסומות"
                    value={
                      exceptions.account_deletion_blocked_count +
                      exceptions.conversation_deletion_blocked_count
                    }
                  />
                  <Metric
                    label="מחיקות שנכשלו"
                    value={
                      exceptions.account_deletion_failure_count +
                      exceptions.conversation_deletion_failure_count
                    }
                  />
                </>
              ) : (
                <div className="col-span-full space-y-2 text-xs text-muted-foreground">
                  <p>מדדי החריגים אינם זמינים. שאר תמונת המצב נשמרת.</p>
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    onClick={() => void refetchExceptions()}
                    disabled={exceptionsFetching}
                  >
                    נסה שוב
                  </Button>
                </div>
              )}
              {exceptionsError && exceptions && (
                <div role="alert" className="col-span-full text-xs text-warning-ink">
                  רענון החריגים נכשל; מוצגים הנתונים האחרונים.
                </div>
              )}
            </OperationsGroup>
          </div>
        </>
      )}
    </section>
  );
}

function OperationsGroup({
  title,
  subtitle,
  icon: Icon,
  to,
  linkLabel,
  children,
}: {
  title: string;
  subtitle?: string;
  icon: LucideIcon;
  to: "/admin/operators" | "/admin/reports" | "/admin/characters" | "/admin/exceptions";
  linkLabel: string;
  children: React.ReactNode;
}) {
  return (
    <Card className="overflow-hidden">
      <CardHeader className="flex-row flex-wrap items-center justify-between gap-2 space-y-0 border-b bg-muted/25 px-4 py-3">
        <div className="flex min-w-0 items-center gap-2">
          <span className="panel-icon size-8 rounded-lg">
            <Icon className="size-4" aria-hidden="true" />
          </span>
          <div className="min-w-0">
            <CardTitle className="text-sm font-bold leading-snug">{title}</CardTitle>
            {subtitle && <p className="mt-1 text-xs text-muted-foreground">{subtitle}</p>}
          </div>
        </div>
        <Link
          to={to}
          className="inline-flex min-h-11 shrink-0 items-center gap-1 text-xs font-semibold text-primary hover:underline"
        >
          {linkLabel}
          <ArrowLeft className="h-3.5 w-3.5" aria-hidden="true" />
        </Link>
      </CardHeader>
      <CardContent className="p-4">
        <div className="grid grid-cols-2 gap-x-3 gap-y-4 sm:grid-cols-3">{children}</div>
      </CardContent>
    </Card>
  );
}

function Metric({
  label,
  value,
  icon: Icon,
  tone = "default",
}: {
  label: string;
  value: number | string;
  icon?: LucideIcon;
  tone?: "default" | "normal" | "warning" | "critical";
}) {
  const toneClass = {
    default: "text-foreground",
    normal: "text-success-ink",
    warning: "text-warning-ink",
    critical: "text-destructive",
  }[tone];

  return (
    <div className="min-w-0">
      <div className={`flex items-start gap-1 text-xs leading-snug ${toneClass}`}>
        {Icon && <Icon className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />}
        <span className="min-w-0">{label}</span>
      </div>
      <div className="mt-1 break-words text-xl font-bold tabular-nums">{value}</div>
    </div>
  );
}

function SnapshotSkeleton() {
  return (
    <div
      className="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-3"
      aria-label="טוען מצב תפעולי"
    >
      {Array.from({ length: 5 }, (_, index) => (
        <Card key={index} className="min-h-56">
          <CardHeader className="p-4 pb-3">
            <Skeleton className="h-4 w-24" />
          </CardHeader>
          <CardContent className="grid grid-cols-2 gap-4 p-4 pt-0 sm:grid-cols-3">
            {Array.from({ length: 6 }, (_, metricIndex) => (
              <Skeleton key={metricIndex} className="h-10 w-full" />
            ))}
          </CardContent>
        </Card>
      ))}
    </div>
  );
}

function formatWait(waitSeconds: number) {
  if (waitSeconds < 60) return `${waitSeconds} שנ׳`;

  const minutes = Math.floor(waitSeconds / 60);
  if (minutes < 60) return `${minutes} דק׳`;

  const hours = Math.floor(minutes / 60);
  const remainingMinutes = minutes % 60;
  return remainingMinutes > 0 ? `${hours} שע׳ ${remainingMinutes} דק׳` : `${hours} שע׳`;
}

function formatSnapshotTime(value: string) {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return "שעת עדכון לא זמינה";
  const formatted = new Intl.DateTimeFormat("he-IL", {
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  }).format(date);
  return `עודכן ${formatted}`;
}

const numericSnapshotFields: Array<keyof OperationsSnapshot> = [
  "new_total",
  "new_normal_count",
  "new_warning_count",
  "new_critical_count",
  "new_oldest_wait_seconds",
  "new_returned_count",
  "active_operator_count",
  "online_operator_count",
  "offline_operator_count",
  "active_handling_cycle_count",
  "outreach_sent_count",
  "outreach_replied_count",
  "open_client_report_count",
  "open_operator_report_count",
  "active_operator_client_block_count",
  "archived_client_count",
  "media_asset_total",
  "media_asset_available_count",
  "media_asset_reserved_count",
  "media_asset_sent_count",
  "media_asset_restored_count",
  "media_asset_disabled_count",
  "active_media_reservation_count",
  "active_media_tag_count",
];

function isValidSnapshot(value: OperationsSnapshot | undefined): value is OperationsSnapshot {
  if (
    !value ||
    typeof value.generated_at !== "string" ||
    typeof value.activity_window_started_at !== "string"
  ) {
    return false;
  }
  return numericSnapshotFields.every(
    (field) => typeof value[field] === "number" && Number.isFinite(value[field]),
  );
}

function isValidWaitSummary(
  value: OperationalWaitSummary | undefined,
): value is OperationalWaitSummary {
  if (!value) return false;
  return [
    value.waiting_count,
    value.over_target_count,
    value.oldest_wait_seconds,
    value.target_seconds,
  ].every((metric) => typeof metric === "number" && Number.isFinite(metric) && metric >= 0);
}

const completionExceptionFields: Array<keyof CompletionExceptions> = [
  "allocation_issue_count",
  "gift_reward_failure_count",
  "gift_unallocated_event_count",
  "media_cleanup_failure_count",
  "account_deletion_blocked_count",
  "account_deletion_failure_count",
  "conversation_deletion_blocked_count",
  "conversation_deletion_failure_count",
];

function isValidCompletionExceptions(
  value: CompletionExceptions | undefined,
): value is CompletionExceptions {
  return Boolean(
    value &&
    completionExceptionFields.every(
      (field) =>
        typeof value[field] === "number" && Number.isFinite(value[field]) && value[field] >= 0,
    ),
  );
}
