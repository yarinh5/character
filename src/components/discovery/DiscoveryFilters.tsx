import { useEffect, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { ChevronDown, FilterX, SlidersHorizontal } from "lucide-react";
import { supabase } from "@/integrations/supabase/client";
import type { DiscoveryFilters } from "@/hooks/useDiscovery";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Slider } from "@/components/ui/slider";

type DiscoveryCity = {
  id: string;
  display_name_he: string;
  latitude: number | null;
  longitude: number | null;
};

type DiscoveryFilterData = {
  cities: DiscoveryCity[];
  interests: string[];
};

type DiscoveryFiltersProps = {
  filters: DiscoveryFilters;
  onChange: (filters: DiscoveryFilters) => void;
};

const AGE_MIN = 18;
const AGE_MAX = 80;

async function fetchAvailableCities() {
  const [{ data: cities, error: citiesError }, { data: characters, error: charactersError }] =
    await Promise.all([
      supabase
        .from("discovery_cities")
        .select("id, display_name_he, latitude, longitude")
        .eq("is_active", true)
        .order("display_name_he"),
      supabase
        .from("characters")
        .select("interests, discovery_city_id")
        .eq("is_active", true)
        .eq("is_visible", true),
    ]);

  if (citiesError) throw citiesError;
  if (charactersError) throw charactersError;

  const assignedCityIds = new Set(
    (characters ?? [])
      .map((character) => character.discovery_city_id)
      .filter((cityId): cityId is string => Boolean(cityId)),
  );
  const interests = Array.from(
    new Set(
      (characters ?? []).flatMap((character) =>
        (character.interests ?? []).map((interest) => interest.trim()).filter(Boolean),
      ),
    ),
  ).sort((a, b) => a.localeCompare(b, "he"));

  return {
    cities: ((cities ?? []) as DiscoveryCity[]).filter((city) => assignedCityIds.has(city.id)),
    interests,
  } satisfies DiscoveryFilterData;
}

