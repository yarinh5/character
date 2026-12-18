import { createFileRoute } from "@tanstack/react-router";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useEffect } from "react";
import { Bar, BarChart, CartesianGrid, XAxis, YAxis } from "recharts";
import { Award, BarChart3, Clock, Gift, RefreshCw, Sparkles, Users } from "lucide-react";
import { useMediaViewUrl } from "@/hooks/useMediaViewUrl";
import { useOperator } from "@/components/operator/OperatorLayout";
import { useAuth } from "@/lib/auth";
import { supabase } from "@/integrations/supabase/client";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { ChartContainer, ChartTooltip, ChartTooltipContent } from "@/components/ui/chart";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import {
  fetchOperatorGiftSales,
  fetchOperatorPerformance,
  formatChange,
  formatResponseTime,
  type GiftSalesViewer,
  type OperatorPerformanceSummary,
} from "@/lib/operatorPerformance";

export const Route = createFileRoute("/operator/analytics")({
  component: OperatorAnalyticsPage,
});

function OperatorAnalyticsPage() {
  const { operator: contextOperator } = useOperator();
  const { session, loading: authLoading } = useAuth();
  const sessionUserId = session?.user.id;
  const operator =
    !authLoading && sessionUserId && contextOperator?.user_id === sessionUserId
      ? contextOperator
      : null;
  const qc = useQueryClient();

  const performanceQuery = useQuery({
    queryKey: ["operator-performance", operator?.id, operator?.user_id],
    enabled: Boolean(operator?.id && operator?.user_id),
    queryFn: () => fetchOperatorPerformance(operator!.id),
  });

  const currentData =
    operator && performanceQuery.data?.operator?.id === operator.id
      ? performanceQuery.data
      : undefined;
  const initialLoading = Boolean(
    operator && performanceQuery.isLoading && performanceQuery.data === undefined,
  );
  const initialError = Boolean(operator && performanceQuery.isError && !currentData);
  const refreshing = Boolean(currentData && performanceQuery.isFetching);
  const refreshError = Boolean(currentData && performanceQuery.isError);
  const unavailableSummary = Boolean(
    operator && performanceQuery.isSuccess && performanceQuery.data !== undefined && !currentData,
  );

  useEffect(() => {
    if (!operator?.id || !operator.user_id) return;
    const channel = supabase
      .channel(`operator-performance-${operator.id}`)
      .on(
        "postgres_changes",
        {
          event: "UPDATE",
          schema: "public",
          table: "operator_point_wallets",
          filter: `operator_id=eq.${operator.id}`,
        },
        () => qc.invalidateQueries({ queryKey: ["operator-performance", operator.id] }),
      )
      .subscribe();

    return () => {
      void supabase.removeChannel(channel);
    };
  }, [operator?.id, operator?.user_id, qc]);

  return (
    <div className="max-w-6xl mx-auto p-4 md:p-8 space-y-6">
      <header>
        <h1 className="text-2xl md:text-3xl font-bold">ביצועים</h1>
        <p className="text-sm text-muted-foreground mt-1">
          סיכום פעילות ו-Operator Points פנימיות על בסיס החודש והיסטוריה חודשית.
        </p>
      </header>

      {!operator && (
        <UnavailablePerformanceState message="אין חשבון עובד פעיל להצגת נתוני ביצועים." />
      )}
      {initialLoading && <AnalyticsSkeleton />}
      {initialError && (
        <PerformanceReadError
          refreshing={performanceQuery.isFetching}
          onRetry={() => void performanceQuery.refetch()}
        />
      )}
      {unavailableSummary && (
        <UnavailablePerformanceState message="לא נמצאו נתוני עובד עבור החשבון הפעיל." />
      )}
      {operator && currentData && (
        <>
          {refreshing && !refreshError && (
            <div
              role="status"
              aria-label="מרענן נתוני ביצועים"
              className="rounded-lg border border-border bg-muted/50 px-4 py-3 text-sm text-muted-foreground"
            >
              מרענן את נתוני הביצועים...
            </div>
          )}
          {refreshError && (
            <PerformanceReadError
              cached
              refreshing={performanceQuery.isFetching}
              onRetry={() => void performanceQuery.refetch()}
            />
          )}
          <AnalyticsContent
            data={currentData}
            viewer={{ role: "operator", userId: operator.user_id }}
          />
        </>
      )}
    </div>
  );
}

