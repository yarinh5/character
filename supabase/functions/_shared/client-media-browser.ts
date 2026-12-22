import { browserWriteHeaders } from "./browser-post.ts";

export function clientMediaBrowserHeaders(request: Request, configuredOrigins: string | undefined) {
  return browserWriteHeaders(request, configuredOrigins, "Authorization, Origin");
}
