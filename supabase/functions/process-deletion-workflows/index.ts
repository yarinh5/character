import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import { hasWorkerBearer } from "../_shared/worker-auth.ts";
import { runDeletionWorkflowStep, type DeletionKind } from "./orchestration.ts";
import { createDeletionWorkflowIo } from "./worker-io.ts";

const json = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "private, no-store" },
  });

Deno.serve(async (request) => {
  if (request.method !== "POST") return json(404, { code: "not_found" });
  const url = Deno.env.get("SUPABASE_URL");
  const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY");
  if (
    !url ||
    !service ||
    !hasWorkerBearer(request.headers.get("Authorization"), Deno.env.get("DELETION_WORKER_TOKEN"))
  ) {
    return json(401, { code: "unauthorized" });
  }
  if (Deno.env.get("DELETION_WORKFLOW_ENABLED") !== "true") {
    return json(503, { code: "deletion_workflow_disabled" });
  }
  const trusted = createClient(url, service, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  try {
    const body = (await request.json()) as { kind?: DeletionKind; request_id?: string };
    if (!body.request_id || !["account", "conversation"].includes(body.kind ?? "")) {
      return json(400, { code: "invalid_deletion_request" });
    }
    const kind = body.kind as DeletionKind;
    const result = await runDeletionWorkflowStep(
      createDeletionWorkflowIo(trusted),
      kind,
      body.request_id,
    );
    return json(200, result);
  } catch (error) {
    const code = error instanceof Error ? error.message : "deletion_workflow_failed";
    return json(500, { code });
  }
});
