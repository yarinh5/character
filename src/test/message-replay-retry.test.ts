import { afterEach, expect, it, vi } from "vitest";
import {
  createChatReplay,
  latestDisplayedMessageId,
  MESSAGE_PAGE_SIZE,
} from "@/lib/messagePagination";

afterEach(() => vi.useRealTimers());

it("uses the highest displayed insertion sequence for a backdated read marker", () => {
  expect(
    latestDisplayedMessageId([
      { id: "new", created_at: "2026-01-01T00:00:00Z", handling_sequence: 2 },
      { id: "old", created_at: "2026-01-02T00:00:00Z", handling_sequence: 1 },
    ]),
  ).toBe("new");
});

it("continues from the last confirmed sequence when a later page fails once", async () => {
  vi.useFakeTimers();
  const replay = createChatReplay();
  replay.seed([{ handling_sequence: 0 }]);
  const pages = [
    Array.from({ length: MESSAGE_PAGE_SIZE }, (_, index) => ({ handling_sequence: index + 1 })),
    [{ handling_sequence: MESSAGE_PAGE_SIZE + 1 }],
  ];
  const read = vi.fn(async (after: number) => {
    if (after === MESSAGE_PAGE_SIZE && read.mock.calls.length === 2) throw new Error("temporary");
    return pages[after === 0 ? 0 : 1];
  });
  const merged: number[] = [];
  const synchronize = replay.connect(
    read,
    (rows) => merged.push(...rows.map((row) => row.handling_sequence)),
    () => false,
    () => {},
  );

  synchronize();
  await vi.waitFor(() => expect(read).toHaveBeenCalledTimes(2));
  await vi.advanceTimersByTimeAsync(1000);

  expect(read.mock.calls.map(([after]) => after)).toEqual([0, 50, 50]);
  expect(merged).toHaveLength(51);
  expect(new Set(merged).size).toBe(51);
});
