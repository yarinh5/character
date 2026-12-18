import type { RefObject } from "react";
import { Card, CardContent } from "@/components/ui/card";
import type { DiscoveryCharacter } from "@/hooks/useDiscovery";
import { useSwipeGesture } from "@/hooks/useSwipeGesture";
import { DiscoveryActionBar } from "@/components/discovery/DiscoveryActionBar";

type DiscoveryCardProps = {
  character: DiscoveryCharacter;
  headingRef: RefObject<HTMLHeadingElement | null>;
  isFavorite: boolean;
  isLiked: boolean;
  conversationId: string | null;
  disabled: boolean;
  startingChat: boolean;
  onPass: () => void;
  onLike: () => void;
  onRemoveLike: () => void;
  onFavorite: () => void;
  onStartChat: () => void;
  onViewProfile: () => void;
};

export function DiscoveryCard({
  character,
  headingRef,
  isFavorite,
  isLiked,
  conversationId,
  disabled,
  startingChat,
  onPass,
  onLike,
  onRemoveLike,
  onFavorite,
  onStartChat,
  onViewProfile,
}: DiscoveryCardProps) {
  const { dragX, isDragging, handlers } = useSwipeGesture({
    disabled,
    onSwipeLeft: onPass,
    onSwipeRight: onLike,
  });
  const dragProgress = Math.min(1, Math.abs(dragX) / 96);
  const interests = character.interests ?? [];
  const preview = character.short_description?.trim();

  return (
    <Card
      {...handlers}
      className="touch-pan-y select-none overflow-hidden rounded-3xl border-[var(--panel-line)] shadow-elegant transition-transform duration-200 motion-reduce:transition-none"
      style={{
        transform: `translateX(${dragX}px) rotate(${dragX / 18}deg)`,
        transition: isDragging ? "none" : undefined,
      }}
    >
      <div className="discovery-photo relative isolate">
        {character.avatar_url ? (
          <img
            src={character.avatar_url}
            alt={character.name}
            className="absolute inset-0 h-full w-full object-cover object-[center_34%]"
            draggable={false}
          />
        ) : (
          <div className="discovery-initials" aria-hidden="true">
            <span>{character.name[0]}</span>
          </div>
        )}
        <div
          aria-hidden="true"
          className="pointer-events-none absolute inset-0 bg-linear-to-t from-black/85 via-black/5 via-55% to-transparent"
        />
        <div
          aria-hidden="true"
          className="absolute inset-y-0 right-0 flex w-1/2 items-center justify-center bg-rose-600/75 text-sm font-semibold text-white"
          style={{ opacity: dragX < 0 ? dragProgress : 0 }}
        >
          דלג
        </div>
        <div
          aria-hidden="true"
          className="absolute inset-y-0 left-0 flex w-1/2 items-center justify-center bg-emerald-600/75 text-sm font-semibold text-white"
          style={{ opacity: dragX > 0 ? dragProgress : 0 }}
        >
          אהבתי
        </div>
        <span className="absolute start-4 top-4 inline-flex items-center gap-1.5 rounded-full bg-white px-3 py-1 text-xs font-semibold text-slate-800 shadow-sm">
          <span
            aria-hidden="true"
            className={`size-2 rounded-full ${character.availability_status === "available" ? "bg-emerald-700" : "bg-slate-500"}`}
          />
          {character.availability_status === "available" ? "זמינה" : "לא זמינה כרגע"}
        </span>
        {isLiked && (
          <span className="absolute end-4 top-4 rounded-full bg-rose-700 px-2.5 py-1 text-xs font-semibold text-white">
            אהבת
          </span>
        )}
        <div className="absolute inset-x-0 bottom-0 px-5 pb-5 text-white md:px-7 md:pb-6">
          {(character.radius_status === "outside" || character.radius_status === "unknown") && (
            <p
              className="mb-2 w-fit rounded-md bg-black/75 px-2 py-1 text-sm font-semibold text-white"
              role="status"
            >
              {character.radius_status === "outside" ? "מחוץ לטווח המרחק שנבחר" : "המרחק אינו ידוע"}
            </p>
          )}
          <div className="flex flex-wrap items-baseline gap-x-3">
            <h2
              ref={headingRef}
              tabIndex={-1}
              className="min-w-0 max-w-full break-words text-4xl leading-tight font-extrabold outline-none md:text-5xl"
            >
              {character.name}
            </h2>
            {character.fictional_age != null && (
              <span className="text-base font-medium">גיל {character.fictional_age}</span>
            )}
          </div>
          {character.category && <p className="mt-0.5 text-sm font-medium">{character.category}</p>}
        </div>
      </div>
      <CardContent className="space-y-4 p-4 sm:p-6">
        {preview && (
          <p className="line-clamp-3 text-base leading-relaxed text-card-foreground [overflow-wrap:anywhere]">
            {preview}
          </p>
        )}
        {interests.length > 0 && (
          <div className="flex flex-wrap gap-1.5">
            {interests.slice(0, 3).map((interest) => (
              <span
                key={interest}
                className="max-w-full break-words rounded-full bg-accent/70 px-3 py-1 text-xs font-medium text-accent-foreground"
              >
                {interest}
              </span>
            ))}
          </div>
        )}
        <DiscoveryActionBar
          isFavorite={isFavorite}
          isLiked={isLiked}
          conversationId={conversationId}
          disabled={disabled}
          startingChat={startingChat}
          onPass={onPass}
          onLike={onLike}
          onRemoveLike={onRemoveLike}
          onFavorite={onFavorite}
          onStartChat={onStartChat}
          onViewProfile={onViewProfile}
        />
      </CardContent>
    </Card>
  );
}
