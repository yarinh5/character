import { describe, expect, it, vi } from "vitest";

import {
  RegistrationFailure,
  registerClientWithDependencies,
  requireSignupEmailConfirmation,
} from "@/lib/registration.functions";

const request = {
  displayName: "לקוחה חדשה",
  email: " Client@Example.com ",
  password: "correct-horse-battery",
  ageConfirmed: true,
  termsAccepted: true,
  redirectUrl: "https://attacker.example/steal",
};

describe("registerClientWithDependencies", () => {
  it("uses a server-issued admission nonce and returns verification_pending", async () => {
    const issueAdmission = vi.fn().mockResolvedValue({
      allowed: true,
      admissionToken: "one-time-token",
      expiresAt: "2026-11-11T16:10:00.000Z",
    });
    const signUp = vi.fn().mockResolvedValue({ userId: "user-1" });

    await expect(
      registerClientWithDependencies(
        request,
        { issueAdmission, signUp },
        { emailVerificationRedirectUrl: "https://product.example/verify-email" },
      ),
    ).resolves.toEqual({ status: "verification_pending" });

    expect(issueAdmission).toHaveBeenCalledWith({
      email: "client@example.com",
      ageConfirmed: true,
      termsAccepted: true,
    });
    expect(signUp).toHaveBeenCalledWith({
      email: "client@example.com",
      password: request.password,
      redirectUrl: "https://product.example/verify-email",
      metadata: {
        display_name: request.displayName,
        registration_admission_token: "one-time-token",
      },
    });
  });

  it("rejects registration before Auth when the server redirect is not configured", async () => {
    const issueAdmission = vi.fn().mockResolvedValue({
      allowed: true,
      admissionToken: "one-time-token",
      expiresAt: "2026-11-11T16:10:00.000Z",
    });
    const signUp = vi.fn();

    await expect(
      registerClientWithDependencies(request, { issueAdmission, signUp }, null),
    ).rejects.toMatchObject({ code: "registration_email_not_configured" });
    expect(issueAdmission).not.toHaveBeenCalled();
    expect(signUp).not.toHaveBeenCalled();
  });

  it("does not call Auth when registrations are paused", async () => {
    const issueAdmission = vi.fn().mockResolvedValue({
      allowed: false,
      reason: "registration_paused",
    });
    const signUp = vi.fn();

    await expect(
      registerClientWithDependencies(
        request,
        { issueAdmission, signUp },
        {
          emailVerificationRedirectUrl: "https://product.example/verify-email",
        },
      ),
    ).rejects.toMatchObject({ code: "registration_paused" });
    expect(signUp).not.toHaveBeenCalled();
  });

  it("does not call Auth after a bounded registration-rate denial", async () => {
    const issueAdmission = vi.fn().mockResolvedValue({
      allowed: false,
      reason: "registration_rate_limited",
      retryAfterSeconds: 600,
    });
    const signUp = vi.fn();

    await expect(
      registerClientWithDependencies(
        request,
        { issueAdmission, signUp },
        {
          emailVerificationRedirectUrl: "https://product.example/verify-email",
        },
      ),
    ).rejects.toMatchObject({ code: "registration_rate_limited" });
    expect(signUp).not.toHaveBeenCalled();
  });

  it("preserves an Auth failure without reporting false success", async () => {
    const issueAdmission = vi.fn().mockResolvedValue({
      allowed: true,
      admissionToken: "one-time-token",
      expiresAt: "2026-11-11T16:10:00.000Z",
    });
    const signUp = vi.fn().mockRejectedValue(new RegistrationFailure("auth_failed"));

    await expect(
      registerClientWithDependencies(
        request,
        { issueAdmission, signUp },
        {
          emailVerificationRedirectUrl: "https://product.example/verify-email",
        },
      ),
    ).rejects.toMatchObject({ code: "auth_failed" });
  });

  it("rejects missing declarations before issuing an admission", async () => {
    const issueAdmission = vi.fn();
    const signUp = vi.fn();

    await expect(
      registerClientWithDependencies(
        { ...request, ageConfirmed: false },
        { issueAdmission, signUp },
      ),
    ).rejects.toMatchObject({ code: "eligibility_declaration_required" });
    expect(issueAdmission).not.toHaveBeenCalled();
    expect(signUp).not.toHaveBeenCalled();
  });
});

describe("signup email policy", () => {
  const trusted = {
    SUPABASE_URL: "https://project.example.test",
    SUPABASE_PUBLISHABLE_KEY: "public",
  };

  it("accepts an Auth service that requires email confirmation", async () => {
    const response = Response.json({
      mailer_autoconfirm: false,
      external: { email: true },
      disable_signup: false,
    });
    const get = vi.fn().mockResolvedValue(response);
    await expect(requireSignupEmailConfirmation(trusted, get)).resolves.toBeUndefined();
    expect(get).toHaveBeenCalledWith(
      "https://project.example.test/auth/v1/settings",
      expect.objectContaining({
        headers: { apikey: "public" },
        redirect: "manual",
      }),
    );
  });

  it("rejects an Auth settings redirect without following it or reading its body", async () => {
    const redirect = Response.json(
      { mailer_autoconfirm: false, external: { email: true } },
      { status: 307, headers: { location: "https://other.example.test/settings" } },
    );
    const get = vi.fn().mockResolvedValue(redirect);
    await expect(requireSignupEmailConfirmation(trusted, get)).rejects.toMatchObject({
      code: "registration_unavailable",
    });
    expect(get).toHaveBeenCalledOnce();
    expect(redirect.bodyUsed).toBe(false);
  });

  it.each([true, undefined])(
    "blocks when confirmation is automatic or unknown (%s)",
    async (mode) => {
      const response = Response.json({
        mailer_autoconfirm: mode,
        external: { email: true },
        disable_signup: false,
      });
      const get = vi.fn().mockResolvedValue(response);
      await expect(requireSignupEmailConfirmation(trusted, get)).rejects.toMatchObject({
        code: "registration_email_not_configured",
      });
    },
  );

  it("keeps an upstream outage distinct from an email policy mismatch", async () => {
    await expect(
      requireSignupEmailConfirmation(
        trusted,
        vi.fn().mockResolvedValue(new Response(null, { status: 503 })),
      ),
    ).rejects.toMatchObject({ code: "registration_unavailable" });
  });
});
