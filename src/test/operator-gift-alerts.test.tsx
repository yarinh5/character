import { act, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { createGiftAlerts } from "@/components/operator/giftAlerts";
import { Toaster } from "@/components/ui/sonner";

const io = vi.hoisted(() => ({ rpc: vi.fn(), media: vi.fn(), read: vi.fn(), current: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc: io.rpc } }));
vi.mock("@/hooks/useMediaViewUrl", () => ({ useMediaViewUrl: io.media }));
const gift = {
  id: "00000000-0000-4000-8000-000000000001",
  gift_id: "00000000-0000-4000-8000-000000000041",
  gift_name: "ורד",
  customer_name: "שולח לדוגמה",
  points: 2.5,
};
const stamp = "2026-12-17T10:00:00.499127+00:00";
const other = { ...gift, id: "00000000-0000-4000-8000-000000000002", customer_name: null };
const feeds: ReturnType<typeof createGiftAlerts>[] = [];

function start(operator = "worker") {
  const feed = createGiftAlerts(operator);
  feeds.push(feed);
  return feed;
}

async function tick(ms: number) {
  await act(async () => vi.advanceTimersByTimeAsync(ms));
}

async function loaded() {
  const image = screen.getByAltText(gift.gift_name);
  await act(async () => fireEvent.load(image));
  expect(image).toBeVisible();
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.resetAllMocks();
  localStorage.clear();
  render(<Toaster position="top-center" richColors closeButton />);
  io.media.mockReturnValue({ status: "ready", url: "/rose.webp" });
  io.current.mockResolvedValue({ data: true, error: null });
  io.read.mockResolvedValue({ data: [gift], error: null });
  io.rpc.mockImplementation((name: string, args: unknown) => {
    if (name === "operator_work_window_current") return io.current();
    if (name === "get_my_gift_alerts") return io.read(args);
    throw new Error("Unexpected RPC: " + name);
  });
});
afterEach(async () => {
  await act(async () => feeds.splice(0).forEach((feed) => feed.close()));
  vi.clearAllTimers();
  vi.useRealTimers();
});

it("shows the exact amount, icon and buyer once for five seconds regardless of current chat", async () => {
  const feed = start();
  await act(async () => {
    await feed.walletUpdated(stamp);
    await feed.walletUpdated(stamp);
  });
  expect(io.rpc).toHaveBeenCalledWith("get_my_gift_alerts", { _wallet_update: stamp });
  await tick(250);
  await loaded();
  expect(screen.getAllByRole("status")).toHaveLength(1);
  expect(screen.getByText("שולח לדוגמה")).toBeVisible();
  expect(screen.getByText(/2\.5/)).toBeVisible();
  expect(screen.getByRole("img", { name: "ורד" })).toHaveAttribute("src", "/rose.webp");
  expect(io.media).toHaveBeenCalledWith("reward_sticker", gift.gift_id);
  await tick(4999);
  expect(screen.getByText(gift.customer_name)).toBeVisible();
  await tick(1);
  expect(screen.queryByRole("status")).toBeNull();
  await tick(5000);
  expect(screen.queryByRole("status")).toBeNull();
});
it("groups overlapping wallet refreshes without dropping distinct gifts and clears on loss of access", async () => {
  const feed = start();
  io.read.mockResolvedValue({ data: [gift, other], error: null });
  await act(async () => {
    await Promise.all([feed.walletUpdated(stamp), feed.walletUpdated(stamp)]);
  });
  await loaded();
  expect(screen.getByText(gift.customer_name)).toBeVisible();
  expect(screen.queryByText("לקוח")).toBeNull();
  await tick(5000);
  await loaded();
  expect(screen.queryByText(gift.customer_name)).toBeNull();
  expect(screen.getByText("לקוח")).toBeVisible();
  await act(async () => feed.close());
  expect(screen.queryByRole("status")).toBeNull();
  await tick(10000);
  expect(screen.queryByRole("status")).toBeNull();
});
it("drops stale responses after switching users and does not expose failed requests", async () => {
  const feed = start();
  io.read
    .mockResolvedValueOnce({ data: [gift], error: { message: "denied" } })
    .mockResolvedValueOnce({ data: [gift], error: null });
  await feed.walletUpdated(stamp);
  const pending = feed.walletUpdated(stamp);
  feed.close();
  await pending;
  await tick(5000);
  expect(io.media).not.toHaveBeenCalled();
  expect(screen.queryByText(gift.customer_name)).toBeNull();
});

it("gives every receipt its own five readable seconds, including bursts beyond three", async () => {
  const feed = start();
  const burst = [1, 2, 3, 4].map((n) => ({
    ...gift,
    id: gift.id.slice(0, -1) + n,
    customer_name: "Buyer " + n,
    points: n / 2,
  }));
  io.read.mockResolvedValueOnce({ data: burst.slice(0, 1), error: null });
  await act(async () => feed.walletUpdated(stamp));
  await tick(1);
  await loaded();
  await tick(999);
  io.read.mockResolvedValue({ data: burst, error: null });
  await act(async () => feed.walletUpdated(stamp));
  await tick(1);
  for (const [index, item] of burst.entries()) {
    if (index !== 0) await loaded();
    expect(screen.getAllByRole("status")).toHaveLength(1);
    expect(screen.getByText(item.customer_name)).toBeVisible();
    expect(screen.getByRole("status")).toHaveTextContent(
      item.points === 1 ? "נקודה אחת" : String(item.points),
    );
    await tick(index === 0 ? 3999 : 4999);
    expect(screen.getByText(item.customer_name)).toBeVisible();
    await tick(1);
    expect(screen.queryByText(item.customer_name)).toBeNull();
  }
  expect(screen.queryByRole("status")).toBeNull();
});

