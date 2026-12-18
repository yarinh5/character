import { useEffect, useRef, useState } from "react";
import { supabase } from "@/integrations/supabase/client";

export function CloserLogin({ onClose, onRegister }: { onClose(): void; onRegister(): void }) {
  const [hydrated, setHydrated] = useState(false);
  const [visible, setVisible] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [contact, setContact] = useState("");
  const pending = useRef(false);

  useEffect(() => {
    setHydrated(true);
    let alive = true;
    void supabase.rpc("get_public_support_contact").then(({ data, error }) => {
      if (alive && !error && typeof data === "string") setContact(data.trim());
    });
    return () => {
      alive = false;
    };
  }, []);

  async function signIn(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!hydrated || pending.current) return;
    const fields = new FormData(event.currentTarget);
    pending.current = true;
    setBusy(true);
    setError("");
    try {
      const { error } = await supabase.auth.signInWithPassword({
        email: String(fields.get("email")).trim(),
        password: String(fields.get("password")),
      });
      if (error)
        setError(
          error.message === "Invalid login credentials" ? "פרטי התחברות שגויים" : error.message,
        );
      // On success AuthProvider reads the real account role before the route changes.
    } catch {
      setError("לא ניתן להתחבר כרגע. נסו שוב.");
    } finally {
      pending.current = false;
      setBusy(false);
    }
  }

  return (
    <div
      className="modal-backdrop open"
      id="loginModal"
      onClick={(event) => {
        if (event.target === event.currentTarget) onClose();
      }}
    >
      <section className="login-card" role="dialog" aria-modal="true" aria-labelledby="loginTitle">
        <button
          className="circle-button login-close"
          id="closeLogin"
          aria-label="סגירה"
          onClick={onClose}
        >
          ×
        </button>
        <div className="brand login-brand">
          <span className="brand-mark">C</span>
          <span>Closer</span>
        </div>
        <span className="eyebrow static">ברוכים השבים</span>
        <h1 id="loginTitle" tabIndex={-1}>
          התחברות לחשבון
        </h1>
        <form method="post" onSubmit={signIn}>
          <label htmlFor="loginEmail">
            אימייל
            <input
              type="email"
              name="email"
              id="loginEmail"
              autoComplete="email"
              placeholder="name@example.com"
              required
              disabled={!hydrated}
            />
          </label>
          <label htmlFor="loginPassword">
            <span id="loginPasswordLabel">סיסמה</span>
            <span className="password-row">
              <input
                type={visible ? "text" : "password"}
                name="password"
                id="loginPassword"
                aria-labelledby="loginPasswordLabel"
                autoComplete="current-password"
                placeholder="••••••••"
                required
                disabled={!hydrated}
              />
              <button
                type="button"
                className="show-pass"
                aria-controls="loginPassword"
                aria-pressed={visible}
                onClick={() => setVisible(!visible)}
              >
                {visible ? "הסתרה" : "הצגה"}
              </button>
            </span>
          </label>
          {error && (
            <p role="alert" className="error-text">
              {error}
            </p>
          )}
          <button
            type="submit"
            className="button button-primary button-large full"
            id="loginSubmit"
            disabled={!hydrated || busy}
          >
            {busy ? "מתחבר…" : "התחברות"}
          </button>
        </form>
        <button className="button button-link full" id="switchToSignup" onClick={onRegister}>
          אין לי חשבון — להרשמה
        </button>
        <a className="field-help" href="/forgot-password">
          שכחת סיסמה?
        </a>
        {contact && (
          <p className="field-help">
            ערוץ התמיכה: <bdi>{contact}</bdi>
          </p>
        )}
      </section>
    </div>
  );
}
