export function validRecoveryEvent(id: unknown, version: unknown): boolean {
  return (
    typeof id === "string" &&
    id.length === 36 &&
    /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(id) &&
    typeof version === "number" &&
    Number.isSafeInteger(version) &&
    version >= 1 &&
    version <= 2_147_483_647
  );
}

export function validRecoveryEvidenceHash(hash: unknown): hash is string {
  return typeof hash === "string" && hash.length === 64 && /^[a-f0-9]{64}$/.test(hash);
}

export function recoveryReleaseArguments(payload: {
  eventId?: unknown;
  eventVersion?: unknown;
  externalLockId?: unknown;
  releaseEvidenceHash?: unknown;
}) {
  if (
    !validRecoveryEvent(payload.eventId, payload.eventVersion) ||
    typeof payload.externalLockId !== "string" ||
    !payload.externalLockId ||
    !validRecoveryEvidenceHash(payload.releaseEvidenceHash)
  )
    return null;
  return {
    _event_id: payload.eventId,
    _event_version: payload.eventVersion,
    _external_lock_id: payload.externalLockId,
    _release_evidence_hash: payload.releaseEvidenceHash,
  };
}
