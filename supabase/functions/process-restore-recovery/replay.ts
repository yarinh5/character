import type { DeletionKind } from "../process-deletion-workflows/orchestration.ts";

export type ReplayClaim = {
  request_kind: DeletionKind;
  request_id: string;
  claim_token: string;
};

type WorkerStep =
  { status: "completed" | "blocked"; step: string } | { status: "blocked_or_idle"; step: null };

type ReplayIo = {
  claim(): Promise<ReplayClaim | null>;
  runStep(claim: ReplayClaim): Promise<WorkerStep>;
  complete(claim: ReplayClaim): Promise<void>;
  fail(claim: ReplayClaim, failureCode: string): Promise<void>;
};

export async function runRestoreDeletionReplay(io: ReplayIo) {
  const claim = await io.claim();
  if (!claim) return { status: "idle" as const };

  try {
    const maxSteps = claim.request_kind === "account" ? 6 : 3;
    for (let index = 0; index < maxSteps; index += 1) {
      const result = await io.runStep(claim);
      if (result.status === "blocked") throw new Error("recovery_deletion_workflow_blocked");
      if (result.status === "blocked_or_idle" || result.step === "finalize") {
        // An idle retry may follow a lost finalize response. SQL verifies both
        // the ordinary workflow and the authoritative receipt before accepting it.
        await io.complete(claim);
        return { status: "replayed" as const };
      }
    }
    throw new Error("recovery_deletion_step_budget_exhausted");
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const code = /^[a-z0-9_]{3,120}$/.test(message) ? message : "recovery_deletion_replay_failed";
    try {
      await io.fail(claim, code);
    } catch {
      // A lost or superseded claim must not mask the primary failure.
    }
    if (code === message) throw error;
    throw new Error(code);
  }
}
