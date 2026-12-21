import {
  AlphaOption,
  ImageMagick,
  type IMagickImage,
  MagickColors,
  MagickFormat,
} from "npm:@imagemagick/magick-wasm@0.0.30";
import { copyEncodedWebp, encodeGiftPreview } from "./gift-preview.ts";

export function writeCharacterWebp(image: IMagickImage) {
  return image.write(MagickFormat.WebP, copyEncodedWebp);
}

export function createGiftPreview(bytes: Uint8Array) {
  return ImageMagick.read(bytes, (image) =>
    encodeGiftPreview(image, () => {
      // Only the reduced teaser needs a simple VP8 frame. Alpha would produce VP8X.
      if (image.hasAlpha) {
        image.backgroundColor = MagickColors.White;
        image.alpha(AlphaOption.Remove);
      }
      return writeCharacterWebp(image);
    }),
  );
}
