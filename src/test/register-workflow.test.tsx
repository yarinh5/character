import { renderToStaticMarkup } from "react-dom/server";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { CloserRegistration } from "@/components/closer/CloserRegistration";

const io = vi.hoisted(() => ({ register: vi.fn() }));
const auth = { loading: false, user: null as { id: string } | null };
vi.mock("@/lib/auth", () => ({ useAuth: () => auth }));
vi.mock("@/lib/registration.functions", () => ({ registerClient: io.register }));
vi.mock("@tanstack/react-start", () => ({ useServerFn: (fn: unknown) => fn }));

function openWizard(client = new QueryClient()) {
  const onClose = vi.fn();
  const onLogin = vi.fn();
  return {
    ...render(
      <QueryClientProvider client={client}>
        <CloserRegistration onClose={onClose} onLogin={onLogin} />
      </QueryClientProvider>,
    ),
    onClose,
    onLogin,
  };
}

function button(name: string | RegExp) {
  return screen.getByRole("button", { name });
}

function fill(label: string, value: string) {
  fireEvent.change(screen.getByLabelText(label), { target: { value } });
}

async function toBirthDate() {
  fireEvent.click(button("גבר"));
  fireEvent.click(await screen.findByRole("button", { name: "כולם" }));
  await screen.findByLabelText("יום");
}

function fillDate(day = "29", month = "02", year = "2000") {
  fill("יום", day);
  fill("חודש", month);
  fill("שנה", year);
}

async function toAccount() {
  await toBirthDate();
  fillDate();
  fireEvent.click(button("המשך"));
  fill("שם / כינוי", "  לקוחה חדשה  ");
  fireEvent.click(button("המשך"));
}

const legal = () => screen.getByRole("checkbox", { name: /מדיניות הפרטיות/ });
const disclosure = () => screen.getByRole("checkbox", { name: /קרדיטים/ });
const marketing = () =>
  screen.getByRole("checkbox", { name: "אשמח לקבל עדכונים והטבות במייל (אופציונלי)." });
const submit = () => button("יצירת החשבון שלי");
const pendingTitle = /ממתין לאימות/;

function fillCredentials() {
  fill("אימייל", "CLIENT@EXAMPLE.COM");
  fill("סיסמה", "correct-horse-battery");
}

function completeAccount() {
  fillCredentials();
  fireEvent.click(legal());
  fireEvent.click(disclosure());
}

beforeEach(() => {
  io.register.mockReset();
  auth.loading = false;
  auth.user = null;
});

