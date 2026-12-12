import { useQueryClient } from "@tanstack/react-query";
import { useServerFn } from "@tanstack/react-start";
import { useEffect, useRef, useState, type FormEvent, type ReactNode } from "react";
import { flushSync } from "react-dom";
import { z } from "zod";
import { useAuth } from "@/lib/auth";
import { registerClient } from "@/lib/registration.functions";

const steps = [
  [
    "נתחיל בהיכרות קטנה",
    "איך תרצה/י להגדיר את עצמך?",
    "הבחירה היא להיכרות כאן בלבד ולא תישמר בפרופיל.",
  ],
  [
    "העדפה",
    "עם מי היית רוצה לדבר?",
    "הבחירה כאן לא נשמרת. את העדפות הפרופיל מגדירים לאחר ההתחברות.",
  ],
  ["18+ בלבד", "מה תאריך הלידה שלך?", "השירות מיועד למשתמשים בני 18 ומעלה."],
  ["כמעט שם", "איך אפשר לקרוא לך?", "זה השם שיופיע בפרופיל שלך."],
  [
    "עוד רגע מתחילים",
    "יצירת החשבון שלך",
    "לאחר ההרשמה יש לאמת את כתובת האימייל ולהשלים את הפרופיל.",
  ],
  [
    "הבקשה התקבלה",
    "החשבון ממתין לאימות",
    "בדקו את האימייל כדי לאמת את החשבון. לאחר מכן אפשר להתחבר ולהשלים את הפרופיל.",
  ],
] as const;

const genders = [
  ["male", "👨", "גבר"],
  ["female", "👩", "אישה"],
] as const;
const interests = [
  ["women", "👩", "נשים"],
  ["men", "👨", "גברים"],
  ["all", "✨", "כולם"],
] as const;
const dateFields = [
  ["dobDay", "יום", "DD", "bday-day"],
  ["dobMonth", "חודש", "MM", "bday-month"],
  ["dobYear", "שנה", "YYYY", "bday-year"],
] as const;
const emptyDraft = {
  gender: "",
  interestedIn: "",
  dobDay: "",
  dobMonth: "",
  dobYear: "",
  displayName: "",
  email: "",
  legalCheck: false,
  disclosureCheck: false,
};
type Draft = typeof emptyDraft;
type Field = "dobDay" | "displayName" | "email" | "password" | "legalCheck" | "disclosureCheck";
type Errors = Partial<Record<Field, string>>;
const emailSchema = z.string().email().max(255);
const unavailable = "לא ניתן להשלים את ההרשמה כעת. אפשר לנסות שוב.";
const resumeKey = ["closer-registration", "anonymous-step"] as const;

function StepContent({
  step,
  onSubmit,
  children,
}: {
  step: number;
  onSubmit: (event: FormEvent<HTMLFormElement>) => void;
  children: ReactNode;
}) {
  if (step >= 3 && step <= 5) {
    return (
      <form
        id="onboardingContent"
        className="onboarding-content"
        method="post"
        noValidate
        onSubmit={onSubmit}
      >
        {children}
      </form>
    );
  }
  return (
    <div
      id="onboardingContent"
      className={step === 6 ? "onboarding-content success-wrap" : "onboarding-content"}
    >
      {children}
    </div>
  );
}

function birthDateError({ dobDay, dobMonth, dobYear }: Draft) {
  const invalid = "נא להזין תאריך לידה תקין.";
  if (!/^\d{1,2}$/.test(dobDay) || !/^\d{1,2}$/.test(dobMonth) || !/^\d{4}$/.test(dobYear))
    return invalid;
  const day = Number(dobDay),
    month = Number(dobMonth),
    year = Number(dobYear);
  const date = new Date(year, month - 1, day);
  if (date.getFullYear() !== year || date.getMonth() !== month - 1 || date.getDate() !== day)
    return invalid;
  const today = new Date();
  const beforeBirthday =
    today.getMonth() < date.getMonth() ||
    (today.getMonth() === date.getMonth() && today.getDate() < day);
  const age = today.getFullYear() - year - Number(beforeBirthday);
  if (age < 0 || age > 110) return invalid;
  return age < 18 ? "השירות מיועד למשתמשים בני 18 ומעלה." : undefined;
}

