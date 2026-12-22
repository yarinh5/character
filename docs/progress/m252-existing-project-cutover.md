# M252: upgrade rehearsal and review boundaries

This change does not run an upgrade. It contains no connection factory, hosted
inventory, data export, approved private snapshot or deploy workflow. Review
and merge are independent of approval for a maintenance window.

## Scope

- The browser-facing Edge helpers share a canonical HTTP(S) origin check.
  Use an explicit per-environment allowlist. Do not treat an Origin header as
  identity. The M252 client headers must pass preflight; actual requests still
  require their normal authorization.
- The media test checks the exact expected asset set, including the shared
  collection. The pricing, eligibility, visibility, RLS and migration sources
  are unchanged.
- The SQL reports are observations, not proof of writer exclusion. Their
  outputs, target-specific inventories and approval records stay private.
  Do not publish SQL output or attach it to CI.

## Isolated runner contract

The scripts under `scripts/m252-rehearsal` are for a disposable, networkless
local PostgreSQL lab. Do not run the lab fence on a managed database. In
particular, never disable database connections on a managed project.

1. Restore an independently verified snapshot with no mail, HTTP or job
   execution. Match the approved Git tree and the exact migration history,
   including consolidated entries. Supply a separately approved
   `history_sha256` in the approval object. Never derive the approval from
   the database being checked. The runner binds this digest, source commit and
   destination history to a pinned plan. Its parser receipts are checked before
   using the 29 migration blobs from Git; no SQL from a caller is executed.
2. Use a dedicated local controller and a separately authenticated holder
   with error-stop enabled. Check identity, local-only configuration, scheduled
   dummy jobs, outstanding work, active writers, backup and recovery access.
   The controller must own the persistent admission barrier independently of
   the transaction. A soft read-only default is not the barrier.
3. Use one holder transaction from lock acquisition through the final data,
   assignment, visibility, presence, history and maintenance checks. Losing the
   holder must not reopen admission. On failure, prove rollback externally;
   on an ambiguous commit, keep closed and reconcile before taking action.
   Do not replay or repair history automatically.
4. For handoff, reacquire and verify the locks under the still-closed outer
   barrier. Release is a single guarded statement. Partial histories fail
   closed; the upgraded state must remain paused. A separate controller
   decides whether to reopen. The observer uses a dedicated local SDK client:
   a scoped signal plus a fresh authorized read, not a table read alone.
   Notification signals are invalidations, not row IDs.

## Evidence and remaining gates

- Local Chromium, gifts enabled: catalog, normal purchase, selected-gift
  image unlock, blurred preview, two idempotent replays, recipient alerts,
  point allocation, refresh and expiry. The original flag was restored.
- Local PostgreSQL fixture: wrong-session refusal under autocommit, rollback,
  holder loss, and guarded release for both source and paused target shapes.
  This tests the controller boundary, not a live provider freeze. The full
  data rehearsal predates the public packaging. Controller transcript tests
  are distinct from executing migrations against a restored archive.
- Local WebSocket checks: fresh connections, authorized refetch, wrong
  identity and repeated message signal rejection. No remote delivery test.
- Before a hosted window, require a supported independent admission and
  recovery path covering direct sessions, APIs, Auth, Storage, outstanding
  signed uploads and jobs. Drain and verify before taking a final snapshot.
  Keep the database paused while compatible services are prepared and prove
  authenticated delivery, pricing and access before reopening.
  [Supabase's maintenance guidance](https://supabase.com/kb/troubleshooting/putting-a-project-in-read-only-mode-or-freezing-writes-during-a-migration-b5a2c7)
  describes the limits of a database default. No managed freeze is certified
  by this change. No deployment or launch approval is implied.
