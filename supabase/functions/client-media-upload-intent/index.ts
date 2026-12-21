import { mediaWriteHeaders } from "../_shared/write-contract.ts";
import { clientMediaBrowserHeaders } from "../_shared/client-media-browser.ts";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const ALLOWED_CONTENT_TYPES = new Set(["image/jpeg", "image/png", "image/webp"]);

function errorResponse(status: number, code: string, headers: Headers) {
  return new Response(JSON.stringify({ code }), { status, headers });
}

function normalizeSignedUploadUrl(supabaseUrl: string, signedUrl: string) {
  if (/^https?:\/\//i.test(signedUrl)) return signedUrl;
  const storagePath = signedUrl.startsWith("/storage/v1/")
    ? signedUrl
    : `/storage/v1${signedUrl.startsWith("/") ? "" : "/"}${signedUrl}`;
  return new URL(storagePath, supabaseUrl).toString();
}

Deno.serve(async (request) => {
  const headers = clientMediaBrowserHeaders(request, Deno.env.get("AUTH_REDIRECT_ALLOWED_ORIGINS"));
  if (headers instanceof Response) return headers;
  if (request.method !== "POST") return errorResponse(404, "upload_intent_not_available", headers);

  const authorization = request.headers.get("Authorization");
  if (!authorization) return errorResponse(401, "unauthorized", headers);

  let body: Record<string, unknown>;
  try {
    body = await request.json();
  } catch {
    return errorResponse(400, "invalid_request", headers);
  }
  if (
    typeof body.conversation_id !== "string" ||
    !UUID_PATTERN.test(body.conversation_id) ||
    typeof body.content_type !== "string" ||
    !ALLOWED_CONTENT_TYPES.has(body.content_type)
  ) {
    return errorResponse(400, "invalid_request", headers);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publishableKey =
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey =
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY");
  if (!supabaseUrl || !publishableKey || !serviceRoleKey) {
    console.error("client_media_upload_intent_configuration_missing");
    return errorResponse(404, "upload_intent_not_available", headers);
  }

  const caller = createClient(supabaseUrl, publishableKey, {
    global: {
      headers: { ...mediaWriteHeaders(body.accepted_price_credits), Authorization: authorization },
    },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: userError } = await caller.auth.getUser();
  if (userError || !userData.user) return errorResponse(401, "unauthorized", headers);

  const { data: rows, error: createError } = await caller.rpc("create_client_media_upload_intent", {
    _conversation_id: body.conversation_id,
    _content_type: body.content_type,
  });
  const intent = Array.isArray(rows) ? rows[0] : null;
  if (createError?.message === "price_changed" || createError?.message === "client_update_required")
    return errorResponse(409, createError.message, headers);
  if (createError?.message === "planned_maintenance")
    return errorResponse(503, createError.message, headers);
  if (
    createError ||
    !intent ||
    typeof intent.upload_id !== "string" ||
    typeof intent.source_path !== "string" ||
    typeof intent.upload_expires_at !== "string"
  ) {
    return errorResponse(404, "upload_intent_not_available", headers);
  }

  const trusted = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: signedUpload, error: signError } = await trusted.storage
    .from("client-media")
    .createSignedUploadUrl(intent.source_path);
  if (signError || !signedUpload?.signedUrl) {
    console.error("client_media_upload_intent_sign_failed");
    return errorResponse(404, "upload_intent_not_available", headers);
  }

  return new Response(
    JSON.stringify({
      upload_id: intent.upload_id,
      upload_url: normalizeSignedUploadUrl(supabaseUrl, signedUpload.signedUrl),
      expires_at: intent.upload_expires_at,
    }),
    { status: 200, headers },
  );
});
