import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { runInNewContext } from "node:vm";
import ts from "typescript";
import { describe, expect, it, vi } from "vitest";
import { browserPostHeaders } from "../../supabase/functions/_shared/browser-post";
import { buildServerConfigurationStatus } from "../../supabase/functions/_shared/configuration-connections";

const allowed = "http://localhost:3000";
const lan = "http://192.0.2.10:3000";
const unknown = "https://untrusted.example";
const url = "https://edge.example.test/functions/v1/product-configuration-status";
const compiled = ts.transpileModule(
  readFileSync(resolve("supabase/functions/product-configuration-status/index.ts"), "utf8"),
  { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 } },
).outputText;

function loadEndpoint() {
  const createClient = vi.fn();
  let endpoint: ((request: Request) => Promise<Response>) | undefined;
  const dependencies = new Map<string, unknown>([
    ["jsr:@supabase/functions-js/edge-runtime.d.ts", {}],
    ["npm:@supabase/supabase-js@2", { createClient }],
    ["../_shared/browser-post.ts", { browserPostHeaders }],
    ["../_shared/configuration-connections.ts", { buildServerConfigurationStatus }],
  ]);
  runInNewContext(compiled, {
    exports: {},
    require: (name: string) => {
      if (!dependencies.has(name)) throw new Error(`Unexpected dependency: ${name}`);
      return dependencies.get(name);
    },
    Headers,
    Response,
    Deno: {
      serve(handler: typeof endpoint) {
        endpoint = handler;
      },
      env: {
        get: (name: string) => {
          const fixture: Record<string, string> = {
            AUTH_REDIRECT_ALLOWED_ORIGINS: `${allowed},${lan}`,
            SUPABASE_URL: "https://fixture.example",
            SUPABASE_PUBLISHABLE_KEY: "fixture-client",
            SUPABASE_SERVICE_ROLE_KEY: "fixture-server",
          };
          return fixture[name];
        },
      },
    },
  });
  if (!endpoint) throw new Error("Deno handler was not registered");
  return { endpoint, createClient };
}

describe("product configuration Edge CORS", () => {
  it.each([allowed, lan])("handles preflight for %s without authenticating", async (origin) => {
    const { endpoint, createClient } = loadEndpoint();
    for (const method of ["GET", "POST"]) {
      const response = await endpoint(
        new Request(url, {
          method: "OPTIONS",
          headers: {
            Origin: origin,
            "Access-Control-Request-Method": method,
            "Access-Control-Request-Headers": "authorization, apikey, content-type",
          },
        }),
      );
      expect(response.status).toBe(204);
      expect(response.headers.get("Access-Control-Allow-Origin")).toBe(origin);
      expect(response.headers.get("Access-Control-Allow-Methods")).toContain(method);
    }
    expect(createClient).not.toHaveBeenCalled();
  });

  it("rejects an unknown browser origin before authorization", async () => {
    const { endpoint, createClient } = loadEndpoint();
    for (const method of ["OPTIONS", "POST"]) {
      const result = await endpoint(new Request(url, { method, headers: { Origin: unknown } }));
      expect(result.status).toBe(403);
      expect(result.headers.has("Access-Control-Allow-Origin")).toBe(false);
    }
    expect(createClient).not.toHaveBeenCalled();
  });

  it("keeps authentication mandatory and makes errors readable by an allowed browser", async () => {
    const { endpoint, createClient } = loadEndpoint();
    const result = await endpoint(
      new Request(url, { method: "POST", headers: { Origin: allowed } }),
    );
    expect(result.status).toBe(401);
    expect(result.headers.get("Access-Control-Allow-Origin")).toBe(allowed);
    expect(result.headers.get("Cache-Control")).toContain("no-store");
    expect(createClient).not.toHaveBeenCalled();
  });
});
