// Public protocol marker, never a credential. Keep in sync with the SQL hook.
export const WRITE_CONTRACT = "character-web/m250";
export const WRITE_HEADERS = { "X-Client-Info": WRITE_CONTRACT };

export function rejectStaleWrite(request: Request, headers?: Headers) {
  if (request.method !== "POST" || request.headers.get("x-client-info") === WRITE_CONTRACT) {
    return;
  }
  return Response.json({ code: "client_update_required" }, { status: 409, headers });
}
