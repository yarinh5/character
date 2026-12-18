import { Outlet, createFileRoute, useNavigate, useRouterState } from "@tanstack/react-router";
import { useEffect, useState } from "react";
import { Heart, RefreshCw, Users } from "lucide-react";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/lib/auth";
import { trackAnalyticsEvent } from "@/lib/analyticsEvents";
import { logSupabaseError } from "@/lib/readStates";
import {
  EMPTY_DISCOVERY_FILTERS,
  hasDiscoveryFilters,
  isRegistrationEligibilityDenial,
  type DiscoveryFilters as DiscoveryFiltersState,
  useDiscovery,
} from "@/hooks/useDiscovery";
import { DiscoveryFilters } from "@/components/discovery/DiscoveryFilters";
import { DiscoveryDeck } from "@/components/discovery/DiscoveryDeck";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { TooltipProvider } from "@/components/ui/tooltip";

export const Route = createFileRoute("/app/characters")({
  component: CharactersRoute,
});

function CharactersRoute() {
  const { user } = useAuth();
  return <DiscoveryRoute key={user?.id} />;
}

function DiscoveryRoute() {
  const pathname = useRouterState({ select: (state) => state.location.pathname });
  const [filters, setFilters] = useState<DiscoveryFiltersState>(EMPTY_DISCOVERY_FILTERS);
  return pathname === "/app/characters" ? (
    <CharactersPage filters={filters} setFilters={setFilters} />
  ) : (
    <Outlet />
  );
}

