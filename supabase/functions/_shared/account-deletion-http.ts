import { browserWriteHeaders } from "./browser-post.ts";

export type AccountDeletionJson = (status: number, body: Record<string, unknown>) => Response;

export function withAccountDeletionHttp(
  handle: (request: Request, json: AccountDeletionJson) => Response | Promise<Response>,
  readAllowedOrigins: () => string | undefined,
) {
  return (request: Request) => {
    const headers = browserWriteHeaders(request, readAllowedOrigins());
    if (headers instanceof Response) return headers;
    const json: AccountDeletionJson = (status, body) =>
      new Response(JSON.stringify(body), { status, headers });
    if (request.method !== "POST") return json(404, { code: "not_found" });
    return handle(request, json);
  };
}
