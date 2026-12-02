import { expect, it, vi } from "vitest";
import { fetchOperatorPerformance } from "@/lib/operatorPerformance";

const db = vi.hoisted(() => ({ rpc: vi.fn(), tables: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc: db.rpc, from: db.tables } }));

it("uses qualified reply counts for monthly performance and the point wallet for balance", async () => {
  vi.useFakeTimers();
  vi.setSystemTime(new Date("2026-12-02T02:00:00Z"));
  try {
    db.rpc.mockResolvedValue({
      data: [
        { month: "2026-11-01", points: 53, scored_messages: 0 },
        { month: "2026-12-01", points: 12.5, scored_messages: 2 },
      ],
      error: null,
    });
    db.tables.mockImplementation((table: string) => {
      const values: Record<string, unknown> = {
        operators: {
          id: "operator",
          is_active: true,
          full_name: "Synthetic",
          availability_status: "available",
        },
        character_operator_assignments: [],
        operator_point_wallets: { balance: 19.5 },
      };
      if (!(table in values)) throw new Error(`Unexpected table ${table}`);
      const result = { data: values[table], error: null };
      const query = {
        select: () => query,
        eq: () => query,
        maybeSingle: async () => result,
        then: (resolve: (value: unknown) => unknown) => Promise.resolve(result).then(resolve),
      };
      return query;
    });
    const stats = await fetchOperatorPerformance("operator");
    expect(db.rpc).toHaveBeenCalledWith("get_operator_performance_months", {
      _operator_id: "operator",
      _from_month: "2026-01-01",
    });
    expect(stats).toMatchObject({
      availablePoints: 19.5,
      currentPoints: 12.5,
      currentScoredMessages: 2,
      previousMonthPoints: 53,
      monthlyPointChange: -40.5,
      monthlyMessageChange: 2,
    });
    expect(stats.monthlyHistory.map((r) => r.scoredMessages)).toEqual([2, 0]);
  } finally {
    vi.useRealTimers();
  }
});
