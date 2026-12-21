// Public protocol marker, never a credential. Keep in sync with the SQL hook.
export const WRITE_CONTRACT = "character-web/m252";
export const WRITE_HEADERS = { "X-Client-Info": WRITE_CONTRACT };

// Never take a claim's price from current configuration or from a default.
// An absent quote can only be used to retrieve an already finalized receipt.
export function mediaWriteHeaders(quote: unknown) {
  return {
    ...WRITE_HEADERS,
    "x-character-price":
      typeof quote === "number" && Number.isSafeInteger(quote) && quote > 0 ? String(quote) : "",
  };
}

export function rejectStaleWrite(request: Request, headers?: Headers) {
  if (request.method !== "POST" || request.headers.get("x-client-info") === WRITE_CONTRACT) {
    return;
  }
  return Response.json({ code: "client_update_required" }, { status: 409, headers });
}
