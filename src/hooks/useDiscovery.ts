import { useCallback, useEffect, useMemo, useState } from "react";
import { skipToken, useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import type { Database, Json } from "@/integrations/supabase/types";
import { useRemoveCharacterLike } from "./useRemoveCharacterLike";
import { refreshLikedProfiles } from "@/lib/clientLikedProfiles";

export type DiscoveryCharacter =
  Database["public"]["Functions"]["get_discovery_card"]["Returns"][number];
export type DiscoveryFilters = {
  min_age: number | null;
  max_age: number | null;
  city_id: string | null;
  max_distance_km: number | null;
  favorites_only: boolean;
  interest: string | null;
  interests?: string[];
};

type DiscoveryRpcFilters = {
  min_age?: number;
  max_age?: number;
  city_id?: string;
  max_distance_km?: number;
  favorites_only: boolean;
  interest?: string;
  interests?: string[];
  interest_match?: "any";
  suggestions?: true;
};
export type DiscoveryCharacterWithFilters = DiscoveryCharacter & {
  filtersSnapshot: DiscoveryRpcFilters;
};
type Swipe = "like" | "pass";
type DismissedCard = Pick<DiscoveryCharacterWithFilters, "id" | "cycle_id">;
type FavoriteMutationContext = { previousValue: boolean | undefined };
type SwipeMutationContext = { previousDismissedCard: DismissedCard | null; clientId?: string };

export const EMPTY_DISCOVERY_FILTERS: DiscoveryFilters = {
  min_age: null,
  max_age: null,
  city_id: null,
  max_distance_km: null,
  favorites_only: false,
  interest: null,
};

const SUGGESTIONS: DiscoveryRpcFilters = {
  favorites_only: false,
  suggestions: true,
};

export function selectedInterests(filters: DiscoveryFilters) {
  const values = filters.interests ?? (filters.interest ? [filters.interest] : []);
  return [...new Set(values.map((value) => value.trim().toLowerCase()).filter(Boolean))].sort();
}

export function hasDiscoveryFilters(filters: DiscoveryFilters) {
  return (
    filters.min_age !== null ||
    filters.max_age !== null ||
    filters.city_id !== null ||
    filters.max_distance_km !== null ||
    filters.favorites_only ||
    selectedInterests(filters).length > 0
  );
}

function isBusinessError(error: unknown, code: string) {
  return (
    typeof error === "object" &&
    error !== null &&
    "message" in error &&
    String(error.message).includes(code)
  );
}

export function isRegistrationEligibilityDenial(error: unknown) {
  return (
    typeof error === "object" &&
    error !== null &&
    "code" in error &&
    error.code === "42501" &&
    "message" in error &&
    error.message === "client_registration_not_eligible"
  );
}

function isAdmissionDenial(error: unknown) {
  return (
    isRegistrationEligibilityDenial(error) ||
    (typeof error === "object" &&
      error !== null &&
      "message" in error &&
      [
        "client_account_inactive",
        "not_authenticated",
        "client_consent_required",
        "client_consent_policy_unconfigured",
        "client_onboarding_required",
      ].includes(String(error.message)))
  );
}

function isDiscoveryReadDenied(error: unknown) {
  return (
    isAdmissionDenial(error) ||
    (typeof error === "object" && error !== null && "code" in error && error.code === "42501")
  );
}

function serializeDiscoveryFilters(filters: DiscoveryFilters): DiscoveryRpcFilters {
  const payload: DiscoveryRpcFilters = {
    favorites_only: filters.favorites_only,
  };

  if (filters.min_age !== null) payload.min_age = filters.min_age;
  if (filters.max_age !== null) payload.max_age = filters.max_age;
  if (filters.city_id !== null) payload.city_id = filters.city_id;
  if (filters.max_distance_km !== null) payload.max_distance_km = filters.max_distance_km;
  const interests = selectedInterests(filters);
  if (interests.length === 1) payload.interest = interests[0];
  if (interests.length > 1) {
    payload.interests = interests;
    payload.interest_match = "any";
  }

  return payload;
}

async function fetchDiscoveryCharacter(
  filtersSnapshot: DiscoveryRpcFilters,
  suggestionRadius: number | null = null,
): Promise<DiscoveryCharacterWithFilters | null> {
  const { data, error } = await supabase.rpc("get_discovery_card", {
    _filters: filtersSnapshot as Json,
    ...(suggestionRadius !== null && { _suggestion_radius_km: suggestionRadius }),
  });
  if (error) throw error;
  if (!Array.isArray(data)) throw new Error("invalid_discovery_response");
  if (data.length === 0) return null;
  const character = data[0];
  if (data.length !== 1 || !character?.id || !character.cycle_id) {
    throw new Error("invalid_discovery_response");
  }
  return { ...character, filtersSnapshot };
}

function discoveryKey(clientId: string | undefined, snapshot: DiscoveryRpcFilters) {
  return ["discovery-card", clientId, JSON.stringify(snapshot)] as const;
}

export function useDiscovery(userId?: string, filters: DiscoveryFilters = EMPTY_DISCOVERY_FILTERS) {
  const queryClient = useQueryClient();
  const [dismissedCard, setDismissedCard] = useState<DismissedCard | null>(null);
  const [favoriteOverride, setFavoriteOverride] = useState<boolean | undefined>();
  const filtersSnapshot = useMemo(() => serializeDiscoveryFilters(filters), [filters]);
  const exactKey = discoveryKey(userId, filtersSnapshot);
  const filtersKey = exactKey[2];
  const retry = (attempt: number, error: unknown) => !isDiscoveryReadDenied(error) && attempt < 3;
  const exactQuery = useQuery({
    queryKey: exactKey,
    queryFn: userId ? () => fetchDiscoveryCharacter(filtersSnapshot) : skipToken,
    retry,
  });
  const isSuggesting = Boolean(
    userId &&
    hasDiscoveryFilters(filters) &&
    exactQuery.isSuccess &&
    !exactQuery.isFetching &&
    exactQuery.data === null,
  );
  // Radius changes the label only. Swipes invalidate every radius for this one finite deck.
  const suggestionQuery = useQuery({
    queryKey: [...discoveryKey(userId, SUGGESTIONS), filters.max_distance_km],
    enabled: isSuggesting,
    queryFn: () => fetchDiscoveryCharacter(SUGGESTIONS, filters.max_distance_km),
    refetchOnWindowFocus: false,
    retry,
  });
  const discoveryQuery = isSuggesting ? suggestionQuery : exactQuery;

  useEffect(() => {
    if (userId && isDiscoveryReadDenied(discoveryQuery.error)) {
      queryClient.removeQueries({ queryKey: ["discovery-card", userId], type: "inactive" });
    }
  }, [discoveryQuery.error, queryClient, userId]);

  const fetchedCharacter = discoveryQuery.isError ? null : (discoveryQuery.data ?? null);
  const activeCharacter =
    fetchedCharacter &&
    !(
      dismissedCard?.id === fetchedCharacter.id &&
      dismissedCard.cycle_id === fetchedCharacter.cycle_id
    )
      ? fetchedCharacter
      : null;

  useEffect(() => {
    setDismissedCard(null);
    setFavoriteOverride(undefined);
  }, [filtersKey, userId, isSuggesting]);

  useEffect(() => {
    if (!fetchedCharacter) return;
    setFavoriteOverride(undefined);
  }, [fetchedCharacter?.cycle_id, fetchedCharacter?.id]);

  // A revoked card may also be cached under another filter or suggestion radius.
  // Reset removes the denied data before re-reading; invalidation alone retains it.
  const handleActionDenial = (error: unknown, characterId: string) => {
    const deniedClient = isAdmissionDenial(error);
    if (!userId || (!deniedClient && !isBusinessError(error, "character_not_available"))) {
      return false;
    }
    const cards = { queryKey: ["discovery-card", userId] };
    if (deniedClient) {
      void queryClient.resetQueries(cards);
    } else {
      // resetQueries reapplies its filter after clearing data, so match by stable key.
      for (const [
        queryKey,
        card,
      ] of queryClient.getQueriesData<DiscoveryCharacterWithFilters | null>(cards)) {
        if (card?.id === characterId) void queryClient.resetQueries({ queryKey, exact: true });
      }
    }
    return true;
  };

  const swipeMutation = useMutation({
    mutationFn: async ({
      character,
      swipe,
    }: {
      character: DiscoveryCharacterWithFilters;
      swipe: Swipe;
    }) => {
      const { data, error } = await supabase.rpc("set_character_swipe", {
        _character_id: character.id,
        _cycle_id: character.cycle_id,
        _filters: character.filtersSnapshot as Json,
        _swipe: swipe,
      });
      if (error) throw error;
      return data;
    },
    onMutate: ({ character }): SwipeMutationContext => {
      const previousDismissedCard = dismissedCard;
      if (
        fetchedCharacter?.id === character.id &&
        fetchedCharacter.cycle_id === character.cycle_id
      ) {
        setDismissedCard({ id: fetchedCharacter.id, cycle_id: fetchedCharacter.cycle_id });
      }
      return { previousDismissedCard, clientId: userId };
    },
    onSuccess: (_data, { character }, context) =>
      queryClient.invalidateQueries({
        queryKey: discoveryKey(context?.clientId, character.filtersSnapshot),
      }),
    onSettled: (_data, _error, { swipe }, context) => {
      if (swipe === "like" && context?.clientId) {
        void refreshLikedProfiles(queryClient, context.clientId);
      }
    },
    onError: (error, { character }, context) => {
      if (handleActionDenial(error, character.id)) return;
      if (
        isBusinessError(error, "stale_discovery_cycle") ||
        isBusinessError(error, "character_not_in_open_cycle") ||
        isBusinessError(error, "character_not_in_current_discovery_cycle") ||
        isBusinessError(error, "discovery_action_already_recorded")
      ) {
        void queryClient.invalidateQueries({
          queryKey: discoveryKey(context?.clientId, character.filtersSnapshot),
        });
        return;
      }
      setDismissedCard(context?.previousDismissedCard ?? null);
    },
  });

  const removal = useRemoveCharacterLike(userId, activeCharacter);

  const favoriteMutation = useMutation({
    mutationFn: async ({
      characterId,
      isFavorite,
    }: {
      characterId: string;
      isFavorite: boolean;
    }) => {
      const { data, error } = await supabase.rpc("set_character_favorite", {
        _character_id: characterId,
        _is_favorite: isFavorite,
      });
      if (error) throw error;
      return data;
    },
    onMutate: ({ isFavorite }): FavoriteMutationContext => {
      const previousValue = favoriteOverride;
      setFavoriteOverride(isFavorite);
      return { previousValue };
    },
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["favorites", userId] });
      if (filters.favorites_only) return queryClient.invalidateQueries({ queryKey: exactKey });
    },
    onError: (error, { characterId }, context) => {
      setFavoriteOverride(context?.previousValue);
      handleActionDenial(error, characterId);
    },
  });

  const swipe = useCallback(
    (character: DiscoveryCharacterWithFilters, action: Swipe) =>
      swipeMutation.mutateAsync({ character, swipe: action }),
    [swipeMutation],
  );

  const setFavorite = useCallback(
    (characterId: string, isFavorite: boolean) =>
      favoriteMutation.mutateAsync({ characterId, isFavorite }),
    [favoriteMutation],
  );

  return {
    activeCharacter,
    handleActionDenial,
    isSuggesting,
    isFavorite: favoriteOverride ?? activeCharacter?.is_favorite ?? false,
    retry: discoveryQuery.refetch,
    isLoading: discoveryQuery.isLoading,
    isRefreshing: discoveryQuery.isFetching && !discoveryQuery.isLoading,
    isError: discoveryQuery.isError,
    isEmpty: discoveryQuery.isSuccess && !discoveryQuery.isFetching && discoveryQuery.data === null,
    isSwipePending: swipeMutation.isPending,
    ...removal,
    isFavoritePending: favoriteMutation.isPending,
    swipe,
    setFavorite,
    error: discoveryQuery.error,
  };
}
