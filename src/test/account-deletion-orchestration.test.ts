import { describe, expect, it, vi } from "vitest";
import { withAccountDeletionHttp } from "../../supabase/functions/_shared/account-deletion-http";
import {
  confirmAccountDeletion,
  confirmAccountDeletionCancellation,
  requestAccountDeletionRetry,
  requestAccountDeletionVerification,
} from "../../supabase/functions/_shared/deletion-verification-orchestration";
import {
  runDeletionWorkflowStep,
  type DeletionWorkflowIo,
} from "../../supabase/functions/process-deletion-workflows/orchestration";

describe("account deletion browser transport", () => {
  const url = "https://api.example.test/functions/v1/account-deletion-request";
  const origin = "https://app.example.test";

  it("answers an allowed preflight without reaching the privileged handler", async () => {
    const handle = vi.fn();
    const endpoint = withAccountDeletionHttp(
      handle,
      () => ` https://other.example.test, ${origin}`,
    );
    const response = await endpoint(
      new Request(url, { method: "OPTIONS", headers: { Origin: origin } }),
    );
    expect(response.status).toBe(204);
    expect(await response.text()).toBe("");
    expect(response.headers.get("Access-Control-Allow-Origin")).toBe(origin);
    expect(response.headers.get("Access-Control-Allow-Methods")).toBe("POST, OPTIONS");
    expect(response.headers.get("Access-Control-Allow-Headers")?.split(", ")).toEqual(
      expect.arrayContaining(["authorization", "x-client-info", "apikey", "content-type"]),
    );
    expect(response.headers.get("Vary")).toBe("Origin");
    expect(handle).not.toHaveBeenCalled();
  });

  it.each(["https://app.example.test.foreign.test", "null"])(
    "rejects another browser origin before running the handler: %s",
    async (foreign) => {
      const handle = vi.fn();
      const endpoint = withAccountDeletionHttp(handle, () => origin);
      for (const method of ["OPTIONS", "POST"]) {
        const response = await endpoint(new Request(url, { method, headers: { Origin: foreign } }));
        expect(response.status).toBe(403);
        expect(response.headers.get("Access-Control-Allow-Origin")).toBeNull();
      }
      expect(handle).not.toHaveBeenCalled();
    },
  );

  it("exposes the real auth error to an allowed caller without weakening it", async () => {
    const endpoint = withAccountDeletionHttp(
      (_request, json) => json(401, { code: "unauthorized" }),
      () => origin,
    );
    const response = await endpoint(
      new Request(url, { method: "POST", headers: { Origin: origin } }),
    );
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({ code: "unauthorized" });
    expect(response.headers.get("Access-Control-Allow-Origin")).toBe(origin);
    expect(response.headers.get("Cache-Control")).toBe("private, no-store");
  });

  it("keeps the non-browser POST behavior and rejects preflight without an origin", async () => {
    const handle = vi.fn().mockReturnValue(new Response(null, { status: 401 }));
    const endpoint = withAccountDeletionHttp(handle, () => undefined);
    const response = await endpoint(new Request(url, { method: "POST" }));
    expect(response.status).toBe(401);
    expect(response.headers.get("Access-Control-Allow-Origin")).toBeNull();
    expect((await endpoint(new Request(url, { method: "OPTIONS" }))).status).toBe(403);
    expect(handle).toHaveBeenCalledTimes(1);
  });
});

