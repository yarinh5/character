import { browserWriteHeaders } from "./browser-post.ts";

const LOCAL_CHARACTER_ORIGIN = "http://127.0.0.1:5173";

export function clientMediaBrowserHeaders(request: Request, configuredOrigins: string | undefined) {
  return browserWriteHeaders(
    request,
    configuredOrigins ? `${configuredOrigins},${LOCAL_CHARACTER_ORIGIN}` : LOCAL_CHARACTER_ORIGIN,
    "Authorization, Origin",
  );
}
