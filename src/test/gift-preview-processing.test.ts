import { describe, expect, it, vi } from "vitest";
import {
  copyEncodedWebp,
  encodeGiftPreview,
} from "../../supabase/functions/process-character-media/gift-preview";

const tiny = "UklGRjYAAABXRUJQVlA4ICoAAABwAQCdASoBAAEAAUAmJaACdAFAAAD+7U3CMNGv/20P//bQ//9tD/pQAAA=";
const webp = Uint8Array.from(atob(tiny), (c) => c.charCodeAt(0));

function syntheticImage() {
  return {
    width: 800,
    height: 600,
    metadata: true,
    strip() {
      this.metadata = false;
    },
    resize(width: number, height: number) {
      this.width = width;
      this.height = height;
    },
  };
}

describe("gift preview generation", () => {
  it("retains both encoded frames after ImageMagick reuses its write buffer", () => {
    const heap = new Uint8Array(1024);
    const frame = heap.subarray(128, 128 + webp.length);
    const write = () => {
      frame.set(webp);
      const result = copyEncodedWebp(frame);
      heap.fill(0);
      return result;
    };
    const first = write();
    expect(encodeGiftPreview(syntheticImage(), write)).toBe(tiny);
    expect(first).toEqual(webp);
    expect(first.buffer.byteLength).toBe(webp.length);
  });

  it("only encodes stripped pixels after a substantial irreversible reduction", () => {
    const image = syntheticImage();
    const result = encodeGiftPreview(image, () => {
      expect(image.metadata).toBe(false);
      expect(image.width).toBeLessThanOrEqual(8);
      expect(image.height).toBeLessThanOrEqual(8);
      return webp;
    });
    expect(result).toBe(tiny);
  });

  it("does not encode small originals or an unsuccessful resize", () => {
    const encode = vi.fn(() => webp);
    expect(encodeGiftPreview({ ...syntheticImage(), width: 8 }, encode)).toBeNull();
    expect(encodeGiftPreview({ ...syntheticImage(), resize: () => {} }, encode)).toBeNull();
    expect(encode).not.toHaveBeenCalled();
  });

  it("rejects oversized or non-WebP output", () => {
    const oversized = new Uint8Array(1024);
    oversized.set(webp);
    expect(encodeGiftPreview(syntheticImage(), () => oversized)).toBeNull();
    expect(encodeGiftPreview(syntheticImage(), () => new Uint8Array(50))).toBeNull();
  });

  it("rejects a clear frame, extended metadata or trailing bytes even after a reported resize", () => {
    const clear = webp.slice();
    new DataView(clear.buffer).setUint16(26, 320, true);
    const extended = webp.slice();
    extended[15] = "X".charCodeAt(0);
    const trailing = new Uint8Array(webp.length + 16);
    trailing.set(webp);
    new DataView(trailing.buffer).setUint32(4, trailing.length - 8, true);
    for (const bytes of [clear, extended, trailing]) {
      expect(encodeGiftPreview(syntheticImage(), () => bytes)).toBeNull();
    }
  });
});
