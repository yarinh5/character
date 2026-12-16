# WP12 public entry mobile check (2026-11-25)

- Cause: direct browser measurement at 375px found 36px login inputs and submit button, a 20px password-help link, and 36-40px home calls to action. These fell below the 44px touch-target goal even though RTL, the hero gradient and horizontal overflow were correct.
- Change: public home and login interactive controls now have a 44px minimum height. No Auth, backend, protected-workspace, or product-package contract changed. Vitest now discovers `src` application tests only; Node's independent database and integration tests are not counted as Vitest passes.
- Verification: in a local Vite preview using a synthetic loopback-only Supabase URL, browser measurements at 375px found every visible home link/button and every login input/link/button at least 44px high. Neither page scrolled horizontally. Home `background-clip` remained `text` at 375px and 1280px. Desktop home had no visible link/button shorter than 44px. Focused public-entry tests, typecheck, lint, full `npm test` (680/680) and client/SSR build passed.
- Scope: this is public-entry browser evidence only. Registration, protected flows, keyboard journeys, disconnected states, live DB/HTTP/concurrency, migrations, load/recovery, and full Product acceptance remain unverified on this revision. The local preview uses no QA or Production credentials and does not establish a live service.

## 2026-11-26 current-branch spot check

- A temporary loopback Vite server with a synthetic Supabase URL and dummy public key rendered `/` and `/login` without the error boundary. It was stopped after the check; port 4187 was no longer listening.
- The in-app browser exposed a 530x901 viewport but no explicit viewport override. At that width, neither page had horizontal overflow; visible home and login links/buttons and both login inputs were at least 44px high. The home headline retained computed `background-clip: text`. Login had one H1, `name=email` / `autocomplete=email`, and `name=password` / `autocomplete=current-password`.
- This does not repeat the earlier exact 375px measurement on the current branch. No persistent screenshot artifact was saved. Registration, protected routes and live Auth remain unverified.

## 2026-11-26 375px registration follow-up

- Cause: at 375x812 on the current checkout, `/` and `/login` had no horizontal overflow and their visible controls met the 44px touch-target goal, but `/register` still used the shared 36px input/button defaults. Its brand, legal and login links also had undersized hit areas. The consent declarations had label wrappers, so their effective label area, rather than the 16px checkbox glyph, is the relevant target.
- Change: registration inputs, submit button, navigation/legal links and consent labels now have a 44px minimum height. Registration fields also have stable `name` and `autocomplete` values. Registration behavior and server admission were not changed.
- Verification: focused public-entry/registration tests 15/15, full Vitest 790/790, typecheck, changed-file lint and format, and client/SSR build passed. A 375x812 in-app browser measurement after the edit found all three text inputs, the submit button and all four visible links at 44px; consent labels measured 88px and 44px. The document did not scroll horizontally, and the screenshot showed no overlap. The server used loopback-only placeholders; no credentials were submitted and no account was created. The updated build's local Worker returned `/register` HTTP 200 with a rendered heading, named email field and `autocomplete="new-password"`, without the app error boundary. The temporary Vite/Worker servers and browser tab were stopped/closed.
- Remaining: live registration/Auth, protected mobile journeys, keyboard/disconnection states and integrated Product acceptance are still open. The Vite development SSR error described in `wp12-acceptance-status.md` is separate; local Worker rendering is not deployment acceptance.

## 2026-12-16 — Login and protected panels

The visual update gives the three RTL workspaces shared navigation, loading states and typography. The client discovery screen emphasizes character portraits. The operator dashboard prioritizes the queue and work metrics. The admin panel starts fetching the first users and clients pages after admin access is confirmed. Opening either page reuses its existing account-scoped query.

The login dialog closes on a backdrop click, its close button or Escape. Initial keyboard focus lands on the heading. After password acceptance the dialog shows a transition message while the existing role check resolves and the router opens the appropriate panel.

| Local browser check                                                    | Desktop (1440 × 900) | Mobile emulation (390 × 844) |
| ---------------------------------------------------------------------- | -------------------- | ---------------------------- |
| Client password login, discovery data and direct reload                | Passed               | Passed                       |
| Operator password login, dashboard data and direct reload              | Passed               | Passed                       |
| Admin password login, dashboard data, direct reload and directory rows | Passed               | Passed                       |

Each run started in a fresh Chromium context and read data from the local Supabase stack. All six reached their role's panel without the page-load error or a horizontal scrollbar. The visual comparison below uses fixed demonstration data for comparable screenshots.

![Client, operator and admin panels before and after on desktop and mobile](./panel-design-comparison.png)