function failureMessage(error: unknown) {
  const codes =
    error && typeof error === "object"
      ? ["code" in error && error.code, "message" in error && error.message]
      : [error];
  if (codes.includes("registration_paused")) return "ההרשמה מושהית כעת. אפשר לנסות שוב מאוחר יותר.";
  if (codes.includes("registration_rate_limited"))
    return "בוצעו יותר מדי ניסיונות. יש להמתין ולנסות שוב.";
  if (codes.includes("registration_email_not_configured"))
    return "אימות המייל אינו זמין באתר כרגע. אין צורך לשנות את המייל או את הסיסמה.";
  if (codes.includes("already_registered")) return "כתובת אימייל זו כבר רשומה.";
  return unavailable;
}

export function CloserRegistration({
  onClose,
  onLogin,
}: {
  onClose: () => void;
  onLogin: () => void;
}) {
  const register = useServerFn(registerClient);
  const client = useQueryClient();
  const { user, loading } = useAuth();
  // A draft belongs to this open modal only; the prototype's stored step is not an admission result.
  const [draft, setDraft] = useState(emptyDraft);
  const [step, setStep] = useState(1);
  const [errors, setErrors] = useState<Errors>({});
  const [serverError, setServerError] = useState("");
  const [showPassword, setShowPassword] = useState(false);
  const [hydrated, setHydrated] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const inFlight = useRef(false);
  const advanceTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const title = useRef<HTMLHeadingElement>(null);
  const previousStep = useRef(step);

  useEffect(() => {
    if (loading || user) return;
    const resume = client.getQueryData(resumeKey);
    client.removeQueries({ queryKey: resumeKey, exact: true });
    if (resume === 2 || resume === 3) setStep(resume);
  }, [client, loading, user]);

  function close() {
    clearTimeout(advanceTimer.current);
    // AuthProvider clears this in-memory cache on identity changes. Never store field values.
    if (!loading && !user && !inFlight.current && step > 1 && step < 6) {
      client.setQueryData(resumeKey, Math.min(step, 3));
    }
    onClose();
  }

  useEffect(() => {
    setHydrated(true);
    return () => clearTimeout(advanceTimer.current);
  }, []);
  useEffect(() => {
    if (step !== previousStep.current) title.current?.focus();
    previousStep.current = step;
  }, [step]);

  function move(next: number) {
    clearTimeout(advanceTimer.current);
    setErrors({});
    setServerError("");
    setShowPassword(false);
    setStep(next);
  }

  function clearError(field: Field) {
    setErrors((current) => (current[field] ? { ...current, [field]: undefined } : current));
    setServerError("");
  }

  function change<K extends keyof Draft>(field: K, value: Draft[K]) {
    setDraft((current) => ({ ...current, [field]: value }));
  }

  function choose(value: string) {
    change(step === 1 ? "gender" : "interestedIn", value);
    clearTimeout(advanceTimer.current);
    advanceTimer.current = setTimeout(() => move(step + 1), 120);
  }

  function invalid(field: Field, description: string) {
    return {
      "aria-invalid": errors[field] ? true : undefined,
      "aria-describedby": errors[field] ? description : undefined,
    };
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (inFlight.current) return;
    const form = event.currentTarget;
    const issues: Errors = {};
    const displayName = draft.displayName.trim();
    const email = draft.email.trim().toLowerCase();
    // Leave the password in the native control: back, close, and success discard it.
    const password = String(new FormData(form).get("password") ?? "");
    if (step === 3) {
      const issue = birthDateError(draft);
      if (issue) issues.dobDay = issue;
    } else if (step === 4) {
      if (displayName.length < 2 || displayName.length > 40)
        issues.displayName = "נא להזין שם או כינוי באורך 2–40 תווים.";
    } else if (step === 5) {
      if (!emailSchema.safeParse(email).success)
        issues.email = "נא להזין כתובת אימייל תקינה באורך עד 255 תווים.";
      if (password.length < 8 || password.length > 72)
        issues.password = "הסיסמה צריכה להכיל 8–72 תווים.";
      if (!draft.legalCheck)
        issues.legalCheck = "יש לאשר גיל 18 ומעלה, את תנאי השימוש ואת מדיניות הפרטיות.";
      if (!draft.disclosureCheck) issues.disclosureCheck = "יש לאשר את גילוי השירות כדי להמשיך.";
    } else return;
    const first = Object.keys(issues)[0];
    if (first) {
      flushSync(() => setErrors(issues));
      const input = form.elements.namedItem(first);
      if (input instanceof HTMLElement) input.focus();
      return;
    }
    if (step < 5) {
      move(step + 1);
      return;
    }
    inFlight.current = true;
    setSubmitting(true);
    setServerError("");
    try {
      const response = await register({
        data: { displayName, email, password, ageConfirmed: true, termsAccepted: true },
      });
      if (response?.status !== "verification_pending") {
        setServerError(unavailable);
        return;
      }
      setDraft(emptyDraft);
      move(6);
    } catch (error) {
      setServerError(failureMessage(error));
    } finally {
      inFlight.current = false;
      setSubmitting(false);
    }
  }

  const [kicker, heading, lead] = steps[step - 1];
  const visibleStep = Math.min(step, 5);
  const progress = step === 6 ? "ממתין לאימות" : `שלב ${step} מתוך 5`;
  const isForm = step >= 3 && step <= 5;
  return (
    <div
      id="onboardingModal"
      className="modal-backdrop open"
      dir="rtl"
      onClick={(e) => {
        if (e.target === e.currentTarget) close();
      }}
      onKeyDown={(e) => {
        if (e.key === "Escape" && !e.defaultPrevented) {
          e.stopPropagation();
          close();
        }
      }}
    >
      <section
        className="onboarding-shell"
        role="dialog"
        aria-modal="true"
        aria-labelledby="onboardingTitle"
      >
        <div className="onboarding-topbar">
          <button
            type="button"
            className="circle-button"
            id="closeOnboarding"
            aria-label="סגירה"
            onClick={close}
          >
            ×
          </button>
          <div className="progress-wrap">
            <div
              className="progress-bar"
              role="progressbar"
              aria-label="התקדמות בהרשמה"
              aria-valuemin={0}
              aria-valuemax={5}
              aria-valuenow={visibleStep}
              aria-valuetext={progress}
            >
              <div id="progressFill" style={{ width: `${visibleStep * 20}%` }} />
            </div>
            <span id="progressLabel">{progress}</span>
          </div>
          <span className="brand compact" aria-hidden="true">
            <span className="brand-mark">C</span>
          </span>
        </div>
        <StepContent key={step} step={step} onSubmit={submit}>
          {step === 6 && (
            <div className="success-orb" aria-hidden="true">
              ✓
            </div>
          )}
          <div className="step-kicker">{kicker}</div>
          <h2 id="onboardingTitle" ref={title} tabIndex={-1}>
            {heading}
          </h2>
          <p className="lead">{lead}</p>
          {step <= 2 && (
            <div className={step === 1 ? "option-grid" : "option-grid three"}>
              {(step === 1 ? genders : interests).map(([value, emoji, label]) => {
                const selected = (step === 1 ? draft.gender : draft.interestedIn) === value;
                return (
                  <button
                    key={value}
                    type="button"
                    className={`option-card${selected ? " selected" : ""}`}
                    disabled={!hydrated}
                    data-gender={step === 1 ? value : undefined}
                    data-interest={step === 2 ? value : undefined}
                    aria-pressed={selected}
                    onClick={() => choose(value)}
                  >
                    <span className="option-emoji" aria-hidden="true">
                      {emoji}
                    </span>
                    <strong>{label}</strong>
                  </button>
                );
              })}
            </div>
          )}
          {step === 3 && (
            <>
              <div className="form-row">
                {dateFields.map(([field, label, placeholder, autoComplete]) => (
                  <div className="form-group" key={field}>
                    <label htmlFor={field}>{label}</label>
                    <input
                      className="input"
                      id={field}
                      name={field}
                      inputMode="numeric"
                      dir="ltr"
                      autoComplete={autoComplete}
                      maxLength={placeholder.length}
                      placeholder={placeholder}
                      required
                      value={draft[field]}
                      onChange={(e) => {
                        change(field, e.target.value);
                        clearError("dobDay");
                      }}
                      {...invalid("dobDay", "dobError")}
                    />
                  </div>
                ))}
              </div>
              <div id="dobError" className="error-text" aria-live="polite">
                {errors.dobDay}
              </div>
            </>
          )}
          {step === 4 && (
            <div className="form-group">
              <label htmlFor="displayName">שם / כינוי</label>
              <input
                className="input"
                id="displayName"
                name="displayName"
                autoComplete="nickname"
                maxLength={40}
                required
                placeholder="למשל: ירין"
                value={draft.displayName}
                onChange={(e) => {
                  change("displayName", e.target.value);
                  clearError("displayName");
                }}
                {...invalid("displayName", "nameError")}
              />
              <span className="field-help">2–40 תווים.</span>
              <div className="error-text" id="nameError" aria-live="polite">
                {errors.displayName}
              </div>
            </div>
          )}
          {step === 5 && (
            <>
              <div className="form-group">
                <label htmlFor="email">אימייל</label>
                <input
                  className="input"
                  id="email"
                  name="email"
                  type="email"
                  dir="ltr"
                  autoComplete="email"
                  placeholder="name@example.com"
                  required
                  maxLength={255}
                  disabled={submitting}
                  value={draft.email}
                  onChange={(e) => {
                    change("email", e.target.value);
                    clearError("email");
                  }}
                  {...invalid("email", "emailError")}
                />
              </div>
              <div className="form-group">
                <label htmlFor="password">סיסמה</label>
                <div className="password-row">
                  <input
                    className="input"
                    id="password"
                    name="password"
                    type={showPassword ? "text" : "password"}
                    dir="ltr"
                    autoComplete="new-password"
                    placeholder="לפחות 8 תווים"
                    minLength={8}
                    maxLength={72}
                    required
                    disabled={submitting}
                    onChange={() => clearError("password")}
                    {...invalid("password", "passwordError")}
                  />
                  <button
                    type="button"
                    className="show-pass"
                    id="toggleSignupPassword"
                    aria-controls="password"
                    disabled={submitting}
                    onClick={() => setShowPassword(!showPassword)}
                  >
                    {showPassword ? "הסתרה" : "הצגה"}
                  </button>
                </div>
                <span className="field-help">8–72 תווים.</span>
              </div>
              <label className="check-row">
                <input
                  type="checkbox"
                  id="legalCheck"
                  name="legalCheck"
                  required
                  disabled={submitting}
                  checked={draft.legalCheck}
                  onChange={(e) => {
                    change("legalCheck", e.target.checked);
                    clearError("legalCheck");
                  }}
                  {...invalid("legalCheck", "legalCheckError")}
                />
                <span>
                  אני בן/בת 18 ומעלה ומאשר/ת את{" "}
                  <a href="/terms" target="_blank" rel="noreferrer">
                    תנאי השימוש
                  </a>{" "}
                  ואת{" "}
                  <a href="/privacy" target="_blank" rel="noreferrer">
                    מדיניות הפרטיות
                  </a>
                  .
                </span>
              </label>
              <label className="check-row">
                <input
                  type="checkbox"
                  id="disclosureCheck"
                  name="disclosureCheck"
                  required
                  disabled={submitting}
                  checked={draft.disclosureCheck}
                  onChange={(e) => {
                    change("disclosureCheck", e.target.checked);
                    clearError("disclosureCheck");
                  }}
                  {...invalid("disclosureCheck", "disclosureCheckError")}
                />
                <span>
                  הבנתי שהשירות עשוי לכלול דמויות המופעלות במסגרת הפלטפורמה ושפעולות מסוימות עשויות
                  להשתמש בקרדיטים.
                </span>
              </label>
              <label className="check-row">
                <input
                  type="checkbox"
                  id="marketingCheck"
                  disabled
                  aria-describedby="marketingUnavailable"
                />
                <span>אשמח לקבל עדכונים והטבות במייל (אופציונלי).</span>
              </label>
              <span className="field-help" id="marketingUnavailable">
                ההרשמה לעדכונים אינה זמינה כרגע.
              </span>
              <div className="error-text" id="accountError">
                {Object.entries(errors).map(
                  ([field, message]) =>
                    message && (
                      <div key={field} id={`${field}Error`}>
                        {message}
                      </div>
                    ),
                )}
                {serverError && <div role="alert">{serverError}</div>}
              </div>
            </>
          )}
          {step > 1 && step < 6 && (
            <div className="step-actions">
              <button
                type="button"
                className="back-step"
                data-back=""
                onClick={() => move(step - 1)}
                disabled={submitting}
              >
                → חזרה
              </button>
              {isForm && (
                <button
                  type="submit"
                  className="button button-primary button-large"
                  id={step === 3 ? "dobNext" : step === 4 ? "nameNext" : "createAccount"}
                  disabled={submitting}
                >
                  {step < 5 ? "המשך" : submitting ? "יוצרים חשבון…" : "יצירת החשבון שלי"}
                </button>
              )}
            </div>
          )}
          {step === 6 && (
            <button type="button" className="button button-primary button-large" onClick={onLogin}>
              להתחברות ←
            </button>
          )}
        </StepContent>
      </section>
    </div>
  );
}