export function DiscoveryFilters({ filters, onChange }: DiscoveryFiltersProps) {
  const [mobileOpen, setMobileOpen] = useState(false);
  const citiesQuery = useQuery({
    queryKey: ["discovery-filter-cities"],
    queryFn: fetchAvailableCities,
  });
  const ageRange: [number, number] = [
    Math.min(Math.max(filters.min_age ?? AGE_MIN, AGE_MIN), AGE_MAX),
    Math.min(Math.max(filters.max_age ?? AGE_MAX, AGE_MIN), AGE_MAX),
  ];
  const hasAgeFilter = filters.min_age !== null || filters.max_age !== null;
  const ageRangeLabel = !hasAgeFilter
    ? "כל הגילים"
    : `גיל ${ageRange[0]}-${ageRange[1]}${ageRange[1] === AGE_MAX ? "+" : ""}`;
  const showCityFilter = Boolean(citiesQuery.data?.cities.length);
  const showInterestFilter = Boolean(citiesQuery.data?.interests.length);
  const hasActiveFilters =
    hasAgeFilter ||
    filters.city_id !== null ||
    filters.max_distance_km !== null ||
    filters.favorites_only ||
    filters.recycled_only ||
    filters.interest !== null;

  useEffect(() => {
    if (!citiesQuery.data) return;

    const cityIsAvailable =
      !filters.city_id || citiesQuery.data.cities.some((city) => city.id === filters.city_id);
    const interestIsAvailable =
      !filters.interest || citiesQuery.data.interests.includes(filters.interest);
    if (cityIsAvailable && interestIsAvailable) return;

    onChange({
      ...filters,
      city_id: cityIsAvailable ? filters.city_id : null,
      interest: interestIsAvailable ? filters.interest : null,
    });
  }, [citiesQuery.data, filters, onChange]);

  return (
    <section
      className="rounded-2xl border border-[var(--panel-line)] bg-card shadow-sm"
      aria-label="סינון גילוי"
    >
      <h2 className="hidden items-center gap-2 border-b p-5 text-base font-bold lg:flex">
        <SlidersHorizontal className="size-4 text-primary" aria-hidden="true" />
        מסנני גילוי
      </h2>
      <button
        type="button"
        className="flex min-h-11 w-full items-center gap-2 rounded-2xl px-4 text-sm font-semibold lg:hidden"
        aria-controls="discovery-filter-fields"
        aria-expanded={mobileOpen}
        onClick={() => setMobileOpen(!mobileOpen)}
      >
        <SlidersHorizontal className="size-4 text-primary" aria-hidden="true" />
        מסנני גילוי
        {hasActiveFilters && (
          <span className="rounded-full bg-accent px-2 py-0.5 text-xs text-primary">פעילים</span>
        )}
        <ChevronDown
          className={`ms-auto size-4 text-muted-foreground transition-transform ${mobileOpen ? "rotate-180" : ""}`}
          aria-hidden="true"
        />
      </button>
      <div
        id="discovery-filter-fields"
        className={`p-4 lg:block lg:p-5 ${mobileOpen ? "block border-t lg:border-t-0" : "hidden"}`}
      >
        <div className="flex items-center justify-between gap-3">
          <div className="flex items-baseline gap-2">
            <Label htmlFor="discovery-age-range">טווח גיל</Label>
            <span
              className={
                hasAgeFilter
                  ? "text-sm font-medium text-foreground"
                  : "text-sm text-muted-foreground"
              }
            >
              {ageRangeLabel}
            </span>
          </div>
          {hasActiveFilters && (
            <Button
              type="button"
              variant="ghost"
              size="sm"
              onClick={() =>
                onChange({
                  min_age: null,
                  max_age: null,
                  city_id: null,
                  max_distance_km: null,
                  favorites_only: false,
                  recycled_only: false,
                  interest: null,
                })
              }
            >
              <FilterX className="h-4 w-4" />
              נקה
            </Button>
          )}
        </div>
        <div className="mt-2 rounded-lg bg-muted/70 px-3 py-3">
          <Slider
            id="discovery-age-range"
            className="min-h-8"
            min={AGE_MIN}
            max={AGE_MAX}
            step={1}
            minStepsBetweenThumbs={1}
            dir="ltr"
            value={ageRange}
            onValueChange={([firstValue = AGE_MIN, secondValue = AGE_MAX]) => {
              const minAge = Math.min(firstValue, secondValue);
              const maxAge = Math.max(firstValue, secondValue);
              onChange({
                ...filters,
                min_age: minAge === AGE_MIN && maxAge === AGE_MAX ? null : minAge,
                max_age: minAge === AGE_MIN && maxAge === AGE_MAX ? null : maxAge,
              });
            }}
            aria-label="טווח גיל"
          />
          <div className="mt-2 flex justify-between text-sm text-muted-foreground" dir="ltr">
            <span>{AGE_MIN}</span>
            <span>{AGE_MAX}+</span>
          </div>
        </div>

        {showCityFilter && (
          <div className="mt-4 space-y-2">
            <Label htmlFor="discovery-city">עיר</Label>
            <Select
              dir="rtl"
              value={filters.city_id ?? "all"}
              onValueChange={(cityId) =>
                onChange({ ...filters, city_id: cityId === "all" ? null : cityId })
              }
            >
              <SelectTrigger id="discovery-city" className="h-11 bg-background shadow-none">
                <SelectValue placeholder="כל הערים" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="all">כל הערים</SelectItem>
                {citiesQuery.data?.cities.map((city) => (
                  <SelectItem key={city.id} value={city.id}>
                    {city.display_name_he}
                    {(city.latitude === null || city.longitude === null) && " (מרחק לא ידוע)"}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          </div>
        )}

        <div className="mt-4 space-y-2">
          <Label htmlFor="discovery-distance">מרחק מרבי מהעיר שלי (ק״מ)</Label>
          <Input
            id="discovery-distance"
            className="h-11 bg-background shadow-none"
            type="number"
            inputMode="numeric"
            min={1}
            max={1000}
            value={filters.max_distance_km ?? ""}
            placeholder="ללא הגבלת מרחק"
            onChange={(event) => {
              const raw = event.target.value;
              const distance = raw === "" ? null : Number(raw);
              if (
                distance !== null &&
                (!Number.isInteger(distance) || distance < 1 || distance > 1000)
              )
                return;
              onChange({ ...filters, max_distance_km: distance });
            }}
          />
          <p className="text-xs text-muted-foreground">
            דמויות ללא קואורדינטות אינן מוצגות כאשר מסנן המרחק פעיל.
          </p>
        </div>

        <div className="mt-4 grid gap-4 sm:max-lg:grid-cols-2">
          {showInterestFilter && (
            <div className="space-y-2">
              <Label htmlFor="discovery-interest">תחום עניין</Label>
              <Select
                dir="rtl"
                value={filters.interest ?? "all"}
                onValueChange={(interest) =>
                  onChange({ ...filters, interest: interest === "all" ? null : interest })
                }
              >
                <SelectTrigger id="discovery-interest" className="h-11 bg-background shadow-none">
                  <SelectValue placeholder="כל תחומי העניין" />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="all">כל תחומי העניין</SelectItem>
                  {citiesQuery.data?.interests.map((interest) => (
                    <SelectItem key={interest} value={interest}>
                      {interest}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
            </div>
          )}

          <div className="space-y-2">
            <Label htmlFor="discovery-recycled">הצגה</Label>
            <Select
              dir="rtl"
              value={filters.recycled_only ? "recycled" : "all"}
              onValueChange={(value) =>
                onChange({ ...filters, recycled_only: value === "recycled" })
              }
            >
              <SelectTrigger id="discovery-recycled" className="h-11 bg-background shadow-none">
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="all">כל הדמויות</SelectItem>
                <SelectItem value="recycled">מדמויות שנצפו בעבר</SelectItem>
              </SelectContent>
            </Select>
          </div>
        </div>

        <label className="mt-4 flex min-h-11 cursor-pointer items-center gap-2 border-t pt-2 text-sm font-medium">
          <Checkbox
            checked={filters.favorites_only}
            onCheckedChange={(checked) =>
              onChange({ ...filters, favorites_only: checked === true })
            }
          />
          מועדפים בלבד
        </label>
      </div>
    </section>
  );
}
