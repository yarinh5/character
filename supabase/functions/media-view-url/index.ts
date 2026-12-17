import { browserPostHeaders } from "../_shared/browser-post.ts";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import { finalGiftFrame, signTimedMedia } from "../_shared/timed-media-signing.ts";

type CharacterMediaTarget =
  | { targetKind: "message_attachment"; targetId: string; ttlSeconds: 60 }
  | { targetKind: "reserved_preview"; targetId: string; ttlSeconds: 30 }
  | { targetKind: "admin_asset_preview"; targetId: string; ttlSeconds: 60 }
  | { targetKind: "admin_locked_teaser_preview"; targetId: string; ttlSeconds: 60 }
  | { targetKind: "admin_locked_delivery_preview"; targetId: string; ttlSeconds: 60 };

type StickerMessageTarget = {
  targetKind: "message_sticker";
  messageStickerId: string;
  ttlSeconds: 60;
};

type StickerConversationTarget = {
  targetKind: "conversation_sticker";
  conversationId: string;
  stickerId: string;
  ttlSeconds: 60;
};

type CatalogStickerTarget = {
  targetKind: "admin_sticker_preview" | "reward_sticker";
  stickerId: string;
  ttlSeconds: 60;
};

type Target =
  CharacterMediaTarget | StickerMessageTarget | StickerConversationTarget | CatalogStickerTarget;

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function errorResponse(
  status: number,
  code: "unauthorized" | "invalid_request" | "media_not_available",
  headers: Headers,
) {
  return new Response(JSON.stringify({ code }), { status, headers });
}

function parseTarget(body: unknown): Target | null {
  if (!body || typeof body !== "object") return null;
  const value = body as Record<string, unknown>;

  if (
    value.kind === "message_attachment" &&
    typeof value.attachment_id === "string" &&
    UUID_PATTERN.test(value.attachment_id)
  ) {
    return { targetKind: "message_attachment", targetId: value.attachment_id, ttlSeconds: 60 };
  }

  if (
    value.kind === "message_sticker" &&
    typeof value.message_sticker_id === "string" &&
    UUID_PATTERN.test(value.message_sticker_id)
  ) {
    return {
      targetKind: "message_sticker",
      messageStickerId: value.message_sticker_id,
      ttlSeconds: 60,
    };
  }

  if (
    value.kind === "conversation_sticker" &&
    typeof value.conversation_id === "string" &&
    typeof value.sticker_id === "string" &&
    UUID_PATTERN.test(value.conversation_id) &&
    UUID_PATTERN.test(value.sticker_id)
  ) {
    return {
      targetKind: "conversation_sticker",
      conversationId: value.conversation_id,
      stickerId: value.sticker_id,
      ttlSeconds: 60,
    };
  }

  if (
    (value.kind === "admin_sticker_preview" || value.kind === "reward_sticker") &&
    typeof value.sticker_id === "string" &&
    UUID_PATTERN.test(value.sticker_id)
  ) {
    return { targetKind: value.kind, stickerId: value.sticker_id, ttlSeconds: 60 };
  }

  if (
    value.kind === "reserved_preview" &&
    typeof value.reservation_id === "string" &&
    UUID_PATTERN.test(value.reservation_id)
  ) {
    return { targetKind: "reserved_preview", targetId: value.reservation_id, ttlSeconds: 30 };
  }

  if (
    value.kind === "admin_asset_preview" &&
    typeof value.asset_id === "string" &&
    UUID_PATTERN.test(value.asset_id)
  ) {
    return { targetKind: "admin_asset_preview", targetId: value.asset_id, ttlSeconds: 60 };
  }

  if (
    value.kind === "admin_locked_teaser_preview" &&
    typeof value.asset_id === "string" &&
    UUID_PATTERN.test(value.asset_id)
  ) {
    return { targetKind: "admin_locked_teaser_preview", targetId: value.asset_id, ttlSeconds: 60 };
  }

  if (
    value.kind === "admin_locked_delivery_preview" &&
    typeof value.asset_id === "string" &&
    UUID_PATTERN.test(value.asset_id)
  ) {
    return {
      targetKind: "admin_locked_delivery_preview",
      targetId: value.asset_id,
      ttlSeconds: 60,
    };
  }

  return null;
}