function CharactersPage({
  filters,
  setFilters,
}: {
  filters: DiscoveryFiltersState;
  setFilters: (filters: DiscoveryFiltersState) => void;
}) {
  const { user, role, session, loading } = useAuth();
  const navigate = useNavigate();
  const clientId =
    !loading && role === "client" && session?.user.id === user?.id ? user?.id : undefined;
  const discovery = useDiscovery(clientId, filters);
  const [startingId, setStartingId] = useState<string | null>(null);
  const character = discovery.activeCharacter;
  const viewedId = character?.id;
  const needsOnboarding = Boolean(
    clientId &&
    user?.email_confirmed_at &&
    discovery.isError &&
    isRegistrationEligibilityDenial(discovery.error),
  );

  useEffect(() => {
    if (needsOnboarding && !discovery.isRefreshing) {
      void navigate({ to: "/app/onboarding", replace: true });
    }
  }, [needsOnboarding, discovery.isRefreshing, navigate]);

  useEffect(() => {
    if (!viewedId) return;
    void trackAnalyticsEvent({
      eventName: "character_viewed",
      characterId: viewedId,
      metadata: { source: "client_discovery" },
      dedupeSeconds: 3600,
    });
  }, [viewedId, character?.cycle_id, user?.id]);

  const handleSwipe = async (action: "like" | "pass") => {
    if (!character || discovery.isSwipePending) return;
    try {
      await discovery.swipe(character, action);
    } catch (error) {
      logSupabaseError("client discovery swipe", error);
      toast.error("לא הצלחנו לעדכן את הבחירה. אפשר לנסות שוב.");
    }
  };

  const handleFavorite = async () => {
    if (!character || discovery.isFavoritePending) return;
    try {
      await discovery.setFavorite(character.id, !discovery.isFavorite);
    } catch (error) {
      logSupabaseError("client discovery favorite", error);
      toast.error("לא הצלחנו לעדכן את המועדפים. אפשר לנסות שוב.");
    }
  };

  const startChat = async () => {
    if (!character || startingId) return;
    setStartingId(character.id);
    try {
      const { data, error } = await supabase.rpc("start_or_get_conversation", {
        _character_id: character.id,
      });
      if (error) throw error;
      navigate({ to: "/app/chat/$conversationId", params: { conversationId: data } });
    } catch (error) {
      discovery.handleActionDenial(error, character.id);
      logSupabaseError("client discovery start conversation", error);
      toast.error("לא הצלחנו לפתוח את השיחה. אפשר לנסות שוב.");
    } finally {
      setStartingId(null);
    }
  };

  const deckBusy =
    discovery.isSwipePending ||
    discovery.isRemoveLikePending ||
    discovery.isFavoritePending ||
    startingId === character?.id;
  const hasActiveFilters = hasDiscoveryFilters(filters);
  const showError = !discovery.isLoading && discovery.isError;
  const showLoading = discovery.isLoading || (!showError && !character && discovery.isRefreshing);
  const showCharacter = Boolean(character) && !showLoading && !showError;

  if (needsOnboarding) return null;

  return (
    <TooltipProvider>
      <div
        className="mx-auto w-full max-w-6xl px-4 py-5 sm:px-6 md:py-8 xl:px-12 xl:py-10"
        dir="rtl"
      >
        <header className="mb-4 flex flex-wrap items-end justify-between gap-2 border-b border-[var(--panel-line)] pb-4 lg:mb-6 lg:pb-5">
          <div>
            <h1 className="panel-title">גלו דמויות</h1>
            <p className="mt-1 text-sm text-muted-foreground md:text-base">
              החליקו כדי לדלג או לסמן אהבתי
            </p>
          </div>
          <span
            dir="ltr"
            className="self-start text-sm font-bold tracking-tight text-primary md:hidden"
          >
            Character Chat
          </span>
        </header>

        <div className="grid items-start gap-4 lg:grid-cols-[minmax(0,1.8fr)_minmax(16rem,.85fr)] lg:gap-6">
          <div className="min-w-0 lg:col-start-2 lg:row-start-1">
            <DiscoveryFilters filters={filters} onChange={setFilters} />
          </div>
          <div className="min-w-0 lg:col-start-1 lg:row-start-1">
            {showCharacter && discovery.isRefreshing && (
              <p role="status" className="mb-3 text-center text-sm text-muted-foreground">
                מרענן דמויות...
              </p>
            )}

            <div className="w-full" aria-busy={discovery.isLoading || discovery.isRefreshing}>
              {showLoading && (
                <div
                  className="overflow-hidden rounded-3xl border bg-card"
                  role="status"
                  aria-label="טוען דמויות"
                >
                  <Skeleton className="discovery-photo rounded-none" />
                  <div className="space-y-3 p-5">
                    <Skeleton className="h-4 w-3/4" />
                    <Skeleton className="h-4 w-2/5" />
                    <Skeleton className="mt-5 h-11 w-full" />
                  </div>
                </div>
              )}

              {showError && (
                <div className="panel-empty min-h-64 bg-card" role="alert">
                  <p className="text-sm text-destructive">טעינת הדמויות נכשלה</p>
                  <Button
                    variant="outline"
                    onClick={() => void discovery.retry()}
                    disabled={discovery.isRefreshing}
                  >
                    <RefreshCw className="h-4 w-4" />
                    {discovery.isRefreshing ? "מנסה שוב..." : "נסה שוב"}
                  </Button>
                </div>
              )}

              {!showLoading && !showError && discovery.isEmpty && !character && (
                <div className="panel-empty min-h-72 bg-card">
                  <span className="panel-icon size-12">
                    <Users className="size-6" aria-hidden="true" />
                  </span>
                  <p className="text-base font-semibold text-foreground">
                    {hasActiveFilters
                      ? "לא נמצאו דמויות למסננים הנוכחיים"
                      : "אין דמויות להצגה כרגע"}
                  </p>
                  {discovery.isSuggesting && (
                    <p className="text-sm text-muted-foreground">אין הצעות נוספות כרגע</p>
                  )}
                  {hasActiveFilters && (
                    <Button variant="outline" onClick={() => setFilters(EMPTY_DISCOVERY_FILTERS)}>
                      איפוס מסננים
                    </Button>
                  )}
                </div>
              )}

              {showCharacter && discovery.isSuggesting && (
                <div
                  role="status"
                  className="mb-3 flex flex-wrap items-center justify-between gap-2 border-s-2 border-primary ps-3"
                >
                  <div>
                    <h2 className="text-base font-semibold">הצעה מחוץ למסננים שלך</h2>
                    <p className="text-sm text-muted-foreground">
                      לא נמצאו התאמות. ההצעה מוצגת ללא מסננים, והבחירות שלך נשמרו.
                    </p>
                  </div>
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={() => setFilters(EMPTY_DISCOVERY_FILTERS)}
                  >
                    איפוס מסננים
                  </Button>
                </div>
              )}
              {showCharacter && character && (
                <DiscoveryDeck
                  character={character}
                  isFavorite={discovery.isFavorite}
                  isLiked={character.is_liked}
                  conversationId={character.conversation_id || null}
                  disabled={deckBusy || discovery.isRefreshing}
                  startingChat={startingId === character.id}
                  onPass={() => void handleSwipe("pass")}
                  onLike={() => void handleSwipe("like")}
                  onRemoveLike={() => void discovery.removeLike()}
                  onFavorite={() => void handleFavorite()}
                  onStartChat={() => void startChat()}
                  onViewProfile={() =>
                    void navigate({
                      to: "/app/characters/$characterId",
                      params: { characterId: character.id },
                    })
                  }
                />
              )}
            </div>

            {discovery.removeLikeError && (
              <p role="alert" className="pt-3 text-center text-sm text-destructive">
                {discovery.removeLikeError}
              </p>
            )}
            {showCharacter && discovery.isFavorite && (
              <p className="pt-4 text-center text-xs text-muted-foreground">
                <Heart className="ml-1 inline h-3.5 w-3.5 fill-current text-rose-600" />
                הדמות שמורה במועדפים
              </p>
            )}
          </div>
        </div>
      </div>
    </TooltipProvider>
  );
}
