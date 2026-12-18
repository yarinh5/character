import { ReactNode, useEffect, useState } from "react";
import { Link, useRouterState, useNavigate } from "@tanstack/react-router";
import {
  AlertTriangle,
  BarChart3,
  Coins,
  Flag,
  LifeBuoy,
  HeartHandshake,
  LayoutDashboard,
  LogOut,
  Menu,
  MessageCircle,
  ScrollText,
  ShieldCheck,
  Settings,
  Sparkles,
  Sticker,
  UserCog,
  Users,
} from "lucide-react";
import { useAuth } from "@/lib/auth";
import { cn } from "@/lib/utils";
import { Button } from "@/components/ui/button";
import { NotificationBell } from "@/components/common/NotificationBell";
import { ImpersonationBanner } from "@/components/common/ImpersonationBanner";
import { SkipLink } from "@/components/common/SkipLink";
import { PanelBrand } from "@/components/common/PanelBrand";
import { PanelLoading } from "@/components/common/PanelLoading";
import {
  Sheet,
  SheetContent,
  SheetDescription,
  SheetHeader,
  SheetTitle,
  SheetTrigger,
} from "@/components/ui/sheet";

type NavTo =
  | "/admin"
  | "/admin/users"
  | "/admin/clients"
  | "/admin/operators"
  | "/admin/characters"
  | "/admin/conversations"
  | "/admin/leads"
  | "/admin/credits"
  | "/admin/analytics"
  | "/admin/reports"
  | "/admin/exceptions"
  | "/admin/support"
  | "/admin/audit-logs"
  | "/admin/settings"
  | "/admin/stickers";

const NAV: { to: NavTo; label: string; icon: typeof Users; exact?: boolean }[] = [
  { to: "/admin", label: "דשבורד", icon: LayoutDashboard, exact: true },
  { to: "/admin/users", label: "משתמשים", icon: Users },
  { to: "/admin/clients", label: "לקוחות", icon: Users },
  { to: "/admin/operators", label: "עובדים", icon: UserCog },
  { to: "/admin/characters", label: "דמויות", icon: Sparkles },
  { to: "/admin/stickers", label: "Stickers", icon: Sticker },
  { to: "/admin/conversations", label: "שיחות", icon: MessageCircle },
  { to: "/admin/leads", label: "Leads", icon: HeartHandshake },
  { to: "/admin/credits", label: "קרדיטים", icon: Coins },
  { to: "/admin/reports", label: "דיווחים", icon: Flag },
  { to: "/admin/exceptions", label: "חריגים", icon: AlertTriangle },
  { to: "/admin/support", label: "תמיכה ואירועים", icon: LifeBuoy },
  { to: "/admin/audit-logs", label: "יומן פעולות", icon: ScrollText },
  { to: "/admin/settings", label: "הגדרות", icon: Settings },
  { to: "/admin/analytics", label: "אנליטיקות", icon: BarChart3 },
];

const PRIMARY_MOBILE_NAV = NAV.slice(0, 4);
const MORE_MOBILE_NAV = NAV.slice(4);

function Forbidden({ message }: { message: string }) {
  const navigate = useNavigate();
  return (
    <div className="min-h-screen flex items-center justify-center bg-background px-4" dir="rtl">
      <div className="max-w-md text-center">
        <h1 className="text-2xl font-bold mb-2">אין הרשאה</h1>
        <p className="text-muted-foreground mb-6">{message}</p>
        <Button onClick={() => navigate({ to: "/" })}>חזרה לדף הבית</Button>
      </div>
    </div>
  );
}

export function RequireAdmin({ children }: { children: ReactNode }) {
  const { loading, session, role } = useAuth();
  const navigate = useNavigate();

  useEffect(() => {
    if (loading) return;
    if (!session) {
      navigate({ to: "/login" });
      return;
    }
    if (role === "client") navigate({ to: "/app/characters" });
    else if (role === "operator") navigate({ to: "/operator" });
  }, [loading, session, role, navigate]);

  if (loading) return <PanelLoading label="טוען את פאנל הניהול" />;
  if (!session) return null;
  if (role !== "admin") {
    return <Forbidden message="אזור הניהול מותר למנהלי מערכת בלבד." />;
  }
  return <AdminShell>{children}</AdminShell>;
}