describe("registration wizard", () => {
  it("starts at step one even with a forged prototype draft and exposes no native SSR credential form", () => {
    sessionStorage.setItem(
      "closer-onboarding",
      JSON.stringify({ step: 6, email: "private@example.com" }),
    );
    try {
      const root = document.createElement("div");
      root.innerHTML = renderToStaticMarkup(
        <QueryClientProvider client={new QueryClient()}>
          <CloserRegistration onClose={vi.fn()} onLogin={vi.fn()} />
        </QueryClientProvider>,
      );
      expect(root.querySelector("input, form")).toBeNull();
      expect(root.querySelector("[data-gender=male]")).toBeDisabled();
      expect(root.textContent).toContain("שלב 1 מתוך 5");
      openWizard();
      expect(button("גבר")).toBeEnabled();
      expect(screen.queryByRole("heading", { name: pendingTitle })).not.toBeInTheDocument();
      expect(io.register).not.toHaveBeenCalled();
    } finally {
      sessionStorage.removeItem("closer-onboarding");
    }
  });

  it("resumes an unfinished anonymous wizard at the last non-sensitive step only", async () => {
    const client = new QueryClient();
    const first = openWizard(client);
    fireEvent.click(button("גבר"));
    await screen.findByRole("button", { name: "כולם" });
    fireEvent.click(button("סגירה"));
    first.unmount();
    const second = openWizard(client);
    expect(screen.getByText("שלב 2 מתוך 5")).toBeInTheDocument();
    fireEvent.click(button("נשים"));
    await screen.findByLabelText("יום");
    fillDate();
    fireEvent.click(button("המשך"));
    fill("שם / כינוי", "שם פרטי");
    fireEvent.click(button("המשך"));
    completeAccount();
    fireEvent.keyDown(submit(), { key: "Escape" });
    expect(second.onClose).toHaveBeenCalledOnce();
    second.unmount();
    openWizard(client);
    expect(screen.getByText("שלב 3 מתוך 5")).toBeInTheDocument();
    expect(screen.getByLabelText("יום")).toHaveValue("");
    fireEvent.click(button("המשך"));
    expect(screen.getByLabelText("יום")).toHaveAttribute("aria-invalid", "true");
    fillDate();
    fireEvent.click(button("המשך"));
    expect(screen.getByLabelText("שם / כינוי")).toHaveValue("");
    fill("שם / כינוי", "שם אחר");
    fireEvent.click(button("המשך"));
    expect(screen.getByLabelText("אימייל")).toHaveValue("");
    expect(screen.getByLabelText("סיסמה")).toHaveValue("");
    for (const box of screen.getAllByRole("checkbox")) expect(box).not.toBeChecked();
  });

  it("does not carry a checkpoint through an identity switch", async () => {
    const client = new QueryClient();
    const first = openWizard(client);
    await toBirthDate();
    fireEvent.click(button("סגירה"));
    first.unmount();
    // AuthProvider clears this client before publishing a new identity.
    client.clear();
    auth.user = { id: "signed-in" };
    const second = openWizard(client);
    expect(screen.getByText("שלב 1 מתוך 5")).toBeInTheDocument();
    await toBirthDate();
    fireEvent.click(button("סגירה"));
    second.unmount();
    auth.user = null;
    openWizard(client);
    expect(screen.getByText("שלב 1 מתוך 5")).toBeInTheDocument();
  });

  it("supports keyboard choice, backtracking, selected cards and progress", async () => {
    const user = userEvent.setup();
    const { onClose } = openWizard();
    button("אישה").focus();
    await user.keyboard("{Enter}");
    await screen.findByRole("button", { name: "נשים" });
    // The new step renders before its effect transfers keyboard focus.
    const title = screen.getByRole("heading", { name: "עם מי היית רוצה לדבר?" });
    await waitFor(() => expect(title).toHaveFocus());
    expect(screen.getByText("שלב 2 מתוך 5")).toBeInTheDocument();
    fireEvent.click(button(/חזרה/));
    expect(button("אישה")).toHaveAttribute("aria-pressed", "true");
    fireEvent.click(button("סגירה"));
    expect(onClose).toHaveBeenCalledOnce();
  });

  it("rejects impossible dates, implausible ages and a birthday one day short of 18", async () => {
    openWizard();
    await toBirthDate();
    const today = new Date();
    const adultDob = new Date(today.getFullYear() - 18, today.getMonth(), today.getDate());
    const tomorrow = new Date(adultDob);
    tomorrow.setDate(tomorrow.getDate() + 1);
    const parts = (d: Date) =>
      [String(d.getDate()), String(d.getMonth() + 1), String(d.getFullYear())] as const;
    for (const [date, error] of [
      [["29", "02", "2001"], /תאריך לידה תקין/],
      [["1", "1", String(today.getFullYear() - 111)], /תאריך לידה תקין/],
      [parts(tomorrow), /18 ומעלה/],
    ] as const) {
      fillDate(...date);
      fireEvent.click(button("המשך"));
      expect(screen.getByLabelText("יום")).toHaveAccessibleDescription(error);
      expect(screen.getByLabelText("יום")).toHaveFocus();
    }
    fillDate(...parts(adultDob));
    await userEvent.setup().type(screen.getByLabelText("שנה"), "{Enter}");
    expect(screen.getByLabelText("שם / כינוי")).toHaveAttribute("autocomplete", "nickname");
  });

  it("enforces the original name length and the server's email and password bounds", async () => {
    openWizard();
    await toBirthDate();
    fillDate();
    fireEvent.click(button("המשך"));
    for (const name of [" a ", "a".repeat(41)]) {
      fill("שם / כינוי", name);
      fireEvent.click(button("המשך"));
      expect(screen.getByLabelText("שם / כינוי")).toHaveAttribute("aria-invalid", "true");
    }
    fill("שם / כינוי", "a".repeat(40));
    fireEvent.click(button("המשך"));
    completeAccount();
    for (const email of ["invalid", "a".repeat(248) + "@test.com"]) {
      fill("אימייל", email);
      fireEvent.click(submit());
      expect(screen.getByLabelText("אימייל")).toHaveFocus();
      expect(screen.getByLabelText("אימייל")).toHaveAccessibleDescription(/אימייל/);
    }
    fill("אימייל", "valid@example.com");
    for (const password of ["short", "x".repeat(73)]) {
      fill("סיסמה", password);
      fireEvent.click(submit());
      expect(screen.getByLabelText("סיסמה")).toHaveFocus();
      expect(screen.getByLabelText("סיסמה")).toHaveAttribute("aria-invalid", "true");
    }
    expect(io.register).not.toHaveBeenCalled();
  });

  it("marks each missing declaration, focuses the first one and clears corrected errors", async () => {
    openWizard();
    await toAccount();
    fillCredentials();
    expect(screen.getByRole("link", { name: "תנאי השימוש" })).toHaveAttribute("href", "/terms");
    expect(screen.getByRole("link", { name: "מדיניות הפרטיות" })).toHaveAttribute(
      "href",
      "/privacy",
    );
    fireEvent.click(submit());
    expect(legal()).toHaveFocus();
    expect(legal()).toBeRequired();
    expect(legal()).toHaveAccessibleDescription(/18.*תנאי השימוש/);
    expect(disclosure()).toBeRequired();
    expect(disclosure()).toHaveAccessibleDescription(/גילוי השירות/);
    fireEvent.click(legal());
    expect(legal()).not.toHaveAttribute("aria-invalid", "true");
    expect(legal()).not.toHaveAccessibleDescription();
    fireEvent.click(submit());
    expect(disclosure()).toHaveFocus();
    fireEvent.click(disclosure());
    expect(disclosure()).not.toHaveAccessibleDescription();
    expect(io.register).not.toHaveBeenCalled();
  });

  it("keeps credentials out of storage and clears the password when leaving the account step", async () => {
    const write = vi.spyOn(Storage.prototype, "setItem");
    openWizard();
    await toAccount();
    completeAccount();
    expect(screen.getByLabelText("אימייל")).toHaveAttribute("autocomplete", "email");
    expect(screen.getByLabelText("סיסמה")).toHaveAttribute("autocomplete", "new-password");
    fireEvent.click(button("הצגה"));
    expect(screen.getByLabelText("סיסמה")).toHaveAttribute("type", "text");
    fireEvent.click(button(/חזרה/));
    fireEvent.click(button("המשך"));
    expect(screen.getByLabelText("סיסמה")).toHaveValue("");
    expect(screen.getByLabelText("סיסמה")).toHaveAttribute("type", "password");
    expect(write).not.toHaveBeenCalled();
  });

  it("keeps the original marketing option visibly unavailable and submits without collecting consent for it", async () => {
    io.register.mockResolvedValue({ status: "verification_pending" });
    const view = openWizard();
    await toAccount();
    completeAccount();
    const box = marketing();
    expect(box).toBeDisabled();
    expect(box).not.toBeRequired();
    const notice = screen.getByText("ההרשמה לעדכונים אינה זמינה כרגע.");
    expect(notice).toBeVisible();
    expect(box).toHaveAccessibleDescription(notice.textContent!);
    const user = userEvent.setup();
    await user.click(box);
    expect(box).not.toBeChecked();
    await user.type(screen.getByLabelText("סיסמה"), "{Enter}");
    await screen.findByRole("heading", { name: pendingTitle });
    expect(io.register).toHaveBeenCalledExactlyOnceWith({
      data: {
        displayName: "לקוחה חדשה",
        email: "client@example.com",
        password: "correct-horse-battery",
        ageConfirmed: true,
        termsAccepted: true,
      },
    });
    expect(screen.getByText(/בדקו את האימייל/)).toBeInTheDocument();
    expect(screen.queryByText(/בונוס|קרדיטים/)).not.toBeInTheDocument();
    expect(view.onLogin).not.toHaveBeenCalled();
    fireEvent.click(button(/התחברות/));
    expect(view.onLogin).toHaveBeenCalledOnce();
    view.unmount();
    openWizard();
    expect(screen.getByText("שלב 1 מתוך 5")).toBeInTheDocument();
  });

  it("blocks repeat submissions, distinguishes failures, and allows an explicit retry", async () => {
    let rejectFirst!: (error: unknown) => void;
    io.register.mockImplementationOnce(
      () =>
        new Promise((_, reject) => {
          rejectFirst = reject;
        }),
    );
    openWizard();
    await toAccount();
    completeAccount();
    const form = submit().closest("form")!;
    fireEvent.submit(form);
    fireEvent.submit(form);
    expect(button(/יוצרים חשבון/)).toBeDisabled();
    expect(io.register).toHaveBeenCalledTimes(1);
    rejectFirst({ code: "registration_paused" });
    expect(await screen.findByRole("alert")).toHaveTextContent(/מושהית/);
    expect(submit()).toBeEnabled();
    for (const [response, message] of [
      [() => Promise.reject(new Error("registration_rate_limited")), /יותר מדי ניסיונות/],
      [
        () => Promise.reject(new Error("registration_email_not_configured")),
        /אימות המייל אינו זמין באתר/,
      ],
      [() => Promise.reject({ code: "already_registered" }), /כבר רשומה/],
      [() => Promise.reject(new Error("private@example.com")), /לא ניתן/],
      [() => Promise.resolve({ status: "active" }), /לא ניתן/],
      [() => Promise.resolve(undefined), /לא ניתן/],
    ] as const) {
      io.register.mockImplementationOnce(response);
      fireEvent.click(submit());
      expect(await screen.findByRole("alert")).toHaveTextContent(message);
      expect(screen.queryByText("private@example.com")).not.toBeInTheDocument();
      expect(screen.queryByRole("heading", { name: pendingTitle })).not.toBeInTheDocument();
    }
    io.register.mockResolvedValueOnce({ status: "verification_pending" });
    fireEvent.click(submit());
    await screen.findByRole("heading", { name: pendingTitle });
  });
});
