import { describe, expect, it } from "vitest";
import { browserPostHeaders } from "../../supabase/functions/_shared/browser-post";
import { clientMediaBrowserHeaders } from "../../supabase/functions/_shared/client-media-browser";
import { hasWorkerBearer } from "../../supabase/functions/_shared/worker-auth";
import { recoveryReleaseArguments } from "../../supabase/functions/process-restore-recovery/validation";

describe("browser media origins", () => {
  const approved = "https://app.example.test";
  const origins = `https://admin.example.test, ${approved}`;
  function check(origin: string | undefined, method: string, list: string | undefined) {
    const request = new Request("https://edge.example.test/functions/v1/media-view-url", {
      method,
      headers: origin === undefined ? {} : { Origin: origin },
    });
    return browserPostHeaders(request, list, "Authorization, Origin");
  }

  it("answers an allowed preflight and sets the same origin on its POST", () => {
    const preflight = check(approved, "OPTIONS", origins);
    expect(preflight).toBeInstanceOf(Response);
    expect((preflight as Response).status).toBe(204);
    const result = check(approved, "POST", origins);
    expect(result).toBeInstanceOf(Headers);
    for (const headers of [(preflight as Response).headers, result as Headers]) {
      expect(headers.get("Access-Control-Allow-Origin")).toBe(approved);
      expect(headers.get("Vary")).toBe("Authorization, Origin");
      expect(headers.get("Cache-Control")).toContain("no-store");
    }
  });

  it.each([
    [`${approved}.foreign.test`, origins],
    ["https://unlisted.example.test", undefined],
    ["null", "null"],
    ["", ""],
    [approved, "*"],
  ])("denies preflight and POST for a disallowed browser origin", (origin, list) => {
    for (const method of ["OPTIONS", "POST"]) {
      const denied = check(origin, method, list);
      expect(denied).toBeInstanceOf(Response);
      expect((denied as Response).status).toBe(403);
      expect((denied as Response).headers.has("Access-Control-Allow-Origin")).toBe(false);
    }
  });

  it("keeps non-browser POST callers on the regular bearer authorization path", () => {
    const headers = check(undefined, "POST", undefined);
    expect(headers).toBeInstanceOf(Headers);
    expect((headers as Headers).has("Access-Control-Allow-Origin")).toBe(false);
    expect((check(undefined, "OPTIONS", origins) as Response).status).toBe(403);
  });
});

describe("client image upload origins", () => {
  const loopback = "http://127.0.0.1:5173";
  const configured = "https://app.example.test";
  function check(origin: string, origins?: string) {
    return clientMediaBrowserHeaders(
      new Request("https://edge.example.test", {
        method: "OPTIONS",
        headers: { Origin: origin },
      }),
      origins,
    );
  }

  it.each([loopback, configured])("allows the exact local or configured origin: %s", (origin) => {
    const result = check(origin, origin === configured ? configured : undefined) as Response;
    expect(result.status).toBe(204);
    expect(result.headers.get("Access-Control-Allow-Origin")).toBe(origin);
  });

  it.each(["http://127.0.0.1:5174", "http://localhost:5173", "https://untrusted.example", "null"])(
    "rejects all other origins, including when the configured list has a wildcard: %s",
    (origin) => {
      const result = check(origin, "*") as Response;
      expect(result.status).toBe(403);
      expect(result.headers.has("Access-Control-Allow-Origin")).toBe(false);
    },
  );

  it("does not add the local exception to any other function", () => {
    const request = new Request("https://edge.example.test", {
      method: "OPTIONS",
      headers: { Origin: loopback },
    });
    expect((browserPostHeaders(request, undefined) as Response).status).toBe(403);
  });
});

describe("worker credentials", () => {
  it("accepts only the exact configured bearer, including for independently rotated workers", () => {
    const token = "synthetic-cleanup-token";
    expect(hasWorkerBearer(`Bearer ${token}`, token)).toBe(true);
    for (const [header, configured] of [
      [null, token],
      ["Bearer ", token],
      [`Basic ${token}`, token],
      ["Bearer synthetic-recovery-token", token],
      [`Bearer ${token}`, "synthetic-rotated-token"],
      [`Bearer ${token} `, token],
      [`Bearer ${token}`, undefined],
      ["Bearer ", ""],
    ] as const) {
      expect(hasWorkerBearer(header, configured)).toBe(false);
    }
  });
});

describe("signed recovery release arguments", () => {
  const eventId = "00000000-0000-4000-8000-000000be0010";
  const release = { eventId, eventVersion: 2, externalLockId: "fixture-lock" };
  const hash = "0123456789abcdef".repeat(4);

  it("passes only an exact lower-case SHA-256 digest, bound event, version and lock to the release RPC", () => {
    expect(recoveryReleaseArguments({ ...release, releaseEvidenceHash: hash })).toEqual({
      _event_id: eventId,
      _event_version: 2,
      _external_lock_id: "fixture-lock",
      _release_evidence_hash: hash,
    });
    for (const badEvidence of [
      undefined,
      null,
      1,
      "",
      hash.toUpperCase(),
      hash.slice(1),
      `${hash}\n`,
      "z".repeat(64),
    ]) {
      expect(recoveryReleaseArguments({ ...release, releaseEvidenceHash: badEvidence })).toBeNull();
    }
    for (const invalidBinding of [
      { eventId: null },
      { eventId: "invalid" },
      { eventVersion: 0 },
      { eventVersion: 2_147_483_648 },
      { externalLockId: null },
    ]) {
      expect(
        recoveryReleaseArguments({ ...release, ...invalidBinding, releaseEvidenceHash: hash }),
      ).toBeNull();
    }
  });
});
