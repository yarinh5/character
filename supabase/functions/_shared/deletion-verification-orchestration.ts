export type DeletionRequest = {
  id: string;
  status: string;
  requested_at: string;
};

type DeletionRetryRequest = DeletionRequest & { failure_code: string | null };

export type VerifiedIdentity = {
  id: string;
  email: string;
  emailConfirmed: boolean;
};

export type DeletionStepClaim = {
  request_id: string;
  step_name: string;
  attempt_count: number;
  claim_token: string;
  lease_expires_at: string;
};

export type VerificationIo = {
  randomToken(): string;
  sha256(value: string): Promise<string>;
  requestDeletion(idempotencyKey: string): Promise<DeletionRequest>;
  currentIdentity(): Promise<VerifiedIdentity>;
  prepareVerification(requestId: string, tokenHash: string, expiresAt: string): Promise<void>;
  sendMagicLink(email: string, redirectTo: string): Promise<void>;
  getRetryRequest(): Promise<DeletionRetryRequest | null>;
  prepareRetry(
    requestId: string,
    userId: string,
    tokenHash: string,
    expiresAt: string,
  ): Promise<void>;
  verifyAndClaimRevocation(
    requestId: string,
    tokenHash: string,
    userId: string,
  ): Promise<DeletionStepClaim | null>;
  authorizeRevocation(requestId: string, userId: string, claimToken: string): Promise<void>;
  revokeGlobalSessions(accessToken: string): Promise<void>;
  completeAccountStep(
    requestId: string,
    stepName: string,
    claimToken: string,
    evidence: Record<string, unknown>,
  ): Promise<void>;
  failAccountStep(
    requestId: string,
    stepName: string,
    claimToken: string,
    failureCode: string,
  ): Promise<void>;
  getDeletionStatus(): Promise<{ id: string; status: string }>;
  prepareCancellation(
    requestId: string,
    userId: string,
    tokenHash: string,
    expiresAt: string,
  ): Promise<void>;
  cancelDeletion(requestId: string, userId: string, tokenHash: string): Promise<void>;
};

type RequestVerificationIo = Pick<
  VerificationIo,
  | "randomToken"
  | "sha256"
  | "requestDeletion"
  | "currentIdentity"
  | "prepareVerification"
  | "sendMagicLink"
>;
type ConfirmVerificationIo = Pick<
  VerificationIo,
  | "sha256"
  | "currentIdentity"
  | "verifyAndClaimRevocation"
  | "authorizeRevocation"
  | "revokeGlobalSessions"
  | "completeAccountStep"
  | "failAccountStep"
>;
type RetryVerificationIo = Pick<
  VerificationIo,
  | "randomToken"
  | "sha256"
  | "currentIdentity"
  | "getRetryRequest"
  | "prepareRetry"
  | "sendMagicLink"
>;
type RequestCancellationIo = Pick<
  VerificationIo,
  | "randomToken"
  | "sha256"
  | "currentIdentity"
  | "getDeletionStatus"
  | "prepareCancellation"
  | "sendMagicLink"
>;
type ConfirmCancellationIo = Pick<VerificationIo, "sha256" | "currentIdentity" | "cancelDeletion">;

function addQuery(url: string, values: Record<string, string>) {
  const target = new URL(url);
  for (const [key, value] of Object.entries(values)) target.searchParams.set(key, value);
  return target.toString();
}

function expiry(minutes: number) {
  return new Date(Date.now() + minutes * 60_000).toISOString();
}

export async function requestAccountDeletionVerification(
  io: RequestVerificationIo,
  idempotencyKey: string,
  confirmRedirectUrl: string,
) {
  const request = await io.requestDeletion(idempotencyKey);
  if (request.status !== "awaiting_verification") {
    throw new Error("deletion_request_not_awaiting_verification");
  }
  const identity = await io.currentIdentity();
  if (!identity.emailConfirmed) throw new Error("verified_email_required");
  const token = io.randomToken();
  const tokenHash = await io.sha256(token);
  await io.prepareVerification(request.id, tokenHash, expiry(30));
  await io.sendMagicLink(
    identity.email,
    addQuery(confirmRedirectUrl, { request: request.id, token }),
  );
  return request;
}

export async function requestAccountDeletionRetry(
  io: RetryVerificationIo,
  requestId: string,
  confirmRedirectUrl: string,
): Promise<DeletionRequest> {
  const identity = await io.currentIdentity();
  if (!identity.emailConfirmed) throw new Error("verified_email_required");
  const request = await io.getRetryRequest();
  if (
    request?.id !== requestId ||
    request.status !== "cancellation_window" ||
    request.failure_code !== "auth_session_revocation_failed"
  ) {
    throw new Error("deletion_request_not_retryable");
  }
  const token = io.randomToken();
  await io.prepareRetry(request.id, identity.id, await io.sha256(token), expiry(30));
  await io.sendMagicLink(
    identity.email,
    addQuery(confirmRedirectUrl, { request: request.id, token }),
  );
  return { id: request.id, status: request.status, requested_at: request.requested_at };
}

export async function confirmAccountDeletion(
  io: ConfirmVerificationIo,
  requestId: string,
  token: string,
  accessToken: string,
) {
  const identity = await io.currentIdentity();
  if (!identity.emailConfirmed) throw new Error("verified_email_required");
  const tokenHash = await io.sha256(token);
  const claim = await io.verifyAndClaimRevocation(requestId, tokenHash, identity.id);
  if (
    !claim ||
    claim.request_id !== requestId ||
    claim.step_name !== "session_revocation" ||
    !claim.claim_token
  ) {
    throw new Error("session_revocation_claim_unavailable");
  }
  await io.authorizeRevocation(requestId, identity.id, claim.claim_token);
  try {
    await io.revokeGlobalSessions(accessToken);
  } catch (error) {
    try {
      await io.failAccountStep(
        requestId,
        claim.step_name,
        claim.claim_token,
        "auth_session_revocation_failed",
      );
    } catch {
      // The primary provider failure must remain the reported failure.
    }
    throw error;
  }
  await io.completeAccountStep(requestId, claim.step_name, claim.claim_token, {
    operation: "supabase_auth_global_signout",
    provider_confirmed: true,
  });
}

export async function requestAccountDeletionCancellation(
  io: RequestCancellationIo,
  cancelRedirectUrl: string,
) {
  const identity = await io.currentIdentity();
  if (!identity.emailConfirmed) throw new Error("verified_email_required");
  const request = await io.getDeletionStatus();
  if (request.status !== "cancellation_window") {
    throw new Error("deletion_request_not_cancellable");
  }
  const token = io.randomToken();
  const tokenHash = await io.sha256(token);
  await io.prepareCancellation(request.id, identity.id, tokenHash, expiry(30));
  await io.sendMagicLink(
    identity.email,
    addQuery(cancelRedirectUrl, { request: request.id, token }),
  );
  return request;
}

export async function confirmAccountDeletionCancellation(
  io: ConfirmCancellationIo,
  requestId: string,
  token: string,
) {
  const identity = await io.currentIdentity();
  await io.cancelDeletion(requestId, identity.id, await io.sha256(token));
}
