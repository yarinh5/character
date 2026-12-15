import type { ComponentType } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fireEvent, render, screen, within } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";

const io = vi.hoisted(() => ({
  navigate: vi.fn(),
  rpc: vi.fn().mockResolvedValue({ data: null, error: null }),
  signIn: vi.fn(),
  auth: { user: null as null | { id: string }, role: null as null | string, loading: false },
}));
vi.mock("@tanstack/react-router", () => ({
  createFileRoute: () => (options: unknown) => options,
  useNavigate: () => io.navigate,
}));
vi.mock("@/lib/auth", async (load) => ({
  ...(await load<typeof import("@/lib/auth")>()),
  useAuth: () => io.auth,
}));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: { rpc: io.rpc, auth: { signInWithPassword: io.signIn } },
}));
import { Route as LandingRoute } from "@/routes/index";
import { Route as LoginRoute } from "@/routes/login";

const LandingPage = (LandingRoute as unknown as { component: ComponentType }).component;
const LoginPage = (LoginRoute as unknown as { component: ComponentType }).component;
beforeEach(() => {
  io.auth = { user: null, role: null, loading: false };
});

describe("public entry-page semantics", () => {
  it("serves the original RTL hero, gradient, cards and native FAQ; public CTAs use the real routes", () => {
    render(<LandingPage />);
    expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("מתחילות כאן.");
    expect(document.querySelectorAll("#charactersPreview .character-card")).toHaveLength(4);
    expect(document.querySelectorAll("#faq details")).toHaveLength(4);
    for (const button of document.querySelectorAll<HTMLButtonElement>(
      "[data-start],[data-login]",
    )) {
      expect(button.form?.getAttribute("action")).toBe(
        button.hasAttribute("data-start") ? "/register" : "/login",
      );
    }
    const css = readFileSync(resolve(process.cwd(), "public/closer/styles.css"), "utf8");
    expect(css).toMatch(/\.hero h1 span\s*\{[^}]*background:\s*linear-gradient/);
    expect(css).toMatch(/@keyframes float\s*\{/);
    fireEvent.click(screen.getAllByRole("button", { name: "לפתיחת שיחה" })[1]);
    expect(io.navigate).toHaveBeenLastCalledWith({ to: "/register", resetScroll: false });
    fireEvent.click(screen.getByRole("button", { name: "כבר יש לי חשבון" }));
    expect(io.navigate).toHaveBeenLastCalledWith({ to: "/login", resetScroll: false });
    for (const path of ["/terms", "/privacy", "/service"])
      expect(document.querySelector(`a[href="${path}"]`)).toBeTruthy();
  });

  it("preserves the keyboard skip target and isolates the landing background when login opens", () => {
    const home = render(<LandingPage />);
    expect(screen.getByRole("link", { name: "דלג לתוכן הראשי" })).toHaveAttribute(
      "href",
      "#main-content",
    );
    expect(document.getElementById("main-content")).toMatchObject({
      tagName: "MAIN",
      tabIndex: -1,
    });
    home.unmount();
    render(<LoginPage />);
    expect(document.querySelector("main")?.closest("[inert]")).not.toBeNull();
    expect(screen.getByRole("dialog", { name: "התחברות לחשבון" })).toBeInTheDocument();
    expect(screen.getByRole("heading", { level: 1, name: "התחברות לחשבון" })).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "שכחת סיסמה?" })).toHaveAttribute(
      "href",
      "/forgot-password",
    );
    fireEvent.keyDown(document, { key: "Escape" });
    expect(io.navigate).toHaveBeenCalledWith({ to: "/", resetScroll: false });
  });

  it("focuses the login heading and closes only for a click outside the card or on close", () => {
    render(<LoginPage />);
    const dialog = screen.getByRole("dialog");
    expect(within(dialog).getByRole("heading")).toHaveFocus();
    const email = within(dialog).getByLabelText("אימייל");
    fireEvent.change(email, { target: { value: "draft@example.test" } });
    fireEvent.click(email);
    expect(io.navigate).not.toHaveBeenCalled();
    expect(email).toHaveValue("draft@example.test");
    fireEvent.click(dialog.parentElement!);
    expect(io.navigate).toHaveBeenCalledWith({ to: "/", resetScroll: false });
    io.navigate.mockClear();
    fireEvent.click(within(dialog).getByRole("button", { name: "סגירה" }));
    expect(io.navigate).toHaveBeenCalledWith({ to: "/", resetScroll: false });
  });

  it("does not permit a credential submission before hydration", () => {
    const root = document.createElement("div");
    root.innerHTML = renderToStaticMarkup(<LoginPage />);
    for (const selector of [
      'input[name="email"]',
      'input[name="password"]',
      'button[type="submit"]',
    ]) {
      expect(root.querySelector(selector)).toBeDisabled();
    }
    const password = root.querySelector<HTMLInputElement>('input[name="password"]');
    expect(password?.form).toHaveAttribute("method", "post");
    expect(root.querySelectorAll("form[method='get'] input")).toHaveLength(0);
  });

  it("submits exact credentials once, handles rejection and never sends the password as a URL", async () => {
    let finish!: (result: { error: { message: string } }) => void;
    io.signIn.mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
    );
    render(<LoginPage />);
    const dialog = within(screen.getByRole("dialog"));
    const email = dialog.getByLabelText("אימייל"),
      password = dialog.getByLabelText("סיסמה");
    expect(email).toHaveAttribute("autocomplete", "email");
    expect(password).toHaveAttribute("autocomplete", "current-password");
    fireEvent.change(email, { target: { value: "test@example.test" } });
    fireEvent.change(password, { target: { value: " example secret " } });
    fireEvent.click(dialog.getByRole("button", { name: "הצגה" }));
    expect(password).toHaveAttribute("type", "text");
    const submit = dialog.getByRole("button", { name: "התחברות" });
    fireEvent.click(submit);
    fireEvent.click(submit);
    expect(io.signIn).toHaveBeenCalledTimes(1);
    expect(io.signIn).toHaveBeenCalledWith({
      email: "test@example.test",
      password: " example secret ",
    });
    finish({ error: { message: "Invalid login credentials" } });
    expect(await screen.findByRole("alert")).toHaveTextContent("פרטי התחברות שגויים");
    expect(io.navigate).not.toHaveBeenCalled();
  });

  it.each([
    ["client", "/app/characters"],
    ["operator", "/operator"],
    ["admin", "/admin"],
  ])("waits for the authoritative %s role before redirecting", (role, to) => {
    io.auth = { user: { id: "fixture-id" }, role: null, loading: true };
    const view = render(<LoginPage />);
    expect(io.navigate).not.toHaveBeenCalled();
    expect(screen.getByRole("status")).toHaveTextContent("פותחים את הפאנל");
    expect(screen.queryByLabelText("סיסמה")).not.toBeInTheDocument();
    io.auth = { ...io.auth, role, loading: false };
    view.rerender(<LoginPage />);
    expect(io.navigate).toHaveBeenCalledWith({ to, replace: true });
    expect(screen.queryByLabelText("סיסמה")).not.toBeInTheDocument();
  });

  it("connects the shared skip link to each protected workspace landmark", () => {
    for (const layout of ["client/ClientLayout", "operator/OperatorLayout", "admin/AdminLayout"]) {
      const source = readFileSync(resolve(process.cwd(), `src/components/${layout}.tsx`), "utf8");
      expect(source).toContain("<SkipLink />");
      expect(source).toMatch(/<main\s+id="main-content"\s+tabIndex=\{-1\}/);
    }
  });
});