function PerformanceReadError({
  cached = false,
  refreshing,
  onRetry,
}: {
  cached?: boolean;
  refreshing: boolean;
  onRetry: () => void;
}) {
  return (
    <div
      role="alert"
      aria-label={cached ? "שגיאת רענון נתוני ביצועים" : "שגיאת טעינת נתוני ביצועים"}
      className="rounded-lg border border-destructive/30 bg-destructive/5 p-4 text-sm text-destructive"
    >
      <p>
        {cached
          ? "רענון נתוני הביצועים נכשל. הנתונים המוצגים לא עודכנו."
          : "לא ניתן לטעון את נתוני הביצועים כרגע."}
      </p>
      <Button
        type="button"
        variant="outline"
        size="sm"
        className="mt-3"
        onClick={onRetry}
        disabled={refreshing}
      >
        <RefreshCw className={`h-4 w-4 ${refreshing ? "animate-spin" : ""}`} />
        {refreshing ? "מנסה לטעון" : cached ? "נסה לרענן שוב" : "נסה לטעון שוב"}
      </Button>
    </div>
  );
}

function UnavailablePerformanceState({ message }: { message: string }) {
  return (
    <Card>
      <CardContent className="py-12 text-center text-sm text-muted-foreground">
        {message}
      </CardContent>
    </Card>
  );
}

