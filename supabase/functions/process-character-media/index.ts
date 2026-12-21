import { browserWriteHeaders } from "../_shared/browser-post.ts";
import { copyEncodedWebp, encodeGiftPreview } from "./gift-preview.ts";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import {
  ImageMagick,
  initializeImageMagick,
  MagickFormat,
} from "npm:@imagemagick/magick-wasm@0.0.30";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const MAX_SOURCE_BYTES = 5 * 1024 * 1024;
const MAX_SOURCE_PIXELS = 20_000_000;
const MAX_PREVIEW_EDGE = 1600;
const MAX_LOCKED_TEASER_EDGE = 640;
const LOCKED_TEASER_SAMPLE_EDGE = 48;

type ProcessMode = "standard" | "locked";
type ProcessRequest = { asset_id?: unknown; mode?: unknown };

let imageMagickReady: Promise<void> | null = null;

function initializeImageProcessor() {
  imageMagickReady ??= (async () => {
    const wasmBytes = await Deno.readFile(
      new URL("magick.wasm", import.meta.resolve("npm:@imagemagick/magick-wasm@0.0.30")),
    );
    await initializeImageMagick(wasmBytes);
  })();
  return imageMagickReady;
}

function response(status: number, body: Record<string, unknown>, headers: Headers) {
  return new Response(JSON.stringify(body), { status, headers });
}

function detectImageMime(bytes: Uint8Array) {
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff)
    return "image/jpeg";
  if (
    bytes.length >= 8 &&
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47 &&
    bytes[4] === 0x0d &&
    bytes[5] === 0x0a &&
    bytes[6] === 0x1a &&
    bytes[7] === 0x0a
  ) {
    return "image/png";
  }
  if (
    bytes.length >= 12 &&
    String.fromCharCode(...bytes.slice(0, 4)) === "RIFF" &&
    String.fromCharCode(...bytes.slice(8, 12)) === "WEBP"
  ) {
    return "image/webp";
  }
  return null;
}

