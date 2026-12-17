export function copyEncodedWebp(bytes: Uint8Array): Uint8Array {
  // The WASM encoder owns this view only until its write callback returns.
  return Uint8Array.from(bytes);
}

type PreviewImage = {
  readonly width: number;
  readonly height: number;
  strip(): void;
  resize(width: number, height: number): void;
};

export function encodeGiftPreview(image: PreviewImage, writeWebp: () => Uint8Array): string | null {
  // Never enlarge a tiny original into its own teaser.
  if (image.width < 128 || image.height < 128) return null;
  image.strip();
  image.resize(8, 8);
  if (image.width < 1 || image.width > 8 || image.height < 1 || image.height > 8) return null;

  const bytes = writeWebp();
  if (bytes.length < 30 || bytes.length > 512) return null;
  // Accept only a single simple WebP keyframe. Extended chunks can carry
  // metadata, animation or a second image. Check the encoded dimensions too.
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const frameLength = view.getUint32(16, true);
  if (
    String.fromCharCode(...bytes.subarray(0, 4)) !== "RIFF" ||
    view.getUint32(4, true) !== bytes.length - 8 ||
    String.fromCharCode(...bytes.subarray(8, 16)) !== "WEBPVP8 " ||
    frameLength + (frameLength % 2) !== bytes.length - 20 ||
    (bytes[20] & 1) !== 0 ||
    bytes[23] !== 0x9d ||
    bytes[24] !== 0x01 ||
    bytes[25] !== 0x2a
  ) {
    return null;
  }
  const width = view.getUint16(26, true);
  const height = view.getUint16(28, true);
  if (width < 1 || width > 8 || height < 1 || height > 8) return null;
  return btoa(String.fromCharCode(...bytes));
}
