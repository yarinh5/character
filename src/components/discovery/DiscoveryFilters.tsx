import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { ChevronDown, FilterX, SlidersHorizontal } from "lucide-react";
import { supabase } from "@/integrations/supabase/client";
import {
  EMPTY_DISCOVERY_FILTERS,
  hasDiscoveryFilters,
  selectedInterests,
  type DiscoveryFilters as FilterState,
} from "@/hooks/useDiscovery";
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
import * as Slider from "@radix-ui/react-slider";

type DiscoveryCity = {
  id: string;
  display_name_he: string;
  latitude: number | null;
  longitude: number | null;
};

type DiscoveryFilterData = {
  cities: DiscoveryCity[];
  interests: Map<string, string>;
};

type DiscoveryFiltersProps = {
  filters: FilterState;
  onChange: (filters: FilterState) => void;
};

const AGE_MIN = 18;
const AGE_MAX = 80;

async function readAll<T>(
  page: (
    from: number,
    to: number,
  ) => PromiseLike<{
    data: T[] | null;
    count: number | null;
    error: unknown;
  }>,
) {
  const rows: T[] = [];
  for (;;) {
    const { data, count, error } = await page(rows.length, rows.length + 499);
    if (error) throw error;
    if (
      !data ||
      count === null ||
      !Number.isInteger(count) ||
      (!data.length && rows.length < count)
    ) {
      throw new Error("incomplete_discovery_options");
    }
    rows.push(...data);
    if (rows.length >= count) return rows;
  }
}

async function fetchFilterData() {
  const [cities, characters] = await Promise.all([
    readAll<DiscoveryCity>((from, to) =>
      supabase
        .from("discovery_cities")
        .select("id, display_name_he, latitude, longitude", { count: "exact" })
        .eq("is_active", true)
        .order("display_name_he")
        .order("id")
        .range(from, to),
    ),
    readAll<{ interests: string[] | null; discovery_city_id: string | null }>((from, to) =>
      supabase
        .from("characters")
        .select("interests, discovery_city_id", { count: "exact" })
        .eq("is_active", true)
        .eq("is_visible", true)
        .order("id")
        .range(from, to),
    ),
  ]);
  const assignedCityIds = new Set(characters.map((character) => character.discovery_city_id));
  const interests = new Map<string, string>();
  for (const character of characters) {
    for (const interest of character.interests ?? []) {
      const label = interest.trim();
      const key = label.toLowerCase();
      if (key && !interests.has(key)) interests.set(key, label);
    }
  }

  return {
    cities: cities.filter((city) => assignedCityIds.has(city.id)),
    interests,
  } satisfies DiscoveryFilterData;
}

export function DiscoveryFilters({ filters, onChange }: DiscoveryFiltersProps) {
  const [mobileOpen, setMobileOpen] = useState(false);
  const options = useQuery({
    queryKey: ["discovery-filter-cities"],
    queryFn: fetchFilterData,
  });
  const ageRange: [number, number] = [
    Math.min(Math.max(filters.min_age ?? AGE_MIN, AGE_MIN), AGE_MAX),
    Math.min(Math.max(filters.max_age ?? AGE_MAX, AGE_MIN), AGE_MAX),
  ];
  const hasAgeFilter = filters.min_age !== null || filters.max_age !== null;
  const ageRangeLabel = !hasAgeFilter
    ? "כל הגילים"
    : `גיל ${ageRange[0]}-${ageRange[1]}${ageRange[1] === AGE_MAX ? "+" : ""}`;
  const cities = options.data?.cities ?? [];
  const hasActiveFilters = hasDiscoveryFilters(filters);
  const selected = new Set(selectedInterests(filters));
  const choices = new Map(options.data?.interests);
  for (const key of selected) {
    if (!choices.has(key)) choices.set(key, key);
  }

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
              onClick={() => onChange(EMPTY_DISCOVERY_FILTERS)}
            >
              <FilterX className="h-4 w-4" />
              נקה
            </Button>
          )}
        </div>
        <div className="mt-2 rounded-lg bg-muted/70 px-3 py-3">
          <Slider.Root
            id="discovery-age-range"
            className="relative flex min-h-8 w-full touch-none select-none items-center"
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
                max_age: maxAge === AGE_MAX ? null : maxAge,
              });
            }}
            aria-label="טווח גיל"
          >
            <Slider.Track className="relative h-1.5 w-full grow overflow-hidden rounded-full bg-primary/20">
              <Slider.Range className="absolute h-full bg-primary" />
            </Slider.Track>
            {["גיל מינימלי", "גיל מקסימלי"].map((label) => (
              <Slider.Thumb
                key={label}
                aria-label={label}
                className="block h-5 w-5 rounded-full border border-primary/50 bg-background shadow transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
              />
            ))}
          </Slider.Root>
          <div className="mt-2 flex justify-between text-sm text-muted-foreground" dir="ltr">
            <span>{AGE_MIN}</span>
            <span>{AGE_MAX}+</span>
          </div>
        </div>

        {options.isError && (
          <div role="alert" className="mt-4 text-sm text-destructive">
            טעינת הערים ותחומי העניין נכשלה
            <Button
              variant="ghost"
              size="sm"
              disabled={options.isFetching}
              onClick={() => void options.refetch()}
            >
              נסה שוב
            </Button>
          </div>
        )}
        {(cities.length > 0 || filters.city_id) && (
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
                {filters.city_id && !cities.some((city) => city.id === filters.city_id) && (
                  <SelectItem value={filters.city_id}>העיר שנבחרה</SelectItem>
                )}
                {cities.map((city) => (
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
            מרחק לא ידוע אינו נחשב להתאמה לטווח שנבחר.
          </p>
        </div>

        <div className="mt-4">
          {choices.size > 0 && (
            <fieldset className="min-w-0 space-y-2">
              <legend className="text-sm font-medium">
                תחומי עניין {selected.size > 0 && `(${selected.size})`}
              </legend>
              <div className="max-h-48 overflow-y-auto rounded-lg border px-3">
                {[...choices]
                  .sort(([a], [b]) => a.localeCompare(b, "he"))
                  .map(([key, label]) => (
                    <label
                      key={key}
                      className="flex min-h-11 cursor-pointer items-center gap-2 text-sm"
                    >
                      <Checkbox
                        checked={selected.has(key)}
                        onCheckedChange={(checked) => {
                          const next = new Set(selected);
                          if (checked === true) next.add(key);
                          else next.delete(key);
                          const values = [...next].sort();
                          onChange({
                            ...filters,
                            interest: values.length === 1 ? values[0] : null,
                            interests: values.length > 1 ? values : undefined,
                          });
                        }}
                      />
                      <bdi className="min-w-0 break-words">{label}</bdi>
                    </label>
                  ))}
              </div>
            </fieldset>
          )}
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
