import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import {
  Outlet,
  Link,
  createRootRouteWithContext,
  useRouter,
  useRouterState,
  HeadContent,
  Scripts,
} from "@tanstack/react-router";

import appCss from "../styles.css?url";
import { AuthProvider } from "@/lib/auth";
import { Toaster } from "@/components/ui/sonner";
import { TooltipProvider } from "@/components/ui/tooltip";
import { WriteAccessGate } from "@/components/WriteAccessGate";

function NotFoundComponent() {
  return (
    <div className="flex min-h-screen items-center justify-center bg-background px-4">
      <div className="max-w-md text-center">
        <h1 className="text-7xl font-bold text-foreground">404</h1>
        <h2 className="mt-4 text-xl font-semibold text-foreground">העמוד לא נמצא</h2>
        <p className="mt-2 text-sm text-muted-foreground">הדף שחיפשת לא קיים או הועבר.</p>
        <div className="mt-6">
          <Link
            to="/"
            className="inline-flex items-center justify-center rounded-md bg-primary px-4 py-2 text-sm font-medium text-primary-foreground transition-colors hover:bg-primary/90"
          >
            חזרה לדף הבית
          </Link>
        </div>
      </div>
    </div>
  );
}

function ErrorComponent({ error, reset }: { error: unknown; reset: () => void }) {
  console.error(error);
  const router = useRouter();

  return (
    <div className="flex min-h-screen items-center justify-center bg-background px-4">
      <div className="max-w-md text-center">
        <h1 className="text-xl font-semibold tracking-tight text-foreground">העמוד לא נטען</h1>
        <p className="mt-2 text-sm text-muted-foreground">
          משהו השתבש. נסה לרענן או לחזור לדף הבית.
        </p>
        <div className="mt-6 flex flex-wrap justify-center gap-2">
          <button
            onClick={() => {
              router.invalidate();
              reset();
            }}
            className="inline-flex items-center justify-center rounded-md bg-primary px-4 py-2 text-sm font-medium text-primary-foreground transition-colors hover:bg-primary/90"
          >
            נסה שוב
          </button>
          <a
            href="/"
            className="inline-flex items-center justify-center rounded-md border border-input bg-background px-4 py-2 text-sm font-medium text-foreground transition-colors hover:bg-accent"
          >
            דף הבית
          </a>
        </div>
      </div>
    </div>
  );
}

export const Route = createRootRouteWithContext<{ queryClient: QueryClient }>()({
  head: () => ({
    meta: [
      { charSet: "utf-8" },
      { name: "viewport", content: "width=device-width, initial-scale=1" },
      { title: "Character Chat OS — שיחות עם דמויות שמרגישות אמיתיות" },
      {
        name: "description",
        content:
          "פלטפורמת צ'אט אישית לשיחות עם דמויות. בחרו דמות, פתחו שיחה והמשיכו את החוויה בכל זמן.",
      },
      { property: "og:title", content: "Character Chat OS — שיחות עם דמויות שמרגישות אמיתיות" },
      {
        property: "og:description",
        content:
          "פלטפורמת צ'אט אישית לשיחות עם דמויות. בחרו דמות, פתחו שיחה והמשיכו את החוויה בכל זמן.",
      },
      { property: "og:type", content: "website" },
      { name: "twitter:card", content: "summary" },
      { name: "twitter:title", content: "Character Chat OS — שיחות עם דמויות שמרגישות אמיתיות" },
      {
        name: "twitter:description",
        content:
          "פלטפורמת צ'אט אישית לשיחות עם דמויות. בחרו דמות, פתחו שיחה והמשיכו את החוויה בכל זמן.",
      },
      {
        property: "og:image",
        content:
          "https://pub-bb2e103a32db4e198524a2e9ed8f35b4.r2.dev/4fa78d6a-5c8a-4c11-aa85-9c8baba89909/id-preview-759202f0--6247bbf6-39b7-4190-9a5d-d0e0e5250512.lovable.app-1778837528219.png",
      },
      {
        name: "twitter:image",
        content:
          "https://pub-bb2e103a32db4e198524a2e9ed8f35b4.r2.dev/4fa78d6a-5c8a-4c11-aa85-9c8baba89909/id-preview-759202f0--6247bbf6-39b7-4190-9a5d-d0e0e5250512.lovable.app-1778837528219.png",
      },
    ],
    links: [
      { rel: "preconnect", href: "https://fonts.googleapis.com" },
      { rel: "preconnect", href: "https://fonts.gstatic.com", crossOrigin: "anonymous" },
      {
        rel: "stylesheet",
        href: "https://fonts.googleapis.com/css2?family=Heebo:wght@300;400;500;600;700;800&family=Assistant:wght@400;600;700&display=swap",
      },
    ],
  }),
  shellComponent: RootShell,
  component: RootComponent,
  notFoundComponent: NotFoundComponent,
  errorComponent: ErrorComponent,
});

function RootShell({ children }: { children: React.ReactNode }) {
  const publicEntry = useRouterState({
    select: (state) =>
      ["/", "/login", "/register"].includes(state.location.pathname.replace(/\/$/, "") || "/"),
  });
  return (
    <html lang="he" dir="rtl">
      <head>
        <HeadContent />
        <link rel="stylesheet" href={publicEntry ? "/closer/styles.css" : appCss} />
      </head>
      <body>
        {children}
        <Scripts />
      </body>
    </html>
  );
}

function RootComponent() {
  const { queryClient } = Route.useRouteContext();
  const protectedPanel = useRouterState({
    select: (state) => /^\/(app|operator|admin)(\/|$)/.test(state.location.pathname),
  });

  return (
    <QueryClientProvider client={queryClient}>
      <AuthProvider>
        <TooltipProvider>
          {protectedPanel ? (
            <WriteAccessGate>
              <Outlet />
            </WriteAccessGate>
          ) : (
            <Outlet />
          )}
          <Toaster position="top-center" richColors closeButton />
        </TooltipProvider>
      </AuthProvider>
    </QueryClientProvider>
  );
}