describe("account deletion verification orchestration", () => {
  const verifiedOwner = async () => ({
    id: "user-a",
    email: "a@example.com",
    emailConfirmed: true,
  });

  const retryableRequest = {
    id: "request-a",
    status: "cancellation_window",
    requested_at: "original",
    failure_code: "auth_session_revocation_failed",
  };

  it("requests a fresh proof for the same verified deletion request before sending email", async () => {
    const prepareRetry = vi.fn().mockResolvedValue(undefined);
    const sendMagicLink = vi.fn().mockResolvedValue(undefined);
    await expect(
      requestAccountDeletionRetry(
        {
          randomToken: () => "fresh-proof",
          sha256: async () => "e".repeat(64),
          currentIdentity: verifiedOwner,
          getRetryRequest: async () => retryableRequest,
          prepareRetry,
          sendMagicLink,
        },
        "request-a",
        "https://app.example/verify-account-deletion",
      ),
    ).resolves.toEqual({
      id: "request-a",
      status: "cancellation_window",
      requested_at: "original",
    });
    expect(prepareRetry).toHaveBeenCalledExactlyOnceWith(
      "request-a",
      "user-a",
      "e".repeat(64),
      expect.any(String),
    );
    expect(sendMagicLink).toHaveBeenCalledExactlyOnceWith(
      "a@example.com",
      "https://app.example/verify-account-deletion?request=request-a&token=fresh-proof",
    );
    expect(prepareRetry.mock.invocationCallOrder[0]).toBeLessThan(
      sendMagicLink.mock.invocationCallOrder[0],
    );
  });

  it.each(["other-request", "cancelled", "different-failure", "unconfirmed", "database-denial"])(
    "does not send a resume link when the gate rejects %s",
    async (scenario) => {
      const sendMagicLink = vi.fn();
      const prepareRetry = vi.fn().mockRejectedValue(new Error("retry_prepare_failed"));
      const request = { ...retryableRequest };
      if (scenario === "other-request") request.id = "request-b";
      if (scenario === "cancelled") request.status = "cancelled";
      if (scenario === "different-failure") request.failure_code = "storage_failed";

      await expect(
        requestAccountDeletionRetry(
          {
            randomToken: () => "fresh-proof",
            sha256: async () => "e".repeat(64),
            currentIdentity: async () => ({
              ...(await verifiedOwner()),
              emailConfirmed: scenario !== "unconfirmed",
            }),
            getRetryRequest: async () => request,
            prepareRetry,
            sendMagicLink,
          },
          "request-a",
          "https://app.example/verify-account-deletion",
        ),
      ).rejects.toThrow(
        scenario === "unconfirmed"
          ? "verified_email_required"
          : scenario === "database-denial"
            ? "retry_prepare_failed"
            : "deletion_request_not_retryable",
      );
      expect(sendMagicLink).not.toHaveBeenCalled();
      expect(prepareRetry).toHaveBeenCalledTimes(scenario === "database-denial" ? 1 : 0);
    },
  );

  it.each(["request-b", "other-step", "no-claim"])(
    "does not call Auth for an invalid atomic claim: %s",
    async (scenario) => {
      const verifyAndClaimRevocation = vi.fn().mockResolvedValue(
        scenario === "no-claim"
          ? null
          : {
              request_id: scenario === "request-b" ? "request-b" : "request-a",
              step_name: scenario === "other-step" ? "storage" : "session_revocation",
              attempt_count: 2,
              claim_token: "claim-a",
              lease_expires_at: "later",
            },
      );
      const authorizeRevocation = vi.fn();
      const revokeGlobalSessions = vi.fn();
      const completeAccountStep = vi.fn();
      const failAccountStep = vi.fn();
      await expect(
        confirmAccountDeletion(
          {
            sha256: async () => "b".repeat(64),
            currentIdentity: verifiedOwner,
            verifyAndClaimRevocation,
            authorizeRevocation,
            revokeGlobalSessions,
            completeAccountStep,
            failAccountStep,
          },
          "request-a",
          "fresh-proof",
          "fresh-jwt",
        ),
      ).rejects.toThrow("session_revocation_claim_unavailable");
      expect(verifyAndClaimRevocation).toHaveBeenCalledExactlyOnceWith(
        "request-a",
        "b".repeat(64),
        "user-a",
      );
      expect(authorizeRevocation).not.toHaveBeenCalled();
      expect(revokeGlobalSessions).not.toHaveBeenCalled();
      expect(completeAccountStep).not.toHaveBeenCalled();
      expect(failAccountStep).not.toHaveBeenCalled();
    },
  );

  it("binds a one-time email proof to the request and verified identity", async () => {
    const prepareVerification = vi.fn().mockResolvedValue(undefined);
    const sendMagicLink = vi.fn().mockResolvedValue(undefined);
    const request = await requestAccountDeletionVerification(
      {
        randomToken: () => "one-time-token",
        sha256: async () => "a".repeat(64),
        requestDeletion: async () => ({
          id: "request-a",
          status: "awaiting_verification",
          requested_at: "now",
        }),
        currentIdentity: async () => ({
          id: "user-a",
          email: "a@example.com",
          emailConfirmed: true,
        }),
        prepareVerification,
        sendMagicLink,
      },
      "idempotency-a",
      "https://app.example/verify-account-deletion",
    );

    expect(request.id).toBe("request-a");
    expect(prepareVerification).toHaveBeenCalledWith(
      "request-a",
      "a".repeat(64),
      expect.any(String),
    );
    expect(sendMagicLink).toHaveBeenCalledWith(
      "a@example.com",
      "https://app.example/verify-account-deletion?request=request-a&token=one-time-token",
    );
  });

  it("records provider-confirmed global revocation before completing the claimed step", async () => {
    const revoke = vi.fn().mockResolvedValue(undefined);
    const complete = vi.fn().mockResolvedValue(undefined);
    const authorizeRevocation = vi.fn().mockResolvedValue(undefined);
    await confirmAccountDeletion(
      {
        sha256: async () => "b".repeat(64),
        currentIdentity: async () => ({
          id: "user-a",
          email: "a@example.com",
          emailConfirmed: true,
        }),
        verifyAndClaimRevocation: async () => ({
          request_id: "request-a",
          step_name: "session_revocation",
          attempt_count: 1,
          claim_token: "claim-a",
          lease_expires_at: "later",
        }),
        authorizeRevocation,
        revokeGlobalSessions: revoke,
        completeAccountStep: complete,
        failAccountStep: vi.fn(),
      },
      "request-a",
      "token",
      "fresh-jwt",
    );

    expect(authorizeRevocation).toHaveBeenCalledExactlyOnceWith("request-a", "user-a", "claim-a");
    expect(authorizeRevocation.mock.invocationCallOrder[0]).toBeLessThan(
      revoke.mock.invocationCallOrder[0],
    );
    expect(revoke).toHaveBeenCalledWith("fresh-jwt");
    expect(complete).toHaveBeenCalledWith("request-a", "session_revocation", "claim-a", {
      operation: "supabase_auth_global_signout",
      provider_confirmed: true,
    });
    expect(revoke.mock.invocationCallOrder[0]).toBeLessThan(complete.mock.invocationCallOrder[0]);
  });

  it("does not dispatch Auth or settle a claim denied at the dispatch gate", async () => {
    const authorizeRevocation = vi
      .fn()
      .mockRejectedValue(new Error("revocation_dispatch_unavailable"));
    const revokeGlobalSessions = vi.fn();
    const completeAccountStep = vi.fn();
    const failAccountStep = vi.fn();
    await expect(
      confirmAccountDeletion(
        {
          sha256: async () => "b".repeat(64),
          currentIdentity: verifiedOwner,
          verifyAndClaimRevocation: async () => ({
            request_id: "request-a",
            step_name: "session_revocation",
            attempt_count: 2,
            claim_token: "claim-a",
            lease_expires_at: "later",
          }),
          authorizeRevocation,
          revokeGlobalSessions,
          completeAccountStep,
          failAccountStep,
        },
        "request-a",
        "fresh-proof",
        "fresh-jwt",
      ),
    ).rejects.toThrow("revocation_dispatch_unavailable");
    expect(revokeGlobalSessions).not.toHaveBeenCalled();
    expect(completeAccountStep).not.toHaveBeenCalled();
    expect(failAccountStep).not.toHaveBeenCalled();
  });

  it("fails the same claim without reporting completion when provider revocation fails", async () => {
    const complete = vi.fn();
    const fail = vi.fn().mockResolvedValue(undefined);
    await expect(
      confirmAccountDeletion(
        {
          sha256: async () => "c".repeat(64),
          currentIdentity: async () => ({
            id: "user-a",
            email: "a@example.com",
            emailConfirmed: true,
          }),
          verifyAndClaimRevocation: async () => ({
            request_id: "request-a",
            step_name: "session_revocation",
            attempt_count: 1,
            claim_token: "claim-a",
            lease_expires_at: "later",
          }),
          authorizeRevocation: async () => {},
          revokeGlobalSessions: async () => {
            throw new Error("provider unavailable");
          },
          completeAccountStep: complete,
          failAccountStep: fail,
        },
        "request-a",
        "token",
        "fresh-jwt",
      ),
    ).rejects.toThrow("provider unavailable");
    expect(complete).not.toHaveBeenCalled();
    expect(fail).toHaveBeenCalledWith(
      "request-a",
      "session_revocation",
      "claim-a",
      "auth_session_revocation_failed",
    );
  });

  it("consumes cancellation proof with the freshly authenticated user", async () => {
    const cancelDeletion = vi.fn().mockResolvedValue(undefined);
    await confirmAccountDeletionCancellation(
      {
        sha256: async () => "d".repeat(64),
        currentIdentity: async () => ({
          id: "user-a",
          email: "a@example.com",
          emailConfirmed: true,
        }),
        cancelDeletion,
      },
      "request-a",
      "one-time-token",
    );
    expect(cancelDeletion).toHaveBeenCalledWith("request-a", "user-a", "d".repeat(64));
  });

  it("does not report provider failure if only recording a confirmed revocation fails", async () => {
    const failAccountStep = vi.fn();
    await expect(
      confirmAccountDeletion(
        {
          sha256: async () => "b".repeat(64),
          currentIdentity: verifiedOwner,
          verifyAndClaimRevocation: async () => ({
            request_id: "request-a",
            step_name: "session_revocation",
            attempt_count: 2,
            claim_token: "claim-a",
            lease_expires_at: "later",
          }),
          authorizeRevocation: async () => {},
          revokeGlobalSessions: async () => {},
          completeAccountStep: async () => {
            throw new Error("settlement unavailable");
          },
          failAccountStep,
        },
        "request-a",
        "fresh-proof",
        "fresh-jwt",
      ),
    ).rejects.toThrow("settlement unavailable");
    expect(failAccountStep).not.toHaveBeenCalled();
  });
});