async function sha256(bytes: Uint8Array) {
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function processingErrorCode(error: unknown) {
  if (error instanceof Error) {
    if (/source_too_large/.test(error.message)) return "source_too_large";
    if (/source_dimensions_invalid/.test(error.message)) return "source_dimensions_invalid";
    if (/source_mime_invalid/.test(error.message)) return "source_mime_invalid";
  }
  return "preview_generation_failed";
}

function renderImage(
  sourceBytes: Uint8Array,
  mode: "preview" | "locked_teaser" | "locked_delivery",
) {
  return ImageMagick.read(sourceBytes, (image) => {
    const width = image.width;
    const height = image.height;
    if (width <= 0 || height <= 0 || width * height > MAX_SOURCE_PIXELS) {
      throw new Error("source_dimensions_invalid");
    }

    image.strip();
    if (mode === "locked_teaser") {
      image.resize(LOCKED_TEASER_SAMPLE_EDGE, LOCKED_TEASER_SAMPLE_EDGE);
      image.resize(MAX_LOCKED_TEASER_EDGE, MAX_LOCKED_TEASER_EDGE);
    } else if (width > MAX_PREVIEW_EDGE || height > MAX_PREVIEW_EDGE) {
      image.resize(MAX_PREVIEW_EDGE, MAX_PREVIEW_EDGE);
    }

    return {
      width,
      height,
      bytes: image.write(MagickFormat.Webp, copyEncodedWebp),
    };
  });
}

function parseMode(value: unknown): ProcessMode | null {
  if (value === undefined || value === "standard") return "standard";
  return value === "locked" ? "locked" : null;
}

Deno.serve(async (request) => {
  const headers = browserWriteHeaders(
    request,
    Deno.env.get("AUTH_REDIRECT_ALLOWED_ORIGINS"),
    "Authorization, Origin",
  );
  if (headers instanceof Response) return headers;
  if (request.method !== "POST")
    return response(404, { code: "media_processing_not_available" }, headers);

  const authorization = request.headers.get("Authorization");
  if (!authorization) return response(401, { code: "unauthorized" }, headers);

  let body: ProcessRequest;
  try {
    body = await request.json();
  } catch {
    return response(400, { code: "invalid_request" }, headers);
  }
  const mode = parseMode(body.mode);
  if (typeof body.asset_id !== "string" || !UUID_PATTERN.test(body.asset_id) || !mode) {
    return response(400, { code: "invalid_request" }, headers);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publishableKey =
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey =
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY");
  if (!supabaseUrl || !publishableKey || !serviceRoleKey) {
    console.error("process_character_media_configuration_missing");
    return response(404, { code: "media_processing_not_available" }, headers);
  }

  const caller = createClient(supabaseUrl, publishableKey, {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: userError } = await caller.auth.getUser();
  if (userError || !userData.user) return response(401, { code: "unauthorized" }, headers);

  const trusted = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  let uploadedPaths: string[] = [];
  let activePaths: {
    sourcePath: string;
    previewPath?: string;
    teaserPath?: string;
    deliveryPath?: string;
    contentType: string;
  } | null = null;
  try {
    if (mode === "standard") {
      const { data: beginRows, error: beginError } = await trusted.rpc(
        "begin_character_media_processing_for_server",
        {
          _actor_user_id: userData.user.id,
          _asset_id: body.asset_id,
        },
      );
      const begin = Array.isArray(beginRows) ? beginRows[0] : null;
      if (beginError) {
        const code = beginError.message.includes("media_processing_in_progress")
          ? "media_processing_in_progress"
          : "media_processing_not_available";
        return response(code === "media_processing_in_progress" ? 409 : 404, { code }, headers);
      }
      if (!begin || typeof begin.asset_id !== "string")
        return response(404, { code: "media_processing_not_available" }, headers);
      if (begin.already_ready === true) {
        return response(
          200,
          { asset_id: begin.asset_id, ingest_status: "ready", already_ready: true },
          headers,
        );
      }
      if (
        typeof begin.source_path !== "string" ||
        typeof begin.preview_path !== "string" ||
        typeof begin.content_type !== "string"
      ) {
        return response(404, { code: "media_processing_not_available" }, headers);
      }
      activePaths = {
        sourcePath: begin.source_path,
        previewPath: begin.preview_path,
        contentType: begin.content_type,
      };
    } else {
      const { data: beginRows, error: beginError } = await trusted.rpc(
        "begin_locked_media_derivative_processing_for_server",
        {
          _actor_user_id: userData.user.id,
          _asset_id: body.asset_id,
        },
      );
      const begin = Array.isArray(beginRows) ? beginRows[0] : null;
      if (beginError) {
        const code = beginError.message.includes("locked_derivative_processing_in_progress")
          ? "locked_derivative_processing_in_progress"
          : "locked_derivative_processing_not_available";
        return response(code.endsWith("_in_progress") ? 409 : 404, { code }, headers);
      }
      if (!begin || typeof begin.asset_id !== "string")
        return response(404, { code: "locked_derivative_processing_not_available" }, headers);
      if (begin.already_ready === true) {
        return response(
          200,
          { asset_id: begin.asset_id, locked_derivative_status: "ready", already_ready: true },
          headers,
        );
      }
      if (
        typeof begin.source_path !== "string" ||
        typeof begin.locked_teaser_path !== "string" ||
        typeof begin.locked_delivery_path !== "string" ||
        typeof begin.content_type !== "string"
      ) {
        return response(404, { code: "locked_derivative_processing_not_available" }, headers);
      }
      activePaths = {
        sourcePath: begin.source_path,
        teaserPath: begin.locked_teaser_path,
        deliveryPath: begin.locked_delivery_path,
        contentType: begin.content_type,
      };
    }

    const { data: sourceBlob, error: downloadError } = await trusted.storage
      .from("character-media")
      .download(activePaths.sourcePath);
    if (downloadError || !sourceBlob) throw new Error("source_mime_invalid");
    if (sourceBlob.size <= 0 || sourceBlob.size > MAX_SOURCE_BYTES)
      throw new Error("source_too_large");

    const sourceBytes = new Uint8Array(await sourceBlob.arrayBuffer());
    if (detectImageMime(sourceBytes) !== activePaths.contentType)
      throw new Error("source_mime_invalid");
    await initializeImageProcessor();

    if (mode === "standard" && activePaths.previewPath) {
      const processed = renderImage(sourceBytes, "preview");
      const { error: uploadError } = await trusted.storage
        .from("character-media")
        .upload(activePaths.previewPath, processed.bytes, {
          contentType: "image/webp",
          cacheControl: "0",
          upsert: true,
        });
      if (uploadError) throw new Error("preview_upload_failed");
      uploadedPaths = [activePaths.previewPath];

      const sourceHash = await sha256(sourceBytes);
      const { data: finalized, error: finalizeError } = await trusted.rpc(
        "finalize_character_media_ingest_for_server",
        {
          _actor_user_id: userData.user.id,
          _asset_id: body.asset_id,
          _byte_size: sourceBytes.byteLength,
          _width: processed.width,
          _height: processed.height,
          _sha256: sourceHash,
        },
      );
      if (finalizeError) throw new Error("finalize_failed");
      const result = (finalized ?? {}) as {
        asset_id?: string;
        ingest_status?: string;
        already_ready?: boolean;
      };
      // A missing teaser must never roll back a finalized asset or expose its clear preview.
      if (result.ingest_status === "ready" && !result.already_ready) {
        try {
          const teaser = ImageMagick.read(processed.bytes, (image) =>
            encodeGiftPreview(image, () => image.write(MagickFormat.Webp, copyEncodedWebp)),
          );
          if (teaser) {
            const { error } = await trusted.rpc("store_gift_preview_for_server", {
              _actor_user_id: userData.user.id,
              _asset_id: body.asset_id,
              _sha256: sourceHash,
              _preview_webp_base64: teaser,
            });
            if (error) console.warn("gift_preview_store_failed");
          }
        } catch {
          console.warn("gift_preview_not_available");
        }
      }
      return response(
        200,
        {
          asset_id: result.asset_id ?? body.asset_id,
          ingest_status: result.ingest_status ?? "ready",
          already_ready: result.already_ready === true,
        },
        headers,
      );
    }

    if (mode === "locked" && activePaths.teaserPath && activePaths.deliveryPath) {
      const teaser = renderImage(sourceBytes, "locked_teaser");
      const delivery = renderImage(sourceBytes, "locked_delivery");
      const teaserUpload = await trusted.storage
        .from("character-media")
        .upload(activePaths.teaserPath, teaser.bytes, {
          contentType: "image/webp",
          cacheControl: "0",
          upsert: true,
        });
      if (teaserUpload.error) throw new Error("locked_teaser_upload_failed");
      uploadedPaths = [activePaths.teaserPath];

      const deliveryUpload = await trusted.storage
        .from("character-media")
        .upload(activePaths.deliveryPath, delivery.bytes, {
          contentType: "image/webp",
          cacheControl: "0",
          upsert: true,
        });
      if (deliveryUpload.error) throw new Error("locked_delivery_upload_failed");
      uploadedPaths = [activePaths.teaserPath, activePaths.deliveryPath];

      const { data: finalized, error: finalizeError } = await trusted.rpc(
        "finalize_locked_media_derivatives_for_server",
        {
          _actor_user_id: userData.user.id,
          _asset_id: body.asset_id,
          _locked_teaser_path: activePaths.teaserPath,
          _locked_delivery_path: activePaths.deliveryPath,
        },
      );
      if (finalizeError) throw new Error("locked_derivative_finalize_failed");
      const result = (finalized ?? {}) as {
        asset_id?: string;
        locked_derivative_status?: string;
        already_ready?: boolean;
      };
      return response(
        200,
        {
          asset_id: result.asset_id ?? body.asset_id,
          locked_derivative_status: result.locked_derivative_status ?? "ready",
          already_ready: result.already_ready === true,
        },
        headers,
      );
    }

    throw new Error("media_processing_not_available");
  } catch (error) {
    if (uploadedPaths.length) await trusted.storage.from("character-media").remove(uploadedPaths);
    if (mode === "standard") {
      await trusted.rpc("fail_character_media_ingest_for_server", {
        _actor_user_id: userData.user.id,
        _asset_id: body.asset_id,
        _error_code: processingErrorCode(error),
      });
      return response(422, { code: "media_processing_failed" }, headers);
    }

    await trusted.rpc("fail_locked_media_derivative_processing_for_server", {
      _actor_user_id: userData.user.id,
      _asset_id: body.asset_id,
      _error_code: processingErrorCode(error),
    });
    return response(422, { code: "locked_derivative_processing_failed" }, headers);
  }
});
