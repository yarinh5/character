import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { beforeEach, expect, it, vi } from "vitest";
import { AnalyticsContent } from "@/routes/operator.analytics";
import type { OperatorPerformanceSummary } from "@/lib/operatorPerformance";

const io = vi.hoisted(() => ({ rpc: vi.fn(), media: vi.fn(), retryImage: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc: io.rpc } }));
vi.mock("@/hooks/useMediaViewUrl", () => ({ useMediaViewUrl: io.media }));
vi.mock("@/components/operator/OperatorLayout", () => ({ useOperator: vi.fn() }));
vi.mock("@/lib/auth", () => ({ useAuth: vi.fn() }));
vi.mock("@tanstack/react-router", () => ({ createFileRoute: () => (options: unknown) => options }));

const data: OperatorPerformanceSummary = {
  operator: {
    id: "seller",
    full_name: "Seller",
    availability_status: "available",
    is_active: true,
  },
  currentMonthKey: "2026-01-01",
  currentPoints: 5,
  availablePoints: 11,
  currentScoredMessages: 2,
  previousMonthPoints: 3,
  monthlyPointChange: 2,
  monthlyMessageChange: 0,
  avgResponseSec: 0,
  assignedCharacters: [],
  monthlyHistory: [],
  chartData: [],
};
const rose = {
  gift_id: "00000000-0000-4000-8000-000000000041",
  gift_name: "Rose",
  quantity: 2,
  value_credits: 50,
  customer_names: ["Buyer A"],
};
const heart = {
  gift_id: "00000000-0000-4000-8000-000000000042",
  gift_name: "Heart",
  quantity: 1,
  value_credits: 40,
  customer_names: [],
};

function mount(role: "operator" | "admin" = "operator") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const view = (role: "operator" | "admin", userId: string) => (
    <QueryClientProvider client={client}>
      <AnalyticsContent data={data} viewer={{ role, userId }} />
    </QueryClientProvider>
  );
  const result = render(view(role, "viewer"));
  return {
    client,
    changeViewer: (role: "operator" | "admin", id: string) => result.rerender(view(role, id)),
  };
}

beforeEach(() => {
  io.rpc.mockReset();
  io.media.mockReset();
  io.media.mockImplementation((_kind: string, id?: string) => ({
    url: id && id !== heart.gift_id ? "/synthetic.webp" : null,
    status: id ? "ready" : "idle",
    retryAfterImageError: io.retryImage,
  }));
});

it("shows three sales worth 90 separately from points, with an authorized image and a missing-image fallback", async () => {
  io.rpc.mockResolvedValue({ data: [rose, heart], error: null });
  mount();
  await screen.findByText("Rose");
  expect(io.rpc).toHaveBeenCalledWith("get_operator_gift_sales", {
    _operator_id: "seller",
  });
  const panel = within(screen.getByRole("region", { name: "מתנות שהתקבלו" }));
  expect(panel.getByText("3 מתנות")).toBeVisible();
  expect(panel.getByText("90 קרדיטים")).toBeVisible();
  const row = within(panel.getByRole("row", { name: /Rose/ }));
  expect(row.getByText("2")).toBeVisible();
  expect(row.getByText("50")).toBeVisible();
  expect(io.media).toHaveBeenCalledWith("reward_sticker", rose.gift_id);
  const image = row.getByAltText("Rose");
  expect(image).toHaveAttribute("src", "/synthetic.webp");
  fireEvent.error(image);
  expect(io.retryImage).toHaveBeenCalledOnce();
  expect(panel.getByLabelText("אין תמונה")).toBeVisible();
  expect(panel.getByText("לקוחות משלמים")).toBeVisible();
  expect(row.getByText("Buyer A")).toBeVisible();
  expect(screen.getByText("11")).toBeVisible();
});

it("uses lifetime Gift allocations, not the performance month filter", async () => {
  io.rpc.mockResolvedValueOnce({ data: [], error: null });
  mount();
  expect(await screen.findByText("טרם התקבלו מתנות.")).toBeVisible();
  expect(screen.queryByRole("combobox", { name: "חודש מכירות" })).not.toBeInTheDocument();
  expect(io.rpc).toHaveBeenCalledWith("get_operator_gift_sales", { _operator_id: "seller" });
});

it("shows authorized display names to each role without leaking the previous report or extra fields", async () => {
  const response = {
    ...rose,
    customer_names: ["Buyer A"],
    email: "private@example.invalid",
  };
  io.rpc
    .mockResolvedValueOnce({ data: [response], error: null })
    .mockResolvedValueOnce({ data: [{ ...response, customer_names: ["Buyer C"] }], error: null });
  const { client, changeViewer } = mount("admin");
  expect(await screen.findByText("Buyer A")).toBeVisible();
  expect(io.media).toHaveBeenCalledWith("admin_sticker_preview", rose.gift_id);
  const cached = client.getQueryData([
    "admin-operator-performance",
    "viewer",
    "seller",
    "gift-sales",
    "lifetime",
  ]);
  expect(cached).toMatchObject({ rows: [{ customer_names: ["Buyer A"] }] });
  expect(JSON.stringify(cached)).not.toContain("private@example.invalid");
  changeViewer("operator", "other");
  expect(screen.queryByText("Buyer A")).not.toBeInTheDocument();
  expect(await screen.findByText("Rose")).toBeVisible();
  expect(screen.queryByText("Buyer A")).not.toBeInTheDocument();
  const workerCache = client.getQueryData([
    "operator-performance",
    "seller",
    "other",
    "gift-sales",
    "lifetime",
  ]);
  expect(workerCache).toMatchObject({ rows: [{ gift_name: "Rose" }] });
  expect(JSON.stringify(workerCache)).not.toContain("Buyer A");
  expect(screen.getByText("Buyer C")).toBeVisible();
  expect(JSON.stringify(workerCache)).not.toContain("private@example.invalid");
  await waitFor(() =>
    expect(client.getQueriesData({ queryKey: ["admin-operator-performance"] })).toHaveLength(0),
  );
});

it("hides stale names on denied refresh and retries without hiding point metrics", async () => {
  io.rpc
    .mockResolvedValueOnce({ data: [{ ...heart, customer_names: ["Buyer B"] }], error: null })
    .mockResolvedValueOnce({ data: null, error: { message: "denied" } })
    .mockResolvedValueOnce({ data: [{ ...heart, customer_names: [] }], error: null });
  mount("admin");
  await screen.findByText("Buyer B");
  fireEvent.click(screen.getByRole("button", { name: "רענון מתנות שהתקבלו" }));
  expect(await screen.findByText("טעינת מכירות המתנות נכשלה.")).toBeVisible();
  expect(screen.queryByText("Buyer B")).not.toBeInTheDocument();
  expect(screen.getByText("נקודות זמינות")).toBeVisible();
  fireEvent.click(screen.getByRole("button", { name: "רענון מתנות שהתקבלו" }));
  expect(await screen.findByText("Heart")).toBeVisible();
  expect(screen.queryByText("Buyer B")).not.toBeInTheDocument();
});
