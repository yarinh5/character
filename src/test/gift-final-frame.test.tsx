import { renderHook, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { useMediaViewUrl } from "@/hooks/useMediaViewUrl";
import { finalGiftFrame } from "../../supabase/functions/_shared/timed-media-signing";

const invoke = vi.hoisted(() => vi.fn());
vi.mock("@/integrations/supabase/client", () => ({ supabase: { functions: { invoke } } }));

afterEach(() => {
  vi.unstubAllGlobals();
  vi.resetAllMocks();
});

describe("last second of an authorized Gift", () => {
  const frame = new Blob(["preview"], { type: "image/webp" });
  it("can deliver the derivative in the last fraction without issuing a URL", async () => {
    const load = vi.fn(async () => frame);
    const authorize = vi.fn(async () => true);
    expect(await finalGiftFrame(60_000, load, authorize, () => 59_001)).toBe(frame);
    expect(load).toHaveBeenCalledTimes(1);
    expect(authorize).toHaveBeenCalledTimes(1);
  });

  it.each([60_000, 61_000, Number.NaN])(
    "does not fetch at/after the deadline or invalid time %s",
    async (t) => {
      const load = vi.fn(async () => frame);
      expect(
        await finalGiftFrame(
          60_000,
          load,
          async () => true,
          () => t,
        ),
      ).toBeNull();
      expect(load).not.toHaveBeenCalled();
    },
  );

  it("rechecks both the account and the original deadline after loading", async () => {
    let t = 59_100;
    expect(
      await finalGiftFrame(
        60_000,
        async () => frame,
        async () => false,
        () => t,
      ),
    ).toBeNull();
    expect(
      await finalGiftFrame(
        60_000,
        async () => frame,
        async () => {
          t = 60_000;
          return true;
        },
        () => t,
      ),
    ).toBeNull();
    expect(
      await finalGiftFrame(
        60_000,
        async () => null,
        async () => true,
        () => 59_500,
      ),
    ).toBeNull();
  });

  it("disposes of the object URL when the viewer closes or loses access", async () => {
    const revokeObjectURL = vi.fn();
    vi.stubGlobal(
      "URL",
      class extends URL {
        static createObjectURL = vi.fn(() => "blob:local-derivative");
        static revokeObjectURL = revokeObjectURL;
      },
    );
    invoke.mockResolvedValue({ data: frame, error: null });
    const view = renderHook(
      (enabled) => useMediaViewUrl("message_attachment", "attachment", undefined, enabled),
      { initialProps: true },
    );
    await waitFor(() => expect(view.result.current.url).toBe("blob:local-derivative"));
    view.rerender(false);
    expect(revokeObjectURL).toHaveBeenCalledWith("blob:local-derivative");
    expect(view.result.current.url).toBeNull();
    view.unmount();
  });
});
