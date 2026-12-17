import { ReactNode, useEffect, useState, createContext, useContext } from "react";
import { Link, useRouterState, useNavigate } from "@tanstack/react-router";
import {
  BarChart3,
  Coins,
  HeartHandshake,
  Inbox,
  LayoutDashboard,
  Settings,
  LogOut,
  Radio,
  UserRound,
  MoreHorizontal,
} from "lucide-react";
import { useAuth } from "@/lib/auth";
import { supabase } from "@/integrations/supabase/client";
import { cn } from "@/lib/utils";
import { Button } from "@/components/ui/button";
import { NotificationBell } from "@/components/common/NotificationBell";
import { ImpersonationBanner } from "@/components/common/ImpersonationBanner";
import { useOperatorNewSlaSummary } from "@/hooks/useOperatorNewQueue";
import { createGiftAlerts } from "./giftAlerts";
import { useOperatorWorkWindow } from "@/hooks/useOperatorWorkWindow";
import { SkipLink } from "@/components/common/SkipLink";
import { PanelBrand } from "@/components/common/PanelBrand";
import { PanelLoading } from "@/components/common/PanelLoading";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";

export type OperatorRecord = {
  id: string;
  user_id: string;
  full_name: string;
  is_active: boolean;
  availability_status: "available" | "busy" | "offline";
};

type Ctx = {
  operator: OperatorRecord | null;
  isAdmin: boolean;
  walletBalance: number | null;
  refreshFailed: boolean;
  refresh: () => Promise<void>;
};
const OperatorCtx = createContext<Ctx | null>(null);
export const useOperator = () => {
  const ctx = useContext(OperatorCtx);
  if (!ctx) throw new Error("useOperator must be used within RequireOperator");
  return ctx;
};

type NavItem = {
  to:
    | "/operator"
    | "/operator/new"
    | "/operator/conversations"
    | "/operator/leads"
    | "/operator/analytics"
    | "/operator/settings";
  label: string;
  icon: typeof LayoutDashboard;
  exact?: boolean;
};
const NAV: NavItem[] = [
  { to: "/operator", label: "דשבורד", icon: LayoutDashboard, exact: true },
  { to: "/operator/new", label: "NEW", icon: Inbox },
  { to: "/operator/conversations", label: "ONLINE", icon: Radio },
  { to: "/operator/leads", label: "Leads", icon: HeartHandshake },
  { to: "/operator/analytics", label: "ביצועים", icon: BarChart3 },
  { to: "/operator/settings", label: "הגדרות", icon: Settings },
];

function Forbidden({ title, message }: { title: string; message: string }) {
  const navigate = useNavigate();
  return (
    <div className="min-h-screen flex items-center justify-center bg-background px-4" dir="rtl">
      <div className="max-w-md text-center">
        <h1 className="text-2xl font-bold mb-2">{title}</h1>
        <p className="text-muted-foreground mb-6">{message}</p>
        <Button onClick={() => navigate({ to: "/" })}>חזרה לדף הבית</Button>
      </div>
    </div>
  );
}

