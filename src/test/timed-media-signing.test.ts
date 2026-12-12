import { describe, expect, it, vi } from "vitest";
import { signTimedMedia } from "../../supabase/functions/_shared/timed-media-signing";

function storageUrl(exp: number): string {
  const payload = Buffer.from(JSON.stringify({ exp })).toString("base64url");
  return `http://localhost/storage/v1/object/sign/media/image.webp?token=header.${payload}.signature`;
}

describe("timed media signing", () => {
  it("recalculates once if Storage crosses a whole-second boundary", async () => {
    let time = 1_980;
    const sign = vi.fn(async (ttl: number) => {
      time += 21;
      return storageUrl(Math.floor(time / 1000) + ttl);
    });
    expect(await signTimedMedia(60_990, 60, sign, () => time)).toEqual({
      url: storageUrl(60),
      expires_at: new Date(60_000).toISOString(),
    });
    expect(sign.mock.calls).toEqual([[59], [58]]);
  });

  it("never returns a token that still exceeds the deadline", async () => {
    const sign = vi.fn(async () => storageUrl(71));
    expect(await signTimedMedia(60_990, 60, sign, () => 1_980)).toBeNull();
    expect(sign).toHaveBeenCalledTimes(2);
  });

  it("refuses invalid claims and windows too short for a signed second", async () => {
    const sign = vi.fn(async () => "http://localhost/invalid");
    expect(await signTimedMedia(10_500, 60, sign, () => 9_501)).toBeNull();
    expect(sign).not.toHaveBeenCalled();
    expect(await signTimedMedia(11_000, 60, sign, () => 9_500)).toBeNull();
    expect(sign).toHaveBeenCalledTimes(1);
  });
});
