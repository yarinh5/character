import {
  ImageMagick,
  initializeImageMagick,
  MagickColors,
  MagickFormat,
} from "npm:@imagemagick/magick-wasm@0.0.30";
import { copyEncodedWebp } from "./gift-preview.ts";
import { createGiftPreview, writeCharacterWebp } from "./webp.ts";

const wasm = new URL("magick.wasm", import.meta.resolve("npm:@imagemagick/magick-wasm@0.0.30"));
await initializeImageMagick(await Deno.readFile(wasm));

for (const transparent of [false, true]) {
  Deno.test(`character PNG to WebP and simple 8px gift teaser (alpha=${transparent})`, () => {
    const color = transparent ? MagickColors.Transparent : MagickColors.Black;
    const png = ImageMagick.read(color, 320, 320, (image) =>
      image.write(MagickFormat.Png, copyEncodedWebp),
    );
    const preview = ImageMagick.read(png, writeCharacterWebp);
    if (String.fromCharCode(...preview.subarray(8, 12)) !== "WEBP") {
      throw new Error("The stored preview must be WebP, not the source format");
    }
    const teaser = createGiftPreview(preview);
    if (!teaser) throw new Error("Eligible image lost its gift teaser");
    const frame = Uint8Array.from(atob(teaser), (ch) => ch.charCodeAt(0));
    if (String.fromCharCode(...frame.subarray(8, 16)) !== "WEBPVP8 " || frame.length > 512) {
      throw new Error("Only a bounded simple VP8 frame is permitted");
    }
    ImageMagick.read(frame, (image) => {
      if (image.width !== 8 || image.height !== 8 || image.hasAlpha) {
        throw new Error("Invalid teaser dimensions or alpha");
      }
    });
    ImageMagick.read(preview, (image) => {
      if (image.width !== 320 || image.height !== 320 || image.hasAlpha !== transparent) {
        throw new Error("Teaser generation modified the regular preview");
      }
    });
  });
}
