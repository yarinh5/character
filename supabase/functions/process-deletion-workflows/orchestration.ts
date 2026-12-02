export type DeletionKind = "account" | "conversation";
export type DeletionClaim = {
  request_id: string;
  step_name: string;
  attempt_count: number;
  claim_token: string;
  lease_expires_at: string;
};
export type DeletionStorageObject = { bucket_id: string; object_path: string };

export type DeletionWorkflowIo = {
  claim(kind: DeletionKind, requestId: string): Promise<DeletionClaim | null>;
  beforeMutation?(kind: DeletionKind, requestId: string, claim: DeletionClaim): Promise<void>;
  beginMutation?(kind: DeletionKind, requestId: string, claim: DeletionClaim): Promise<void>;
  confirmMutation?(kind: DeletionKind, requestId: string): Promise<void>;
  executeDatabase(
    kind: DeletionKind,
    requestId: string,
    claimToken: string,
  ): Promise<Record<string, unknown>>;
  listStorage(
    kind: DeletionKind,
    requestId: string,
    claimToken: string,
  ): Promise<DeletionStorageObject[]>;
  authorizeStorageObject(
    kind: DeletionKind,
    requestId: string,
    claimToken: string,
    object: DeletionStorageObject,
  ): Promise<void>;
  removeStorage(bucketId: string, objectPath: string): Promise<void>;
  storageObjectExists(bucketId: string, objectPath: string): Promise<boolean>;
  completeStorageObject(
    kind: DeletionKind,
    requestId: string,
    claimToken: string,
    object: DeletionStorageObject,
  ): Promise<void>;
  summarizeStorage(
    kind: DeletionKind,
    requestId: string,
    claimToken: string,
  ): Promise<Record<string, unknown>>;
  executeRetentionMinimization(
    requestId: string,
    claimToken: string,
  ): Promise<Record<string, unknown>>;
  blockRetention(
    requestId: string,
    claimToken: string,
    evidence: Record<string, unknown>,
  ): Promise<void>;
  getAccountSubject(requestId: string, stepName: string, claimToken: string): Promise<string>;
  softDeleteAuthUser(userId: string): Promise<void>;
  finalize(kind: DeletionKind, requestId: string, claimToken: string): Promise<void>;
  complete(
    kind: DeletionKind,
    requestId: string,
    stepName: string,
    claimToken: string,
    evidence: Record<string, unknown>,
  ): Promise<void>;
  fail(
    kind: DeletionKind,
    requestId: string,
    stepName: string,
    claimToken: string,
    failureCode: string,
  ): Promise<void>;
};

function failureCode(error: unknown) {
  const code = error instanceof Error ? error.message : "deletion_step_failed";
  return /^[a-z0-9_]{3,120}$/.test(code) ? code : "deletion_step_failed";
}

export async function runDeletionWorkflowStep(
  io: DeletionWorkflowIo,
  kind: DeletionKind,
  requestId: string,
) {
  const claim = await io.claim(kind, requestId);
  if (!claim) return { status: "blocked_or_idle" as const, step: null };
  const checkLease = () => io.beforeMutation?.(kind, requestId, claim);
  let mutationUncertain = false;
  const mutate = async <T>(operation: () => Promise<T>) => {
    if (io.beginMutation) {
      mutationUncertain = true;
      await io.beginMutation(kind, requestId, claim);
    } else {
      await checkLease();
    }
    const result = await operation();
    await io.confirmMutation?.(kind, requestId);
    mutationUncertain = false;
    return result;
  };
  try {
    let evidence: Record<string, unknown>;
    if (claim.step_name === "session_revocation") {
      throw new Error("session_revocation_requires_verified_user_token");
    } else if (claim.step_name === "database_content") {
      evidence = await mutate(() => io.executeDatabase(kind, requestId, claim.claim_token));
    } else if (claim.step_name === "storage") {
      const objects = await io.listStorage(kind, requestId, claim.claim_token);
      for (const object of objects) {
        await io.authorizeStorageObject(kind, requestId, claim.claim_token, object);
        await mutate(async () => {
          await io.removeStorage(object.bucket_id, object.object_path);
          if (await io.storageObjectExists(object.bucket_id, object.object_path)) {
            throw new Error("storage_object_still_present");
          }
        });
        await checkLease();
        await io.completeStorageObject(kind, requestId, claim.claim_token, object);
      }
      evidence = await io.summarizeStorage(kind, requestId, claim.claim_token);
    } else if (claim.step_name === "retention_minimization") {
      if (kind !== "account") throw new Error("invalid_deletion_step");
      evidence = await mutate(() => io.executeRetentionMinimization(requestId, claim.claim_token));
      if (evidence.completion_ready !== true) {
        await io.blockRetention(requestId, claim.claim_token, evidence);
        return { status: "blocked" as const, step: claim.step_name };
      }
    } else if (claim.step_name === "auth_delete") {
      if (kind !== "account") throw new Error("invalid_deletion_step");
      const userId = await io.getAccountSubject(requestId, claim.step_name, claim.claim_token);
      await mutate(() => io.softDeleteAuthUser(userId));
      evidence = { operation: "supabase_auth_soft_delete", provider_confirmed: true };
    } else if (claim.step_name === "finalize") {
      await mutate(() => io.finalize(kind, requestId, claim.claim_token));
      return { status: "completed" as const, step: claim.step_name };
    } else {
      throw new Error("invalid_deletion_step");
    }
    await checkLease();
    await io.complete(kind, requestId, claim.step_name, claim.claim_token, evidence);
    return { status: "completed" as const, step: claim.step_name };
  } catch (error) {
    if (!mutationUncertain) {
      try {
        await io.fail(kind, requestId, claim.step_name, claim.claim_token, failureCode(error));
      } catch {
        // Preserve the primary operation failure.
      }
    }
    throw error;
  }
}