function AdminShell({ children }: { children: ReactNode }) {
  const pathname = useRouterState({ select: (state) => state.location.pathname });
  const navigate = useNavigate();
  const { signOut, user } = useAuth();
  const [moreOpen, setMoreOpen] = useState(false);

  const isActive = (to: string, exact?: boolean) =>
    exact ? pathname === to : pathname.startsWith(to);
  const selectedMore = MORE_MOBILE_NAV.find(({ to, exact }) => isActive(to, exact));

  const handleLogout = async () => {
    await signOut();
    navigate({ to: "/login" });
  };

  return (
    <div className="panel-shell panel-admin min-h-screen flex flex-col" dir="rtl">
      <SkipLink />
      <ImpersonationBanner />
      <div className="flex flex-1 min-h-0">
        <aside className="panel-sidebar">
          <div className="panel-brand">
            <Link to="/admin" aria-label="פאנל ניהול">
              <PanelBrand />
            </Link>
          </div>
          <div className="panel-account">
            <ShieldCheck aria-hidden="true" className="size-5 shrink-0" />
            <div className="min-w-0">
              <div className="text-sm font-semibold">מנהל מערכת</div>
              <div dir="ltr" className="mt-0.5 truncate text-xs text-[var(--rail-muted)]">
                {user?.email ?? "-"}
              </div>
            </div>
          </div>
          <nav className="panel-rail-nav pt-0" aria-label="ניווט ניהול">
            {NAV.map(({ to, label, icon: Icon, exact }) => (
              <Link
                key={to}
                to={to}
                className="panel-rail-link"
                aria-current={isActive(to, exact) ? "page" : undefined}
              >
                <Icon className="h-4 w-4" />
                {label}
              </Link>
            ))}
          </nav>
        </aside>

        <main id="main-content" tabIndex={-1} className="panel-main flex-1 min-w-0 flex flex-col">
          <header className="panel-toolbar">
            <span className="me-auto flex items-center gap-2 text-sm font-semibold">
              <ShieldCheck className="size-4 text-primary" aria-hidden="true" />
              פאנל ניהול
            </span>
            <NotificationBell />
            <Button variant="ghost" size="sm" className="min-h-11 gap-2" onClick={handleLogout}>
              <LogOut className="size-4" />
              יציאה
            </Button>
          </header>
          <div className="flex-1 min-h-0">{children}</div>
        </main>

        <Sheet open={moreOpen} onOpenChange={setMoreOpen}>
          <nav aria-label="ניווט ניהול במובייל" className="panel-mobile-nav">
            <div className="grid grid-cols-5">
              {PRIMARY_MOBILE_NAV.map(({ to, label, icon: Icon, exact }) => (
                <Link
                  key={to}
                  to={to}
                  aria-current={isActive(to, exact) ? "page" : undefined}
                  className={cn(
                    "flex min-h-14 min-w-0 flex-col items-center justify-center gap-1 px-1 py-2 text-[11px]",
                    isActive(to, exact) ? "text-primary" : "text-muted-foreground",
                  )}
                >
                  <Icon className="h-5 w-5" />
                  {label}
                </Link>
              ))}
              <SheetTrigger asChild>
                <button
                  type="button"
                  aria-label={selectedMore ? `עוד יעדים, נבחר ${selectedMore.label}` : "עוד יעדים"}
                  data-active={Boolean(selectedMore)}
                  className={cn(
                    "flex min-h-14 min-w-0 flex-col items-center justify-center gap-1 px-1 py-2 text-[11px]",
                    selectedMore ? "text-primary" : "text-muted-foreground",
                  )}
                >
                  <Menu className="h-5 w-5" />
                  <span aria-hidden="true">עוד</span>
                </button>
              </SheetTrigger>
            </div>
          </nav>
          <SheetContent side="bottom" className="max-h-[80dvh] overflow-y-auto" dir="rtl">
            <SheetHeader>
              <SheetTitle>מסכי ניהול</SheetTitle>
              <SheetDescription className="sr-only">יעדי ניווט נוספים</SheetDescription>
            </SheetHeader>
            <nav aria-label="יעדי ניהול נוספים" className="mt-5 grid gap-1 pb-3">
              {MORE_MOBILE_NAV.map(({ to, label, icon: Icon, exact }) => (
                <Link
                  key={to}
                  to={to}
                  onClick={() => setMoreOpen(false)}
                  aria-current={isActive(to, exact) ? "page" : undefined}
                  className={cn(
                    "flex min-h-11 items-center gap-3 rounded-sm px-3 text-sm font-medium",
                    isActive(to, exact)
                      ? "bg-primary text-primary-foreground"
                      : "text-foreground hover:bg-accent",
                  )}
                >
                  <Icon className="h-4 w-4" />
                  {label}
                </Link>
              ))}
            </nav>
          </SheetContent>
        </Sheet>
      </div>
    </div>
  );
}

export function StatusBadge({ status }: { status: string }) {
  const map: Record<string, { label: string; cls: string }> = {
    open: { label: "פתוחה", cls: "bg-primary/10 text-primary" },
    waiting: { label: "ממתינה", cls: "bg-warning/15 text-warning-ink" },
    answered: { label: "נענתה", cls: "bg-success/15 text-success-ink" },
    closed: { label: "סגורה", cls: "bg-muted text-muted-foreground" },
    reported: { label: "דווחה", cls: "bg-destructive/15 text-destructive" },
    available: { label: "זמין", cls: "bg-success/15 text-success-ink" },
    busy: { label: "עסוק", cls: "bg-warning/15 text-warning-ink" },
    offline: { label: "לא מחובר", cls: "bg-muted text-muted-foreground" },
    active: { label: "פעיל", cls: "bg-success/15 text-success-ink" },
    inactive: { label: "לא פעיל", cls: "bg-muted text-muted-foreground" },
    archived: { label: "נמחק/אורכב", cls: "bg-destructive/15 text-destructive" },
    blocked: { label: "חסום", cls: "bg-destructive/15 text-destructive" },
    suspended: { label: "מושהה", cls: "bg-warning/15 text-warning-ink" },
    reviewed: { label: "בטיפול", cls: "bg-primary/10 text-primary" },
    resolved: { label: "טופל", cls: "bg-success/15 text-success-ink" },
    dismissed: { label: "נדחה", cls: "bg-muted text-muted-foreground" },
  };
  const current = map[status] ?? { label: status, cls: "bg-muted text-muted-foreground" };
  return (
    <span
      className={cn("text-xs px-2 py-0.5 rounded-full font-medium whitespace-nowrap", current.cls)}
    >
      {current.label}
    </span>
  );
}

export function PageHeader({
  title,
  description,
  actions,
}: {
  title: string;
  description?: string;
  actions?: ReactNode;
}) {
  return (
    <header className="flex flex-wrap items-start justify-between gap-3 mb-6">
      <div>
        <h1 className="panel-title">{title}</h1>
        {description && <p className="text-sm text-muted-foreground mt-1">{description}</p>}
      </div>
      {actions && <div className="flex flex-wrap gap-2">{actions}</div>}
    </header>
  );
}
