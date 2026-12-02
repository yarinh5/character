import { beforeEach, expect, it, vi } from "vitest";

const rpc = vi.hoisted(() => vi.fn());
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc } }));
import { fetchUnreadCounts } from "@/lib/readStates";

beforeEach(() => rpc.mockReset());

it("propagates an unread-count failure instead of displaying zero", async () => {
  rpc.mockResolvedValue({ data: null, error: { message: "counter_unavailable" } });
  const logger = vi.spyOn(console, "error").mockImplementation(() => undefined);
  await expect(fetchUnreadCounts(["conversation-a"])).rejects.toMatchObject({
    message: "counter_unavailable",
  });
  logger.mockRestore();
});
