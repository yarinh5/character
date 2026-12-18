import { useEffect, useRef } from "react";
import { DiscoveryCard } from "@/components/discovery/DiscoveryCard";
import type { DiscoveryCharacter } from "@/hooks/useDiscovery";

type DiscoveryDeckProps = {
  character: DiscoveryCharacter;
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

export function DiscoveryDeck({ character, ...props }: DiscoveryDeckProps) {
  const headingRef = useRef<HTMLHeadingElement>(null);

  useEffect(() => {
    headingRef.current?.focus();
  }, [character.id]);

  return <DiscoveryCard character={character} headingRef={headingRef} {...props} />;
}