Deno.serve(async (request) => {
  const headers = browserPostHeaders(
    request,
    Deno.env.get("AUTH_REDIRECT_ALLOWED_ORIGINS"),
    "Authorization, Origin",
  );
  if (headers instanceof Response) return headers;
  if (request.method !== "POST") {
    return errorResponse(404, "media_not_available", headers);
  }

  const authorization = request.headers.get("Authorization");
  if (!authorization) {
    return errorResponse(401, "unauthorized", headers);
  }

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return errorResponse(400, "invalid_request", headers);
  }

  const target = parseTarget(body);
  if (!target) {
    return errorResponse(400, "invalid_request", headers);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publishableKey =
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey =
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY");
  if (!supabaseUrl || !publishableKey || !serviceRoleKey) {
    console.error("media_view_url_configuration_missing");
    return errorResponse(404, "media_not_available", headers);
  }

  const caller = createClient(supabaseUrl, publishableKey, {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: userError } = await caller.auth.getUser();
  if (userError || !userData.user) {
    return errorResponse(401, "unauthorized", headers);
  }

  const trusted = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  if (target.targetKind === "message_attachment") {
    const { data: resolution, error: resolveError } = await trusted.rpc(
      "resolve_message_attachment_media_for_server",
      {
        _actor_user_id: userData.user.id,
        _attachment_id: target.targetId,
      },
    );
    const resolved =
      resolution && typeof resolution === "object" ? (resolution as Record<string, unknown>) : null;
    if (
      resolveError ||
      !resolved ||
      typeof resolved.bucket !== "string" ||
      typeof resolved.path !== "string" ||
      typeof resolved.ttl_seconds !== "number" ||
      resolved.ttl_seconds < 1
    ) {
      return errorResponse(404, "media_not_available", headers);
    }

    const { access_expires_at: accessExpiry, bucket, path, ttl_seconds: ttl } = resolved;
    const sign = async (seconds: number) => {
      const { data, error } = await trusted.storage.from(bucket).createSignedUrl(path, seconds);
      if (error || !data?.signedUrl) {
        console.error("media_view_url_sign_failed");
        return null;
      }
      return data.signedUrl;
    };
    if (accessExpiry !== undefined) {
      if (typeof accessExpiry !== "string")
        return errorResponse(404, "media_not_available", headers);
      const deadline = Date.parse(accessExpiry);
      if (resolved.gift_session === true && deadline - Date.now() < 1000) {
        const frame = await finalGiftFrame(
          deadline,
          async () => {
            const result = await trusted.storage.from(bucket).download(path);
            return result.error ? null : result.data;
          },
          async () => {
            const check = await trusted.rpc("resolve_message_attachment_media_for_server", {
              _actor_user_id: userData.user.id,
              _attachment_id: target.targetId,
            });
            const current = check.data;
            return (
              !check.error &&
              current?.gift_session === true &&
              current.bucket === bucket &&
              current.path === path &&
              current.access_expires_at === accessExpiry
            );
          },
        );
        if (!frame) return errorResponse(404, "media_not_available", headers);
        headers.set("Content-Type", "application/octet-stream");
        headers.set("Cache-Control", "private, no-store");
        headers.set("X-Content-Type-Options", "nosniff");
        return new Response(frame, { headers });
      }
      const signed = await signTimedMedia(deadline, ttl, sign);
      if (!signed) return errorResponse(404, "media_not_available", headers);
      return new Response(JSON.stringify(signed), {
        status: 200,
        headers,
      });
    }

    const url = await sign(ttl);
    if (!url) return errorResponse(404, "media_not_available", headers);
    return new Response(
      JSON.stringify({ url, expires_at: new Date(Date.now() + ttl * 1000).toISOString() }),
      {
        status: 200,
        headers,
      },
    );
  }

  const { data: previewPath, error: resolveError } =
    target.targetKind === "message_sticker"
      ? await trusted.rpc("resolve_sticker_object_path_for_server", {
          _actor_user_id: userData.user.id,
          _message_sticker_id: target.messageStickerId,
        })
      : target.targetKind === "conversation_sticker"
        ? await trusted.rpc("resolve_conversation_sticker_object_path_for_server", {
            _actor_user_id: userData.user.id,
            _conversation_id: target.conversationId,
            _sticker_id: target.stickerId,
          })
        : target.targetKind === "admin_sticker_preview" || target.targetKind === "reward_sticker"
          ? await trusted.rpc(
              target.targetKind === "reward_sticker"
                ? "resolve_reward_sticker_for_server"
                : "resolve_admin_sticker_object_path_for_server",
              {
                _actor_user_id: userData.user.id,
                _sticker_id: target.stickerId,
              },
            )
          : await trusted.rpc("resolve_character_media_preview_path_for_server", {
              _actor_user_id: userData.user.id,
              _target_kind: target.targetKind,
              _target_id: target.targetId,
            });

  if (resolveError || typeof previewPath !== "string" || !previewPath) {
    return errorResponse(404, "media_not_available", headers);
  }

  const bucket =
    target.targetKind === "message_sticker" ||
    target.targetKind === "conversation_sticker" ||
    target.targetKind === "admin_sticker_preview" ||
    target.targetKind === "reward_sticker"
      ? "sticker-media"
      : "character-media";
  const { data: signedUrl, error: signError } = await trusted.storage
    .from(bucket)
    .createSignedUrl(previewPath, target.ttlSeconds);
  if (signError || !signedUrl?.signedUrl) {
    console.error("media_view_url_sign_failed");
    return errorResponse(404, "media_not_available", headers);
  }

  return new Response(
    JSON.stringify({
      url: signedUrl.signedUrl,
      expires_at: new Date(Date.now() + target.ttlSeconds * 1000).toISOString(),
    }),
    { status: 200, headers },
  );
});
