import { useCallback, useEffect, useRef } from "react";
import { useNavigate } from "@tanstack/react-router";
import { rolePath, useAuth } from "@/lib/auth";
import landing from "./landing.html?raw";
import { CloserLogin } from "./CloserLogin";
import { CloserRegistration } from "./CloserRegistration";

type Mode = "home" | "login" | "register";
const landingMarkup = { __html: landing };
let returnToTrigger: number | null = null;

export function CloserEntry({ mode }: { mode: Mode }) {
  const { user, role, loading } = useAuth();
  const enteringPanel = mode === "login" && !!user && (loading || !!role);
  const navigate = useNavigate();
  const shell = useRef<HTMLDivElement>(null);
  const modal = useRef<HTMLDivElement>(null);
  const go = useCallback(
    (to: "/" | "/login" | "/register") => {
      void navigate({ to, resetScroll: false });
    },
    [navigate],
  );

  useEffect(() => {
    if (!loading && user && role) void navigate({ to: rolePath(role), replace: true });
  }, [loading, user, role, navigate]);

  useEffect(() => {
    if (mode === "home") {
      if (returnToTrigger !== null) {
        shell.current
          ?.querySelectorAll<HTMLElement>("[data-start],[data-login]")
          [returnToTrigger]?.focus({ preventScroll: true });
        returnToTrigger = null;
      }
      return;
    }
    const previous = document.body.style.overflow;
    document.body.style.overflow = "hidden";
    const initialFocus = mode === "login" ? "#loginTitle, #loginTransition" : ".circle-button";
    modal.current?.querySelector<HTMLElement>(initialFocus)?.focus({ preventScroll: true });
    const keys = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !enteringPanel) {
        event.preventDefault();
        go("/");
        return;
      }
      if (event.key !== "Tab") return;
      const controls = modal.current?.querySelectorAll<HTMLElement>(
        "button:not(:disabled),a[href],input:not(:disabled),select:not(:disabled),[tabindex='0']",
      );
      if (!controls?.length) return;
      const first = controls[0],
        last = controls[controls.length - 1];
      if (event.shiftKey && document.activeElement === first) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault();
        first.focus();
      }
    };
    document.addEventListener("keydown", keys);
    return () => {
      document.body.style.overflow = previous;
      document.removeEventListener("keydown", keys);
    };
  }, [mode, go, enteringPanel]);

  return (
    <>
      <div
        ref={shell}
        inert={mode !== "home"}
        aria-hidden={mode !== "home" || undefined}
        onClick={(event) => {
          const control =
            event.target instanceof Element &&
            event.target.closest<HTMLElement>("[data-start],[data-login]");
          if (!control || !shell.current) return;
          event.preventDefault();
          returnToTrigger = Array.from(
            shell.current.querySelectorAll("[data-start],[data-login]"),
          ).indexOf(control);
          go(control.hasAttribute("data-start") ? "/register" : "/login");
        }}
      >
        <a className="closer-skip" href="#main-content">
          דלג לתוכן הראשי
        </a>
        <div dangerouslySetInnerHTML={landingMarkup} />
      </div>
      <div ref={modal}>
        {enteringPanel && (
          <div className="modal-backdrop open login-transition">
            <div className="login-card" id="loginTransition" role="status" tabIndex={-1}>
              פותחים את הפאנל…
            </div>
          </div>
        )}
        {mode === "login" && !enteringPanel && (
          <CloserLogin onClose={() => go("/")} onRegister={() => go("/register")} />
        )}
        {mode === "register" && (
          <CloserRegistration onClose={() => go("/")} onLogin={() => go("/login")} />
        )}
      </div>
    </>
  );
}
