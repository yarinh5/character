import { rejectStaleWrite } from "./write-contract.ts";

function isWebOrigin(value: string) {
  if (value.includes("*")) return false;
  try {
    const url = new URL(value);
    return (url.protocol === "https:" || url.protocol === "http:") && url.origin === value;
  } catch {
    return false;
  }
}

export function browserWriteHeaders(...args: Parameters<typeof browserPostHeaders>) {
  const headers = browserPostHeaders(...args);
  if (headers instanceof Response) return headers;
  // Leave missing credentials to the endpoint's existing unauthorized response.
  if (!args[0].headers.has("Authorization")) return headers;
  return rejectStaleWrite(args[0], headers) ?? headers;
}

export function browserPostHeaders(
  request: Request,
  configuredOrigins: string | undefined,
  vary = "Origin",
  allowedMethods = "POST, OPTIONS",
): Headers | Response {
  const origin = request.headers.get("Origin");
  const allowed =
    origin !== null &&
    isWebOrigin(origin) &&
    configuredOrigins?.split(",").some((value) => value.trim() === origin);
  const headers = new Headers({ "Cache-Control": "private, no-store", Vary: vary });
  if (allowed) {
    headers.set("Access-Control-Allow-Origin", origin);
    headers.set("Access-Control-Allow-Methods", allowedMethods);
    headers.set(
      "Access-Control-Allow-Headers",
      "authorization, x-client-info, apikey, content-type",
    );
  }
  if (request.method === "OPTIONS" && allowed) return new Response(null, { status: 204, headers });
  headers.set("Content-Type", "application/json");
  if ((origin !== null && !allowed) || request.method === "OPTIONS") {
    return new Response(JSON.stringify({ code: "origin_not_allowed" }), { status: 403, headers });
  }
  return headers;
}
