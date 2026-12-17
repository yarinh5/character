import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { render, screen, waitFor } from "@testing-library/react";
import { expect, it, vi } from "vitest";
import { DiscoveryFilters } from "@/components/discovery/DiscoveryFilters";
import { EMPTY_DISCOVERY_FILTERS } from "@/hooks/useDiscovery";

vi.stubGlobal(
  "ResizeObserver",
  class {
    observe = vi.fn();
    unobserve = vi.fn();
    disconnect = vi.fn();
  },
);

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    from: (table: string) => {
      const query = {
        select: () => query,
        eq: () => query,
        order: () => query,
        range: async () => ({
          count: 2,
          data:
            table === "discovery_cities"
              ? [
                  { id: "unknown", display_name_he: "עיר א", latitude: null, longitude: 31 },
                  { id: "known", display_name_he: "עיר ב", latitude: 0, longitude: 31 },
                ]
              : [
                  { discovery_city_id: "unknown", interests: [] },
                  { discovery_city_id: "known", interests: [] },
                ],
          error: null,
        }),
      };
      return query;
    },
  },
}));

it.each([
  ["unknown", "עיר א (מרחק לא ידוע)"],
  ["known", "עיר ב"],
])("renders the distance status for city %s without changing the filter", async (cityId, label) => {
  const client = new QueryClient();
  const onChange = vi.fn();
  render(
    <QueryClientProvider client={client}>
      <DiscoveryFilters
        filters={{ ...EMPTY_DISCOVERY_FILTERS, city_id: cityId }}
        onChange={onChange}
      />
    </QueryClientProvider>,
  );
  await waitFor(() =>
    expect(screen.getByRole("combobox", { name: "עיר" }).textContent).toBe(label),
  );
  expect(onChange).not.toHaveBeenCalled();
});

it("keeps unavailable selections removable instead of silently broadening a search", async () => {
  const onChange = vi.fn();
  render(
    <QueryClientProvider client={new QueryClient()}>
      <DiscoveryFilters
        filters={{ ...EMPTY_DISCOVERY_FILTERS, city_id: "removed", interest: "old" }}
        onChange={onChange}
      />
    </QueryClientProvider>,
  );
  expect(await screen.findByRole("checkbox", { name: "old" })).toBeChecked();
  expect(screen.getByRole("combobox", { name: "עיר" })).toHaveTextContent("העיר שנבחרה");
  expect(onChange).not.toHaveBeenCalled();
});
