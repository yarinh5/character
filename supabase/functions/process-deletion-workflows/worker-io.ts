import type { SupabaseClient } from "npm:@supabase/supabase-js@2";
import type { DeletionWorkflowIo } from "./orchestration.ts";
import { storageObjectExistsByInfo } from "./storage-verification.ts";

export type ReplayBinding = {
  eventId: string;
  eventVersion: number;
  claimToken: string;
};

const replayArgs = (replay: ReplayBinding) => ({
  _event_id: replay.eventId,
  _event_version: replay.eventVersion,
  _replay_claim_token: replay.claimToken,
});

export function createDeletionWorkflowIo(
  trusted: SupabaseClient,
  replay?: ReplayBinding,
): DeletionWorkflowIo {
  const executeReplayDbStep = async (
    kind: "account" | "conversation",
    requestId: string,
    step: string,
    claimToken: string,
  ) => {
    if (!replay) throw new Error("recovery_deletion_workflow_claim_failed");
    const { data, error } = await trusted.rpc(
      "execute_restore_deletion_workflow_db_step_for_server",
      {
        ...replayArgs(replay),
        _request_kind: kind,
        _request_id: requestId,
        _step_name: step,
        _step_claim_token: claimToken,
      },
    );
    if (error || !data || typeof data !== "object")
      throw new Error("recovery_deletion_workflow_db_failed");
    return data as Record<string, unknown>;
  };
  return {
    async claim(requestKind, requestId) {
      if (replay) {
        const { data, error } = await trusted.rpc(
          "claim_restore_deletion_workflow_step_for_server",
          {
            ...replayArgs(replay),
            _request_kind: requestKind,
            _request_id: requestId,
          },
        );
        if (error) throw new Error("recovery_deletion_workflow_claim_failed");
        return Array.isArray(data) ? (data[0] ?? null) : null;
      }
      const rpc =
        requestKind === "account"
          ? "claim_account_deletion_step_for_server"
          : "claim_conversation_deletion_step_for_server";
      const { data, error } = await trusted.rpc(rpc, { _request_id: requestId });
      if (error) throw new Error("deletion_claim_failed");
      return Array.isArray(data) ? (data[0] ?? null) : null;
    },
    async executeDatabase(requestKind, requestId, claimToken) {
      if (replay)
        return executeReplayDbStep(requestKind, requestId, "database_content", claimToken);
      const rpc =
        requestKind === "account"
          ? "execute_account_deletion_database_step_for_server"
          : "execute_conversation_deletion_database_step_for_server";
      const { data, error } = await trusted.rpc(rpc, {
        _request_id: requestId,
        _claim_token: claimToken,
      });
      if (error || !data || typeof data !== "object") throw new Error("database_deletion_failed");
      return data as Record<string, unknown>;
    },
    async listStorage(requestKind, requestId, claimToken) {
      const { data, error } = await trusted.rpc("list_deletion_storage_objects_for_server", {
        _request_kind: requestKind,
        _request_id: requestId,
        _claim_token: claimToken,
      });
      if (error) throw new Error("storage_manifest_failed");
      return data ?? [];
    },
    async authorizeStorageObject(requestKind, requestId, claimToken, object) {
      const { error } = await trusted.rpc("authorize_deletion_storage_object_for_server", {
        _request_kind: requestKind,
        _request_id: requestId,
        _claim_token: claimToken,
        _bucket_id: object.bucket_id,
        _object_path: object.object_path,
      });
      if (error) throw new Error("storage_deletion_not_authorized");
    },
    async removeStorage(bucketId, objectPath) {
      const { error } = await trusted.storage.from(bucketId).remove([objectPath]);
      if (error) throw new Error("storage_delete_failed");
    },
    async storageObjectExists(bucketId, objectPath) {
      return storageObjectExistsByInfo(objectPath, (path) =>
        trusted.storage.from(bucketId).info(path),
      );
    },
    async completeStorageObject(requestKind, requestId, claimToken, object) {
      const { error } = await trusted.rpc("complete_deletion_storage_object_for_server", {
        _request_kind: requestKind,
        _request_id: requestId,
        _claim_token: claimToken,
        _bucket_id: object.bucket_id,
        _object_path: object.object_path,
      });
      if (error) throw new Error("storage_evidence_persistence_failed");
    },
    async summarizeStorage(requestKind, requestId, claimToken) {
      const { data, error } = await trusted.rpc("summarize_deletion_storage_step_for_server", {
        _request_kind: requestKind,
        _request_id: requestId,
        _claim_token: claimToken,
      });
      if (error || !data || typeof data !== "object") throw new Error("storage_summary_failed");
      return data as Record<string, unknown>;
    },
    async executeRetentionMinimization(requestId, claimToken) {
      if (replay)
        return executeReplayDbStep("account", requestId, "retention_minimization", claimToken);
      const { data, error } = await trusted.rpc(
        "execute_account_retention_minimization_for_server",
        {
          _request_id: requestId,
          _claim_token: claimToken,
        },
      );
      if (error || !data || typeof data !== "object")
        throw new Error("retention_minimization_failed");
      return data as Record<string, unknown>;
    },
    async blockRetention(requestId, claimToken, evidence) {
      const { error } = await trusted.rpc("block_account_retention_minimization_for_server", {
        _request_id: requestId,
        _claim_token: claimToken,
        _evidence: evidence,
      });
      if (error) throw new Error("retention_block_persistence_failed");
    },
    async getAccountSubject(requestId, stepName, claimToken) {
      const { data, error } = await trusted.rpc("get_account_deletion_subject_for_server", {
        _request_id: requestId,
        _step_name: stepName,
        _claim_token: claimToken,
      });
      if (error || typeof data !== "string") throw new Error("auth_deletion_subject_failed");
      return data;
    },
    async softDeleteAuthUser(userId) {
      const { error } = await trusted.auth.admin.deleteUser(userId, true);
      if (error) throw new Error("auth_soft_delete_failed");
    },
    async finalize(requestKind, requestId, claimToken) {
      if (replay) {
        await executeReplayDbStep(requestKind, requestId, "finalize", claimToken);
        return;
      }
      const { error } = await trusted.rpc("finalize_deletion_workflow_for_server", {
        _request_kind: requestKind,
        _request_id: requestId,
        _claim_token: claimToken,
      });
      if (error) throw new Error("deletion_finalization_failed");
    },
    async complete(requestKind, requestId, stepName, claimToken, evidence) {
      const rpc =
        requestKind === "account"
          ? "complete_account_deletion_step_for_server"
          : "complete_conversation_deletion_step_for_server";
      const { error } = await trusted.rpc(rpc, {
        _request_id: requestId,
        _step_name: stepName,
        _claim_token: claimToken,
        _evidence: evidence,
      });
      if (error) throw new Error("deletion_completion_failed");
    },
    async fail(requestKind, requestId, stepName, claimToken, failureCode) {
      const rpc =
        requestKind === "account"
          ? "fail_account_deletion_step_for_server"
          : "fail_conversation_deletion_step_for_server";
      const { error } = await trusted.rpc(rpc, {
        _request_id: requestId,
        _step_name: stepName,
        _claim_token: claimToken,
        _failure_code: failureCode,
      });
      if (error) throw new Error("deletion_failure_persistence_failed");
    },
    ...(!replay && {
      async beforeMutation() {
        const { error } = await trusted.rpc("assert_ordinary_deletion_open_for_server");
        if (error) throw new Error("system_recovery_blocked");
      },
    }),
    ...(replay && {
      async beginMutation(kind, requestId, claim) {
        const { error } = await trusted.rpc("begin_restore_deletion_mutation_for_server", {
          ...replayArgs(replay),
          _request_kind: kind,
          _request_id: requestId,
          _step_name: claim.step_name,
          _step_claim_token: claim.claim_token,
        });
        if (error) throw new Error("recovery_deletion_workflow_lease_failed");
      },
      async confirmMutation(kind, requestId) {
        const { error } = await trusted.rpc("confirm_restore_deletion_mutation_for_server", {
          ...replayArgs(replay),
          _request_kind: kind,
          _request_id: requestId,
        });
        if (error) throw new Error("recovery_deletion_mutation_unconfirmed");
      },
      async beforeMutation(kind, requestId, claim) {
        const { error } = await trusted.rpc("assert_restore_deletion_workflow_lease_for_server", {
          ...replayArgs(replay),
          _request_kind: kind,
          _request_id: requestId,
          _step_name: claim.step_name,
          _step_claim_token: claim.claim_token,
        });
        if (error) throw new Error("recovery_deletion_workflow_lease_failed");
      },
    }),
  };
}