export function AnalyticsContent({
  data,
  viewer,
}: {
  data: OperatorPerformanceSummary;
  viewer: GiftSalesViewer;
}) {
  const hasHistory = data.monthlyHistory.length > 0;

  return (
    <>
      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3">
        <MetricCard label="נקודות זמינות" value={data.availablePoints} icon={Award} />
        <MetricCard label="פעולות מזכות" value={data.currentScoredMessages} icon={Sparkles} />
        <MetricCard label="דמויות משויכות" value={data.assignedCharacters.length} icon={Users} />
        <MetricCard
          label="זמן תגובה ממוצע"
          value={formatResponseTime(data.avgResponseSec)}
          icon={Clock}
        />
      </div>

      {data.operator && (
        <GiftSalesPanel
          key={`${viewer.role}:${viewer.userId}:${data.operator.id}`}
          operatorId={data.operator.id}
          viewer={viewer}
        />
      )}

      <Card>
        <CardHeader>
          <CardTitle className="text-base">שינוי מול חודש קודם</CardTitle>
        </CardHeader>
        <CardContent>
          <div className="grid sm:grid-cols-2 gap-3">
            <div className="rounded-lg border border-border p-4">
              <div className="text-xs text-muted-foreground">נקודות מול חודש קודם</div>
              <div className="mt-1 text-2xl font-bold">{formatChange(data.monthlyPointChange)}</div>
            </div>
            <div className="rounded-lg border border-border p-4">
              <div className="text-xs text-muted-foreground">פעולות מזכות</div>
              <div className="mt-1 text-2xl font-bold">
                {formatChange(data.monthlyMessageChange)}
              </div>
            </div>
          </div>
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle className="text-base">נקודות לפי חודשים</CardTitle>
        </CardHeader>
        <CardContent>
          {!hasHistory && <EmptyPerformanceState />}
          {hasHistory && (
            <ChartContainer
              config={{
                points: { label: "נקודות", color: "var(--primary)" },
              }}
              className="h-64 w-full"
            >
              <BarChart data={data.chartData} accessibilityLayer>
                <CartesianGrid vertical={false} />
                <XAxis dataKey="month" tickLine={false} axisLine={false} tickMargin={8} />
                <YAxis allowDecimals={false} tickLine={false} axisLine={false} width={32} />
                <ChartTooltip content={<ChartTooltipContent />} />
                <Bar dataKey="points" fill="var(--color-points)" radius={[4, 4, 0, 0]} />
              </BarChart>
            </ChartContainer>
          )}
        </CardContent>
      </Card>

      <div className="grid lg:grid-cols-[1.3fr_0.7fr] gap-4">
        <Card>
          <CardHeader>
            <CardTitle className="text-base">היסטוריה חודשית</CardTitle>
          </CardHeader>
          <CardContent>
            {!hasHistory && <EmptyPerformanceState compact />}
            {hasHistory && (
              <div className="overflow-x-auto">
                <Table>
                  <TableHeader>
                    <TableRow>
                      <TableHead className="text-right">חודש</TableHead>
                      <TableHead className="text-right">סה״כ נקודות</TableHead>
                      <TableHead className="text-right">פעולות מזכות</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {data.monthlyHistory.map((row) => (
                      <TableRow key={row.month}>
                        <TableCell className="font-medium">{row.monthLabel}</TableCell>
                        <TableCell>{row.points}</TableCell>
                        <TableCell>{row.scoredMessages}</TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              </div>
            )}
          </CardContent>
        </Card>

        <Card>
          <CardHeader>
            <CardTitle className="text-base">דמויות משויכות</CardTitle>
          </CardHeader>
          <CardContent>
            {data.assignedCharacters.length === 0 && (
              <p className="text-sm text-muted-foreground text-center py-6">
                אין דמויות משויכות כרגע.
              </p>
            )}
            {data.assignedCharacters.length > 0 && (
              <div className="space-y-2">
                {data.assignedCharacters.map((assignment) => (
                  <div
                    key={assignment.character_id}
                    className="flex items-center gap-3 rounded-lg border border-border p-3"
                  >
                    <div className="h-9 w-9 rounded-full bg-muted overflow-hidden shrink-0">
                      {assignment.characters?.avatar_url ? (
                        <img
                          src={assignment.characters.avatar_url}
                          alt=""
                          className="h-full w-full object-cover"
                        />
                      ) : (
                        <div className="h-full w-full flex items-center justify-center text-sm font-semibold">
                          {assignment.characters?.name?.[0] ?? "?"}
                        </div>
                      )}
                    </div>
                    <div className="min-w-0">
                      <div className="text-sm font-medium truncate">
                        {assignment.characters?.name ?? "דמות"}
                      </div>
                      <div className="text-xs text-muted-foreground">פעילות</div>
                    </div>
                  </div>
                ))}
              </div>
            )}
          </CardContent>
        </Card>
      </div>
    </>
  );
}

function GiftSalesPanel({ operatorId, viewer }: { operatorId: string; viewer: GiftSalesViewer }) {
  const admin = viewer.role === "admin";
  const sales = useQuery({
    queryKey: admin
      ? ["admin-operator-performance", viewer.userId, operatorId, "gift-sales", "lifetime"]
      : ["operator-performance", operatorId, viewer.userId, "gift-sales", "lifetime"],
    queryFn: () => fetchOperatorGiftSales(operatorId),
    retry: false,
    gcTime: 0,
    refetchOnMount: "always",
  });
  const report = sales.data;

  return (
    <section aria-label="מתנות שהתקבלו" className="min-w-0 space-y-3">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 className="flex items-center gap-2 text-base font-semibold">
          <Gift aria-hidden className="h-4 w-4 text-primary" />
          מתנות שהתקבלו מתחילת העבודה
        </h2>
        <div className="flex items-center gap-2">
          <Button
            type="button"
            size="icon"
            variant="outline"
            aria-label="רענון מתנות שהתקבלו"
            title="רענון מתנות שהתקבלו"
            disabled={sales.isFetching}
            onClick={() => void sales.refetch()}
          >
            <RefreshCw className={sales.isFetching ? "motion-safe:animate-spin" : undefined} />
          </Button>
        </div>
      </div>
      {sales.isFetching ? (
        <Skeleton role="status" aria-label="טוען מתנות שהתקבלו" className="h-20" />
      ) : sales.isError || !report ? (
        <p role="alert" aria-label="שגיאת מתנות שהתקבלו" className="text-sm text-destructive">
          טעינת מכירות המתנות נכשלה.
        </p>
      ) : !report.rows.length ? (
        <p className="text-sm text-muted-foreground">טרם התקבלו מתנות.</p>
      ) : (
        <>
          <div className="flex flex-wrap gap-x-6 gap-y-1 text-lg font-semibold tabular-nums">
            <span>{report.quantity.toLocaleString("he-IL")} מתנות</span>
            <span>{report.credits.toLocaleString("he-IL")} קרדיטים</span>
          </div>
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead className="text-right">מתנה</TableHead>
                <TableHead className="text-right">כמות</TableHead>
                <TableHead className="text-right">שווי בקרדיטים</TableHead>
                <TableHead className="text-right">לקוחות משלמים</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {report.rows.map((row) => (
                <TableRow key={row.gift_id}>
                  <TableCell>
                    <div className="flex items-center gap-2">
                      <GiftSalePreview admin={admin} targetId={row.gift_id} name={row.gift_name} />
                      <bdi className="min-w-0 [overflow-wrap:anywhere]">{row.gift_name}</bdi>
                    </div>
                  </TableCell>
                  <TableCell>{row.quantity.toLocaleString("he-IL")}</TableCell>
                  <TableCell>{row.value_credits.toLocaleString("he-IL")}</TableCell>
                  <TableCell className="max-w-64 whitespace-normal [overflow-wrap:anywhere]">
                    {row.customer_names.length ? row.customer_names.join(", ") : "לא זמין"}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        </>
      )}
    </section>
  );
}

function GiftSalePreview({
  admin,
  targetId,
  name,
}: {
  admin: boolean;
  targetId: string | null;
  name: string;
}) {
  const preview = useMediaViewUrl(
    admin ? "admin_sticker_preview" : "reward_sticker",
    targetId ?? undefined,
  );
  return (
    <div className="grid h-10 w-10 shrink-0 place-items-center rounded-md bg-muted">
      {preview.url ? (
        <img
          src={preview.url}
          alt={name}
          className="h-9 w-9 object-contain"
          onError={preview.retryAfterImageError}
        />
      ) : (
        <Gift aria-label="אין תמונה" className="h-5 w-5 text-muted-foreground" />
      )}
    </div>
  );
}

function MetricCard({
  label,
  value,
  icon: Icon,
}: {
  label: string;
  value: number | string;
  icon: typeof Award;
}) {
  return (
    <Card>
      <CardContent className="p-4">
        <div className="flex items-center justify-between mb-2 gap-3">
          <span className="text-xs text-muted-foreground">{label}</span>
          <Icon className="h-4 w-4 text-muted-foreground shrink-0" />
        </div>
        <div className="text-2xl font-bold leading-tight">{value}</div>
      </CardContent>
    </Card>
  );
}

function EmptyPerformanceState({ compact }: { compact?: boolean }) {
  return (
    <div className={`text-center ${compact ? "py-6" : "py-10"}`}>
      <BarChart3 className="h-8 w-8 mx-auto text-muted-foreground mb-3" />
      <div className="font-medium">אין עדיין נתוני ביצועים</div>
      <p className="text-sm text-muted-foreground mt-1">
        אחרי שהודעות עובד יצברו ניקוד, הנתונים החודשיים יוצגו כאן.
      </p>
    </div>
  );
}

function AnalyticsSkeleton() {
  return (
    <div role="status" aria-label="טוען נתוני ביצועים" className="space-y-4">
      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3">
        {Array.from({ length: 4 }).map((_, index) => (
          <Skeleton key={index} className="h-24" />
        ))}
      </div>
      <Skeleton className="h-72" />
      <Skeleton className="h-48" />
    </div>
  );
}
