import { describe, expect, it, vi } from "vitest";
import {
  runRestoreDeletionReplay,
  type ReplayClaim,
} from "../../supabase/functions/process-restore-recovery/replay";

const claim: ReplayClaim = {
  request_kind: "conversation",
  request_id: "request",
  claim_token: "lease",
};
const io = () => ({
  claim: vi.fn<() => Promise<ReplayClaim | null>>().mockResolvedValue(claim),
  runStep: vi.fn<Parameters<typeof runRestoreDeletionReplay>[0]["runStep"]>(),
  complete: vi.fn<() => Promise<void>>().mockResolvedValue(),
  fail: vi.fn<() => Promise<void>>().mockResolvedValue(),
});

describe("restore deletion replay", () => {
  it("leaves an empty queue idle without starting the worker", async () => {
    const adapter = io();
    adapter.claim.mockResolvedValueOnce(null);
    await expect(runRestoreDeletionReplay(adapter)).resolves.toEqual({ status: "idle" });
    expect(adapter.runStep).not.toHaveBeenCalled();
    expect(adapter.complete).not.toHaveBeenCalled();
  });

  it("runs one claimed request through the ordinary stages and verifies completion", async () => {
    const adapter = io();
    adapter.runStep
      .mockResolvedValueOnce({ status: "completed", step: "database_content" })
      .mockResolvedValueOnce({ status: "completed", step: "storage" })
      .mockResolvedValueOnce({ status: "completed", step: "finalize" });
    await expect(runRestoreDeletionReplay(adapter)).resolves.toEqual({ status: "replayed" });
    expect(adapter.claim).toHaveBeenCalledTimes(1);
    expect(adapter.runStep.mock.calls).toEqual([[claim], [claim], [claim]]);
    expect(adapter.complete).toHaveBeenCalledExactlyOnceWith(claim);
    expect(adapter.fail).not.toHaveBeenCalled();
  });

  it("stops on a retention block without marking completion", async () => {
    const adapter = io();
    adapter.runStep.mockResolvedValueOnce({ status: "blocked", step: "retention_minimization" });
    await expect(runRestoreDeletionReplay(adapter)).rejects.toThrow(
      "recovery_deletion_workflow_blocked",
    );
    expect(adapter.runStep).toHaveBeenCalledTimes(1);
    expect(adapter.complete).not.toHaveBeenCalled();
    expect(adapter.fail).toHaveBeenCalledExactlyOnceWith(
      claim,
      "recovery_deletion_workflow_blocked",
    );
  });

  it("resolves a lost finalize response only if SQL verifies completion on the idle retry", async () => {
    const adapter = io();
    adapter.runStep.mockResolvedValue({ status: "blocked_or_idle", step: null });
    adapter.complete.mockRejectedValueOnce(new Error("workflow_incomplete"));
    await expect(runRestoreDeletionReplay(adapter)).rejects.toThrow("workflow_incomplete");
    expect(adapter.fail).toHaveBeenCalledExactlyOnceWith(claim, "workflow_incomplete");
    await expect(runRestoreDeletionReplay(adapter)).resolves.toEqual({ status: "replayed" });
    expect(adapter.runStep).toHaveBeenCalledTimes(2);
  });

  it("bounds work and preserves the primary failure if recording it fails", async () => {
    const adapter = io();
    adapter.runStep.mockResolvedValue({ status: "completed", step: "database_content" });
    adapter.fail.mockRejectedValueOnce(new Error("lease_lost"));
    await expect(runRestoreDeletionReplay(adapter)).rejects.toThrow(
      "recovery_deletion_step_budget_exhausted",
    );
    expect(adapter.runStep).toHaveBeenCalledTimes(3);
    expect(adapter.complete).not.toHaveBeenCalled();
  });
});