describe("deletion worker orchestration", () => {
  it("checks each object again when a conversation hold arrives after the manifest was read", async () => {
    const io = workflowIo("storage");
    const first = { bucket_id: "client-media", object_path: "fixture/first" };
    const held = { bucket_id: "client-media", object_path: "fixture/held" };
    io.listStorage = vi.fn().mockResolvedValue([first, held]);
    io.authorizeStorageObject = vi
      .fn()
      .mockResolvedValueOnce(undefined)
      .mockRejectedValue(new Error("storage_deletion_not_authorized"));

    await expect(runDeletionWorkflowStep(io, "conversation", "request-a")).rejects.toThrow(
      "storage_deletion_not_authorized",
    );
    expect(io.authorizeStorageObject).toHaveBeenNthCalledWith(
      2,
      "conversation",
      "request-a",
      "claim-a",
      held,
    );
    expect(io.removeStorage).toHaveBeenCalledTimes(1);
    expect(io.removeStorage).toHaveBeenCalledWith(first.bucket_id, first.object_path);
    expect(io.completeStorageObject).toHaveBeenCalledTimes(1);
    expect(io.complete).not.toHaveBeenCalled();
  });

  it("preserves both claims when a marked recovery mutation has an unknown result", async () => {
    const io = workflowIo("storage");
    io.listStorage = vi.fn().mockResolvedValue([{ bucket_id: "owned", object_path: "one" }]);
    io.beginMutation = vi.fn().mockResolvedValue(undefined);
    io.confirmMutation = vi.fn();
    io.removeStorage = vi.fn().mockRejectedValue(new Error("storage_delete_failed"));
    await expect(runDeletionWorkflowStep(io, "conversation", "request-a")).rejects.toThrow(
      "storage_delete_failed",
    );
    expect(io.beginMutation).toHaveBeenCalledTimes(1);
    expect(io.confirmMutation).not.toHaveBeenCalled();
    expect(io.fail).not.toHaveBeenCalled();
    expect(io.complete).not.toHaveBeenCalled();
  });

  it("uses atomic finalization without a separate completion call", async () => {
    const io = workflowIo("finalize");
    await expect(runDeletionWorkflowStep(io, "conversation", "request-a")).resolves.toEqual({
      status: "completed",
      step: "finalize",
    });
    expect(io.finalize).toHaveBeenCalledWith("conversation", "request-a", "claim-a");
    expect(io.complete).not.toHaveBeenCalled();
  });

  it("does not remove an object if a recovery lease is lost before the provider call", async () => {
    const io = workflowIo("storage");
    io.listStorage = vi.fn().mockResolvedValue([{ bucket_id: "owned", object_path: "one" }]);
    io.beforeMutation = vi
      .fn()
      .mockRejectedValue(new Error("recovery_deletion_workflow_lease_failed"));
    await expect(runDeletionWorkflowStep(io, "conversation", "request-a")).rejects.toThrow(
      "recovery_deletion_workflow_lease_failed",
    );
    expect(io.beforeMutation).toHaveBeenCalledWith(
      "conversation",
      "request-a",
      expect.objectContaining({ claim_token: "claim-a" }),
    );
    expect(io.removeStorage).not.toHaveBeenCalled();
    expect(io.complete).not.toHaveBeenCalled();
    expect(io.fail).toHaveBeenCalledWith(
      "conversation",
      "request-a",
      "storage",
      "claim-a",
      "recovery_deletion_workflow_lease_failed",
    );
  });

  it("completes database work only with evidence returned by the real operation", async () => {
    const io = workflowIo("database_content");
    io.executeDatabase = vi
      .fn()
      .mockResolvedValue({ operation: "database_content_minimized", rows: 3 });
    await expect(runDeletionWorkflowStep(io, "account", "request-a")).resolves.toEqual({
      status: "completed",
      step: "database_content",
    });
    expect(io.complete).toHaveBeenCalledWith(
      "account",
      "request-a",
      "database_content",
      "claim-a",
      { operation: "database_content_minimized", rows: 3 },
    );
  });

  it("does not complete Storage after a partial or ambiguous provider failure", async () => {
    const io = workflowIo("storage");
    io.listStorage = vi
      .fn()
      .mockResolvedValue([{ bucket_id: "client-media", object_path: "owned/a.webp" }]);
    io.removeStorage = vi.fn().mockRejectedValue(new Error("storage unavailable"));
    await expect(runDeletionWorkflowStep(io, "account", "request-a")).rejects.toThrow(
      "storage unavailable",
    );
    expect(io.completeStorageObject).not.toHaveBeenCalled();
    expect(io.complete).not.toHaveBeenCalled();
    expect(io.fail).toHaveBeenCalledWith(
      "account",
      "request-a",
      "storage",
      "claim-a",
      "deletion_step_failed",
    );
  });

  it("requires provider-confirmed Auth deletion before completing the claim", async () => {
    const io = workflowIo("auth_delete");
    io.softDeleteAuthUser = vi.fn().mockRejectedValue(new Error("auth_soft_delete_failed"));
    await expect(runDeletionWorkflowStep(io, "account", "request-a")).rejects.toThrow(
      "auth_soft_delete_failed",
    );
    expect(io.complete).not.toHaveBeenCalled();
    expect(io.fail).toHaveBeenCalledWith(
      "account",
      "request-a",
      "auth_delete",
      "claim-a",
      "auth_soft_delete_failed",
    );
  });

  it("persists partial retention evidence without completing the fenced claim", async () => {
    const io = workflowIo("retention_minimization");
    io.executeRetentionMinimization = vi.fn().mockResolvedValue({
      operation: "retention_minimization_evaluated",
      completion_ready: false,
      minimized: ["admin_audit", "blocks"],
      protected: ["financial_records"],
    });

    await expect(runDeletionWorkflowStep(io, "account", "request-a")).resolves.toEqual({
      status: "blocked",
      step: "retention_minimization",
    });
    expect(io.executeRetentionMinimization).toHaveBeenCalledWith("request-a", "claim-a");
    expect(io.blockRetention).toHaveBeenCalledWith("request-a", "claim-a", {
      operation: "retention_minimization_evaluated",
      completion_ready: false,
      minimized: ["admin_audit", "blocks"],
      protected: ["financial_records"],
    });
    expect(io.complete).not.toHaveBeenCalled();
  });

  it("completes retention only when every required condition is resolved", async () => {
    const io = workflowIo("retention_minimization");
    io.executeRetentionMinimization = vi.fn().mockResolvedValue({
      operation: "retention_minimization_evaluated",
      completion_ready: true,
    });

    await expect(runDeletionWorkflowStep(io, "account", "request-a")).resolves.toEqual({
      status: "completed",
      step: "retention_minimization",
    });
    expect(io.blockRetention).not.toHaveBeenCalled();
    expect(io.complete).toHaveBeenCalledWith(
      "account",
      "request-a",
      "retention_minimization",
      "claim-a",
      {
        operation: "retention_minimization_evaluated",
        completion_ready: true,
      },
    );
  });

  it("does not complete retention work when the fenced RPC fails", async () => {
    const io = workflowIo("retention_minimization");
    io.executeRetentionMinimization = vi
      .fn()
      .mockRejectedValue(new Error("retention_minimization_failed"));

    await expect(runDeletionWorkflowStep(io, "account", "request-a")).rejects.toThrow(
      "retention_minimization_failed",
    );
    expect(io.complete).not.toHaveBeenCalled();
    expect(io.fail).toHaveBeenCalledWith(
      "account",
      "request-a",
      "retention_minimization",
      "claim-a",
      "retention_minimization_failed",
    );
  });
});

function workflowIo(stepName: string): DeletionWorkflowIo {
  return {
    claim: vi.fn().mockResolvedValue({
      request_id: "request-a",
      step_name: stepName,
      attempt_count: 1,
      claim_token: "claim-a",
      lease_expires_at: "later",
    }),
    executeDatabase: vi.fn(),
    listStorage: vi.fn().mockResolvedValue([]),
    authorizeStorageObject: vi.fn(),
    removeStorage: vi.fn(),
    storageObjectExists: vi.fn().mockResolvedValue(false),
    completeStorageObject: vi.fn(),
    summarizeStorage: vi
      .fn()
      .mockResolvedValue({ operation: "storage_objects_deleted", deleted_count: 0 }),
    executeRetentionMinimization: vi.fn(),
    blockRetention: vi.fn(),
    getAccountSubject: vi.fn().mockResolvedValue("user-a"),
    softDeleteAuthUser: vi.fn().mockResolvedValue(undefined),
    finalize: vi.fn().mockResolvedValue(undefined),
    complete: vi.fn().mockResolvedValue(undefined),
    fail: vi.fn().mockResolvedValue(undefined),
  };
}
