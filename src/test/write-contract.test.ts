import { createClient } from "@supabase/supabase-js";
import { describe, expect, it } from "vitest";
import { browserWriteHeaders } from "../../supabase/functions/_shared/browser-post";
import { rejectStaleWrite, WRITE_HEADERS } from "../../supabase/functions/_shared/write-contract";
import { bindWriteContract } from "@/lib/write-contract";

const origin = "http://127.0.0.1:3000";
const request = (info?: string, method = "POST") =>
  new Request(origin + "/functions/v1/client-media-finalize", {
    method,
    headers: {
      Origin: origin,
      Authorization: "Bearer synthetic",
      ...(info ? { "X-Client-Info": info } : {}),
    },
  });

describe("browser write contract", () => {
  it.each([undefined, "supabase-js-web/2", "character-web/m223", "character-web/m250-old"])(
    "rejects stale server function and media writes (%s)",
    async (info) => {
      expect(rejectStaleWrite(request(info))?.status).toBe(409);
      const result = browserWriteHeaders(request(info), origin);
      expect(result).toBeInstanceOf(Response);
      if (!(result instanceof Response)) throw new Error("expected a rejection");
      expect(result.headers.get("Access-Control-Allow-Origin")).toBe(origin);
      expect(result.status).toBe(409);
      expect(await result.json()).toEqual({ code: "client_update_required" });
    },
  );

  it("checks origins first, permits preflight, and passes current requests to authorization", () => {
    expect(browserWriteHeaders(request(), "http://localhost:3000")).toMatchObject({ status: 403 });
    expect(browserWriteHeaders(request(undefined, "OPTIONS"), origin)).toMatchObject({
      status: 204,
    });
    const current = request("character-web/m250");
    expect(browserWriteHeaders(current, origin)).toBeInstanceOf(Headers);
    expect(rejectStaleWrite(current)).toBeUndefined();
  });

  it("marks SDK REST and Edge calls without losing the token or operator window", async () => {
    const requests: Headers[] = [];
    const client = createClient(origin, "synthetic", {
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
      global: {
        fetch: async (input, init) => {
          requests.push(new Request(input, init).headers);
          return Response.json({});
        },
      },
    });
    bindWriteContract(client);
    await client.rpc("operator_heartbeat").setHeader("x-operator-window", "test-window");
    await client.functions.invoke("client-media-finalize", { body: {} });
    expect(requests).toHaveLength(2);
    for (const headers of requests) {
      expect(headers.get("X-Client-Info")).toBe(WRITE_HEADERS["X-Client-Info"]);
      expect(headers.get("Authorization")).toBe("Bearer synthetic");
    }
    expect(requests[0].get("x-operator-window")).toBe("test-window");
  });
});