export function RequireOperator({ children }: { children: ReactNode }) {
  const { loading, session, role, signOut } = useAuth();
  const navigate = useNavigate();
  const [operator, setOperator] = useState<OperatorRecord | null>(null);
  const [walletBalance, setWalletBalance] = useState<number | null>(null);
  const [opLoading, setOpLoading] = useState(true);
  const [refreshFailed, setRefreshFailed] = useState(false);

  const isAdmin = role === "admin";
  const worker =
    role === "operator" && operator?.is_active && operator.user_id === session?.user.id
      ? operator
      : null;
  const workWindow = useOperatorWorkWindow(worker?.user_id, worker?.id, !loading && !session);
  const admitted = isAdmin || (worker !== null && workWindow.phase === "active");

  const refresh = async () => {
    if (!session?.user) return;
    try {
      const operatorResult = await supabase
        .from("operators")
        .select("id, user_id, full_name, is_active, availability_status")
        .eq("user_id", session.user.id)
        .maybeSingle();
      if (operatorResult.error) throw operatorResult.error;

      const operatorData = operatorResult.data as OperatorRecord | null;
      // Only the worker identity is needed to request a lease.
      const walletResult =
        operatorData && admitted
          ? await supabase
              .from("operator_point_wallets")
              .select("balance")
              .eq("operator_id", operatorData.id)
              .maybeSingle()
          : { data: null, error: null };
      if (walletResult.error) throw walletResult.error;

      setOperator(operatorData ?? null);
      setWalletBalance(walletResult.data?.balance ?? 0);
      setRefreshFailed(false);
    } catch {
      setRefreshFailed(true);
    }
  };

  useEffect(() => {
    if (loading) return;
    if (!session) {
      navigate({ to: "/login" });
      return;
    }
    if (role === "client") {
      navigate({ to: "/app/characters" });
      return;
    }
    if (worker && !admitted) return;
    (async () => {
      await refresh();
      setOpLoading(false);
    })();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [loading, session, role, admitted]);

  useEffect(() => {
    if (!session?.user || !admitted || !operator?.id || operator.user_id !== session.user.id)
      return;
    const gifts = role === "operator" ? createGiftAlerts(operator.id) : null;
    const channel = supabase
      .channel(`operator-points-${session.user.id}`)
      .on(
        "postgres_changes",
        {
          event: "UPDATE",
          schema: "public",
          table: "operator_point_wallets",
          filter: `operator_id=eq.${operator.id}`,
        },
        (event) => {
          void gifts?.walletUpdated(event.new.updated_at);
          void refresh();
        },
      )
      .subscribe((status) => {
        if (status === "SUBSCRIBED") void gifts?.joined();
      });

    return () => {
      gifts?.close();
      void supabase.removeChannel(channel);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [session?.user?.id, role, admitted, operator?.id, operator?.user_id]);

  if (loading || opLoading) return <PanelLoading label="טוען את עמדת העבודה" />;
  if (!session) return null;
  if (role !== "operator" && role !== "admin") {
    return <Forbidden title="אין הרשאה" message="גישה לפאנל העובד מותרת לעובדים בלבד." />;
  }
  if (refreshFailed && !operator) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-background px-4" dir="rtl">
        <div role="alert" className="max-w-md space-y-4 text-center">
          <p className="text-lg font-semibold">טעינת חשבון העובד נכשלה</p>
          <p className="text-sm text-muted-foreground">
            לא ניתן לאמת כרגע את פרטי העובד. אפשר לנסות שוב בלי לעקוף את בדיקת ההרשאה.
          </p>
          <Button
            type="button"
            onClick={() => {
              setOpLoading(true);
              void refresh().finally(() => setOpLoading(false));
            }}
          >
            נסה שוב
          </Button>
        </div>
      </div>
    );
  }
  if (role === "operator" && !operator) {
    return (
      <Forbidden
        title="חשבון עובד לא מוגדר"
        message="חשבון העובד שלך עדיין לא הוגדר במערכת. פנה למנהל המערכת."
      />
    );
  }
  if (role === "operator" && operator && !operator.is_active) {
    return <Forbidden title="חשבון לא פעיל" message="חשבון העובד שלך אינו פעיל." />;
  }
  const handleLogout = async () => {
    if (isAdmin) {
      await signOut();
    } else {
      if (!(await workWindow.close())) return;
      try {
        await signOut();
      } catch {
        workWindow.logoutFailed();
        return;
      }
    }
    navigate({ to: "/login" });
  };

  if (!admitted) {
    if (!worker || workWindow.phase === "checking") {
      return <PanelLoading label="מאמת את חלון העבודה" />;
    }
    const displaced = workWindow.phase === "displaced";
    const logoutFailed = workWindow.phase === "logoutFailed";
    return (
      <div className="min-h-screen flex items-center justify-center bg-background px-4" dir="rtl">
        <div role="alert" className="max-w-md space-y-4 text-center">
          <h1 className="text-xl font-bold">
            {logoutFailed
              ? "ההתנתקות נכשלה"
              : displaced
                ? "עמדת העבודה הועברה לחלון אחר"
                : "החיבור לעמדת העבודה הופסק"}
          </h1>
          <p className="text-sm text-muted-foreground">
            {logoutFailed
              ? "החשבון עדיין מחובר. נסו להתנתק שוב."
              : displaced
                ? "העבודה נמשכת בחלון או במכשיר אחר. העברתה לכאן תפסיק את העבודה שם."
                : "לא ניתן לאמת את חלון העבודה. בדקו את החיבור ונסו שוב."}
          </p>
          <Button type="button" onClick={logoutFailed ? handleLogout : workWindow.retry}>
            {displaced ? "העברת העבודה לכאן" : "נסה שוב"}
          </Button>
        </div>
      </div>
    );
  }

  return (
    <OperatorCtx.Provider value={{ operator, isAdmin, walletBalance, refreshFailed, refresh }}>
      <OperatorShell handleLogout={handleLogout}>{children}</OperatorShell>
    </OperatorCtx.Provider>
  );
}

function OperatorShell({
  children,
  handleLogout,
}: {
  children: ReactNode;
  handleLogout: () => Promise<void>;
}) {
  const pathname = useRouterState({ select: (s) => s.location.pathname });
  const { operator, isAdmin, walletBalance, refreshFailed, refresh } = useOperator();
  const newSla = useOperatorNewSlaSummary(operator?.id);

  const isChatWorkspace = pathname.startsWith("/operator/chat/");
  const isActive = (to: string, exact?: boolean) =>
    exact ? pathname === to : pathname.startsWith(to);

  const statusColor =
    operator?.availability_status === "available"
      ? "bg-success"
      : operator?.availability_status === "busy"
        ? "bg-warning"
        : "bg-muted-foreground";

  return (
    <div
      className={cn("panel-shell flex flex-col", isChatWorkspace ? "h-dvh" : "min-h-screen")}
      dir="rtl"
    >
      <SkipLink />
      <ImpersonationBanner />
      <div className="flex flex-1 min-h-0">
        <aside className="panel-sidebar">
          <div className="panel-brand">
            <Link to="/operator" aria-label="פאנל עובד">
              <PanelBrand />
            </Link>
          </div>
          <div className="panel-account">
            <span className="panel-icon" aria-hidden="true">
              <UserRound className="size-4" />
            </span>
            <div className="min-w-0">
              <div className="text-sm font-medium truncate">
                {operator?.full_name ?? (isAdmin ? "מנהל מערכת" : "-")}
              </div>
              {operator && (
                <div className="mt-1 flex flex-wrap items-center gap-x-2 gap-y-1">
                  <div className="flex items-center gap-2">
                    <span className={cn("h-2 w-2 rounded-full", statusColor)} />
                    <span className="text-xs text-muted-foreground">
                      {operator.availability_status === "available"
                        ? "זמין"
                        : operator.availability_status === "busy"
                          ? "עסוק"
                          : "לא מחובר"}
                    </span>
                  </div>
                  <div className="flex items-center gap-2 text-xs text-muted-foreground">
                    <Coins className="h-3.5 w-3.5" />
                    <span>{(walletBalance ?? 0).toLocaleString("he-IL")} נקודות</span>
                  </div>
                </div>
              )}
            </div>
          </div>
          <nav className="panel-rail-nav" aria-label="ניווט עובד">
            {NAV.map(({ to, label, icon: Icon, exact }) => (
              <Link
                key={to}
                to={to}
                className="panel-rail-link"
                aria-current={isActive(to, exact) ? "page" : undefined}
              >
                <span className="flex min-w-0 items-center gap-3">
                  <Icon className="h-4 w-4" />
                  {label}
                </span>
                {to === "/operator/new" && newSla.summary.critical_count > 0 && (
                  <span className="min-w-5 rounded-full bg-destructive px-1.5 py-0.5 text-center text-[10px] font-semibold text-destructive-foreground">
                    {newSla.summary.critical_count}
                  </span>
                )}
              </Link>
            ))}
          </nav>
          <div className="p-4 border-t border-border">
            <Button variant="ghost" className="w-full justify-start gap-3" onClick={handleLogout}>
              <LogOut className="h-4 w-4" />
              התנתקות
            </Button>
          </div>
        </aside>

        <main
          id="main-content"
          tabIndex={-1}
          className={cn("panel-main flex-1 min-w-0 flex flex-col", isChatWorkspace && "min-h-0")}
        >
          <header className="panel-toolbar">
            <span className="me-auto flex items-center gap-2 text-sm font-semibold">
              <LayoutDashboard className="size-4 text-primary" aria-hidden="true" />
              פאנל עובד
            </span>
            {operator && (
              <div className="inline-flex items-center gap-1.5 rounded-full bg-accent px-3 py-1.5 text-xs font-semibold text-accent-foreground">
                <Coins className="h-3.5 w-3.5" />
                <span>{(walletBalance ?? 0).toLocaleString("he-IL")} נקודות</span>
              </div>
            )}
            <NotificationBell />
            <Button
              variant="ghost"
              size="sm"
              className="h-11 px-2 md:hidden"
              onClick={handleLogout}
            >
              <LogOut className="size-4" />
              יציאה
            </Button>
          </header>
          {refreshFailed && (
            <div
              role="alert"
              className="flex items-center justify-between gap-3 border-b border-destructive/30 bg-destructive/5 px-4 py-2 text-sm"
            >
              <span>רענון נתוני העובד נכשל. מוצגים הנתונים האחרונים שהתקבלו.</span>
              <Button type="button" variant="outline" size="sm" onClick={() => void refresh()}>
                רענון נתוני עובד
              </Button>
            </div>
          )}
          <div className="flex-1 min-h-0">{children}</div>
        </main>

        <nav aria-label="ניווט עובד במובייל" className="panel-mobile-nav">
          <div className="grid grid-cols-5">
            {NAV.slice(0, 4).map(({ to, label, icon: Icon, exact }) => (
              <Link
                key={to}
                to={to}
                aria-current={isActive(to, exact) ? "page" : undefined}
                className={cn(
                  "relative flex min-h-14 min-w-0 flex-col items-center justify-center gap-1 text-xs",
                  isActive(to, exact) ? "text-primary" : "text-muted-foreground",
                )}
              >
                <Icon className="h-5 w-5" />
                {label}
                {to === "/operator/new" && newSla.summary.critical_count > 0 && (
                  <span className="absolute top-1 rounded-full bg-destructive px-1 text-[9px] font-semibold text-destructive-foreground">
                    {newSla.summary.critical_count}
                  </span>
                )}
              </Link>
            ))}
            <DropdownMenu dir="rtl">
              <DropdownMenuTrigger asChild>
                <button
                  type="button"
                  data-active={NAV.slice(4).some(({ to, exact }) => isActive(to, exact))}
                  className={cn(
                    "flex min-h-14 min-w-0 flex-col items-center justify-center gap-1 text-xs",
                    NAV.slice(4).some(({ to, exact }) => isActive(to, exact))
                      ? "text-primary"
                      : "text-muted-foreground",
                  )}
                >
                  <MoreHorizontal className="h-5 w-5" />
                  עוד
                </button>
              </DropdownMenuTrigger>
              <DropdownMenuContent side="top" align="end" className="w-44">
                {NAV.slice(4).map(({ to, label, icon: Icon }) => (
                  <DropdownMenuItem key={to} asChild>
                    <Link to={to} className="min-h-11">
                      <Icon className="h-4 w-4" />
                      {label}
                    </Link>
                  </DropdownMenuItem>
                ))}
              </DropdownMenuContent>
            </DropdownMenu>
          </div>
        </nav>
      </div>
    </div>
  );
}

export function ConversationStatusBadge({ status }: { status: string }) {
  const map: Record<string, { label: string; cls: string }> = {
    open: { label: "פתוחה", cls: "bg-primary/10 text-primary" },
    waiting: { label: "ממתינה", cls: "bg-warning/15 text-warning-ink" },
    answered: { label: "נענתה", cls: "bg-success/15 text-success-ink" },
    closed: { label: "סגורה", cls: "bg-muted text-muted-foreground" },
    reported: { label: "דווחה", cls: "bg-destructive/15 text-destructive" },
  };
  const s = map[status] ?? { label: status, cls: "bg-muted text-muted-foreground" };
  return (
    <span className={cn("text-xs px-2 py-0.5 rounded-full font-medium", s.cls)}>{s.label}</span>
  );
}
