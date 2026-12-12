import { queryOptions } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";

type City = { id: string; display_name_he: string };

function isCityList(value: unknown): value is City[] {
  return (
    Array.isArray(value) &&
    value.every(
      (item) =>
        typeof item === "object" &&
        item !== null &&
        typeof (item as Record<string, unknown>).id === "string" &&
        typeof (item as Record<string, unknown>).display_name_he === "string",
    )
  );
}

// Hand off a recent navigation prefetch, not a long-lived copy of the wallet or form.
export const clientProfileNavigation = (userId: string) =>
  queryOptions({
    queryKey: ["client-profile-navigation", userId],
    gcTime: 10_000,
    staleTime: 5_000,
    retry: false,
    queryFn: async () => {
      const [profile, client, wallet, cities] = await Promise.all([
        supabase
          .from("profiles")
          .select("display_name, avatar_url, email, status")
          .eq("user_id", userId)
          .maybeSingle(),
        supabase
          .from("client_profiles")
          .select(
            "interests, conversation_preferences, bio, relationship_status, smoking_status, first_name, last_name, date_of_birth, computed_age, age, city_id, preferred_min_age, preferred_max_age, preferred_distance_km, content_preferences, character_preferences, profile_image_url, profile_image_urls",
          )
          .eq("user_id", userId)
          .maybeSingle(),
        supabase.from("credit_wallets").select("balance").eq("user_id", userId).maybeSingle(),
        supabase
          .from("discovery_cities")
          .select("id, display_name_he")
          .eq("is_active", true)
          .order("display_name_he"),
      ]);
      if (
        profile.error ||
        client.error ||
        wallet.error ||
        cities.error ||
        !profile.data ||
        !client.data
      ) {
        throw new Error("profile_load_failed");
      }
      const cityRows = cities.data ?? [];
      if (!isCityList(cityRows)) throw new Error("profile_cities_invalid");
      return {
        profile: profile.data,
        client: client.data,
        balance: wallet.data?.balance ?? null,
        cities: cityRows,
      };
    },
  });