it("recovers a missed wallet event at join and does not replay completed notices on rejoin", async () => {
  const feed = start();
  await act(async () => feed.joined());
  expect(Date.parse(io.read.mock.calls[0][0]._wallet_update)).toBeLessThan(Date.parse(stamp));
  await loaded();
  await tick(5000);
  await act(async () => feed.joined());
  expect(screen.queryByRole("status")).toBeNull();
});

it("retries a brief failure even when no further wallet update arrives", async () => {
  const feed = start();
  io.read
    .mockRejectedValueOnce(new Error("offline"))
    .mockResolvedValueOnce({ data: null, error: { code: "", message: "transport" } });
  await act(async () => feed.walletUpdated(stamp));
  expect(screen.queryByRole("status")).toBeNull();
  await tick(4000);
  await loaded();
  expect(screen.getByText(gift.customer_name)).toBeVisible();
  expect(io.read).toHaveBeenCalledTimes(3);
});

it("a newer wallet event cannot advance past a failed read", async () => {
  const feed = start();
  io.read
    .mockResolvedValueOnce({ data: null, error: { message: "transport" } })
    .mockImplementation(({ _wallet_update }) => ({
      data: Date.parse(_wallet_update) <= Date.parse(stamp) ? [gift, other] : [other],
      error: null,
    }));
  await act(async () => {
    await feed.walletUpdated(stamp);
    await feed.walletUpdated("2026-12-17T10:00:01.123456Z");
  });
  await tick(1500);
  await loaded();
  expect(screen.getByText(gift.customer_name)).toBeVisible();
  await tick(5000);
  await loaded();
  expect(screen.getByText("לקוח")).toBeVisible();
});

it("a replacement recovers the unfinished receipt and queue, not the completed receipt", async () => {
  const previous = start();
  const third = { ...gift, id: gift.id.slice(0, -1) + "3", customer_name: "Third" };
  io.read.mockResolvedValue({ data: [gift, other, third], error: null });
  await act(async () => previous.walletUpdated(stamp));
  await loaded();
  await tick(5000);
  await loaded();
  await tick(1000);
  await act(async () => previous.close());
  expect(screen.queryByRole("status")).toBeNull();
  expect(JSON.stringify(localStorage)).not.toContain(gift.customer_name);
  const replacement = start();
  await act(async () => replacement.joined());
  await loaded();
  expect(screen.getByText("לקוח")).toBeVisible();
  await tick(5000);
  await loaded();
  expect(screen.getByText("Third")).toBeVisible();
  await tick(5000);
  expect(screen.queryByRole("status")).toBeNull();
});

it("does not expose a queued buyer when the window has lost ownership", async () => {
  const feed = start();
  io.read.mockResolvedValue({ data: [gift, other], error: null });
  await act(async () => feed.walletUpdated(stamp));
  await loaded();
  io.current.mockResolvedValue({ data: false, error: null });
  await tick(5000);
  expect(screen.queryByAltText(gift.gift_name)).toBeNull();
  await tick(10000);
  expect(screen.queryByRole("status")).toBeNull();
});

it("clears a live notice immediately on denied refresh and never retries the denial", async () => {
  const feed = start();
  await act(async () => feed.walletUpdated(stamp));
  await loaded();
  io.read.mockResolvedValue({
    data: [other],
    error: { code: "42501", message: "operator_work_window_required" },
  });
  await act(async () => feed.walletUpdated(stamp));
  expect(screen.queryByRole("status")).toBeNull();
  await tick(10000);
  expect(io.read).toHaveBeenCalledTimes(2);
});

it("does not reveal the buyer if ownership changes while the icon loads", async () => {
  const previous = start();
  await act(async () => previous.walletUpdated(stamp));
  const image = screen.getByAltText(gift.gift_name);
  expect(image).not.toBeVisible();
  io.current.mockResolvedValue({ data: false, error: null });
  await act(async () => fireEvent.load(image));
  expect(screen.queryByText(gift.customer_name)).toBeNull();
  expect(screen.queryByRole("status")).toBeNull();
  io.current.mockResolvedValue({ data: true, error: null });
  await act(async () => start().joined());
  await loaded();
  expect(screen.getByText(gift.customer_name)).toBeVisible();
});

it("does not count time in a hidden tab or display stale queue data on return", async () => {
  const feed = start();
  await act(async () => feed.walletUpdated(stamp));
  await loaded();
  await tick(1000);
  const hidden = vi.spyOn(document, "hidden", "get").mockReturnValue(true);
  await act(async () => document.dispatchEvent(new Event("visibilitychange")));
  await tick(6000);
  expect(screen.queryByText(gift.customer_name)).toBeNull();
  hidden.mockReturnValue(false);
  await act(async () => document.dispatchEvent(new Event("visibilitychange")));
  await loaded();
  await tick(4999);
  expect(screen.getByText(gift.customer_name)).toBeVisible();
  await tick(1);
  expect(screen.queryByRole("status")).toBeNull();
});
