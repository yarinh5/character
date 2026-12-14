import type { ComponentProps } from "react";
import { Check, Heart, HeartOff, MessageCirclePlus, Star, UserRound, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip";

type DiscoveryActionBarProps = {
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

function IconAction({
  label,
  children,
  ...props
}: ComponentProps<typeof Button> & { label: string }) {
  return (
    <Tooltip>
      <TooltipTrigger asChild>
        <Button {...props} size="icon" aria-label={label}>
          {children}
        </Button>
      </TooltipTrigger>
      <TooltipContent>{label}</TooltipContent>
    </Tooltip>
  );
}

export function DiscoveryActionBar({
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
}: DiscoveryActionBarProps) {
  return (
    <div
      className="flex flex-wrap items-center justify-between gap-3 border-t pt-4"
      onPointerDown={(event) => event.stopPropagation()}
    >
      <div className="flex flex-1 items-center justify-center gap-2 sm:justify-start">
        <IconAction
          label="דלג"
          variant="outline"
          disabled={disabled}
          onClick={onPass}
          className="size-11 rounded-full bg-card text-muted-foreground shadow-none"
        >
          <X className="h-5 w-5" />
        </IconAction>
        <IconAction
          label={isFavorite ? "הסר ממועדפים" : "הוסף למועדפים"}
          variant="outline"
          disabled={disabled}
          onClick={onFavorite}
          aria-pressed={isFavorite}
          className="size-11 rounded-full bg-card shadow-none"
        >
          <Star className={`h-5 w-5 ${isFavorite ? "fill-amber-400 text-amber-500" : ""}`} />
        </IconAction>
        <IconAction
          label={isLiked ? "אהבת" : "אהבתי"}
          disabled={disabled}
          onClick={onLike}
          className="size-11 rounded-full bg-rose-100 text-rose-800 shadow-none hover:bg-rose-200 dark:bg-rose-950 dark:text-rose-300 dark:hover:bg-rose-900"
        >
          {isLiked ? <Check className="h-5 w-5" /> : <Heart className="h-5 w-5 fill-current" />}
        </IconAction>
        {isLiked && (
          <IconAction
            label="הסר לייק"
            variant="outline"
            disabled={disabled}
            onClick={onRemoveLike}
            className="size-11 rounded-full bg-card shadow-none"
          >
            <HeartOff className="h-5 w-5" />
          </IconAction>
        )}
      </div>
      <div className="flex w-full flex-wrap gap-2 sm:w-auto sm:grow sm:justify-end">
        <Button
          variant="outline"
          disabled={disabled}
          onClick={onViewProfile}
          className="h-11 flex-1 rounded-xl bg-card sm:flex-none"
        >
          <UserRound className="h-4 w-4" />
          לפרופיל
        </Button>
        <Button
          disabled={disabled || startingChat}
          onClick={onStartChat}
          className="h-11 flex-1 rounded-xl px-5 sm:flex-none"
        >
          <MessageCirclePlus className="h-4 w-4" />
          {startingChat ? "פותח שיחה..." : conversationId ? "המשך שיחה" : "התחל שיחה"}
        </Button>
      </div>
    </div>
  );
}
