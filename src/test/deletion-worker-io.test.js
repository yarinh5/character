import assert from "node:assert/strict";
import { test } from "vitest";
import { runDeletionWorkflowStep } from "../../supabase/functions/process-deletion-workflows/orchestration.ts";
import { createDeletionWorkflowIo } from "../../supabase/functions/process-deletion-workflows/worker-io.ts";

test("the ordinary Edge adapter passes the live claim and object to the dispatch guard", async () => {
  const requestId = "fixture-request";
  const claimToken = "fixture-lease";
  const object = { bucket_id: "client-media", object_path: "fixture/object" };
  const calls = [];
  const io = createDeletionWorkflowIo({
    async rpc(name, args) {
      calls.push(name);
      if (name === "claim_conversation_deletion_step_for_server") {
        return { data: [{ request_id: requestId, step_name: "storage", claim_token: claimToken }] };
      }
      if (name === "list_deletion_storage_objects_for_server") return { data: [object] };
      if (name === "authorize_deletion_storage_object_for_server") {
        assert.deepEqual(args, {
          _request_kind: "conversation",
          _request_id: requestId,
          _claim_token: claimToken,
          _bucket_id: object.bucket_id,
          _object_path: object.object_path,
        });
        return { error: { message: "deletion_subject_held" } };
      }
      assert.equal(name, "fail_conversation_deletion_step_for_server");
      return { error: null };
    },
    storage: { from: () => assert.fail("the Storage provider was reached") },
  });
  await assert.rejects(
    runDeletionWorkflowStep(io, "conversation", requestId),
    /storage_deletion_not_authorized/,
  );
  assert.deepEqual(calls, [
    "claim_conversation_deletion_step_for_server",
    "list_deletion_storage_objects_for_server",
    "authorize_deletion_storage_object_for_server",
    "fail_conversation_deletion_step_for_server",
  ]);
});

test("an old ordinary claim cannot remove Storage after the recovery gate closes", async () => {
  const calls = [];
  const io = createDeletionWorkflowIo({
    async rpc(name) {
      calls.push(name);
      if (name === "claim_conversation_deletion_step_for_server") {
        return {
          data: [{ request_id: "fixture-request", step_name: "storage", claim_token: "lease" }],
        };
      }
      if (name === "list_deletion_storage_objects_for_server") {
        return { data: [{ bucket_id: "client-media", object_path: "fixture/object" }] };
      }
      if (name === "assert_ordinary_deletion_open_for_server") {
        return { error: { message: "system_recovery_blocked" } };
      }
      return { error: null };
    },
    storage: { from: () => assert.fail("Storage must stay untouched") },
  });

  await assert.rejects(
    runDeletionWorkflowStep(io, "conversation", "fixture-request"),
    /system_recovery_blocked/,
  );
  assert.ok(calls.includes("assert_ordinary_deletion_open_for_server"));
});
