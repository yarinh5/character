# M253: conversation ownership and lock order

## Failure and scope

- A legacy answered conversation can have a closed work item and an ended
  cycle but still point at that operator. The next inbound message produced
  NEW work with no owner while the conversation still named the old owner.
  The guarded claim update requires a null assignment and could not succeed.
  On a new request only, release this pointer and its late-claim timestamp
  if the latest ended cycle matches the owner, its own work item is closed,
  and there is no open cycle or assigned/in-progress item. Do not rewrite
  history or transfer a live conversation.
- A send owns the conversation before resolving the operator. Reopening a
  previously released lock for a different operator used to write the child
  first. Its operator FK and analytics FK can then wait in reverse order.
  A controlled transfer fixture reproduced PostgreSQL 40P01 on M252.
  Release racing a reopen reproduced the same inversion on the initial
  draft, including the analytics write for a release.
- Serialize on the conversation before writing a legacy lock, including
  release and timeout. Move UI-triggered expiration off the global sweep.
  The service sweep visits candidates in a stable order and rechecks expiry
  after acquiring the parent. The private helper is not a client RPC.
  Keep existing work-window checks, cycle authority, role and character
  checks, accounting, and timeouts. No changes to earlier migrations.
  The function-body guards fail if the expected definitions do not match.

## Verification

Synthetic, loopback-only Supabase. No hosted data or deployment steps.

- Clean M001-M253 and forward-only M252 to M253 on an isolated populated
  copy. Fingerprints unchanged for all 155 application, private, Auth and
  Storage tables checked (including 8 users, 6 chats and 43 messages).
  Existing routine/table grants and policies matched. All 14 focused
  assertions passed on the upgraded copy.
- PostgreSQL: 2,545/2,545 assertions. HTTP: 63/63 across nine files.
  The initial media run reported 62 passes and one 503 with the local
  cleanup fixture disabled. The complete run used an isolated empty target
  with its own worker credential and required local fixture flag.
- All six live concurrency runners passed: claim, handling shadow, cycle-bound
  send, read-access revocation, gift purchase, product completion review.
  Ten full cycle-bound runs in total with fresh fixtures. Each exercised
  both actor orders, open versus follow-up send with and without a released
  previous holder, and reopen versus manual release and expiry. Actual
  PostgreSQL blocking was observed. No deadlock on the final target;
  baseline counts, sessions, ownership, score and ledger checks passed.
- Vitest 1,315/1,315; offline 104/104; orchestration safety 35/35.
  TypeScript, build, ESLint and Prettier for the changed runner passed.

Reproduce with the normal isolated local test admission checks and all migrations
present. Run `npm run test:db`, `npm run test:http` and the six runners above.
The deterministic concurrency fixture checks actual blocked backends, not a
sleep or a retry. A clean run is evidence for these schedules, not a capacity
claim or proof against every possible interleaving.

## Additional local checks and limitations

Two concurrent heartbeats allocated one pending chat once. A replaced window
could not send. A real handoff waited for an uncommitted send; the previous
operator's subsequent text and reserved media were denied. The successor
could send both. With an admin takeover first, the waiting send was rejected.
The final synthetic fixture had 58 distinct charged messages for 58 debits
and 54 distinct score sources for 54 point transactions. These are separate
from the six automated runners.

In a local Chromium sample, 42 online text sends each matched a recipient
event and a single visible bubble. Median / p95 click-to-bubble: 799 / 940 ms
for 20 client sends and 276 / 380 ms for 22 operator sends. The small sample
does not support a p99 or a before/after latency claim. One offline message
was recovered on reconnect.

Keep separate follow-ups outside the lock fix:

- During a rapid pilot an operator action produced no send RPC; its cause
  remains unconfirmed. Three subsequent rapid exchanges succeeded.
- A local Realtime Postgres Changes rate-limit error preceded an image not
  updating live. It was present after reopening, with one charge. Three
  later images rendered live. Do not count the missed live update as a pass.
- Local email confirmation, onboarding, one-time signup credit, password
  recovery and discovery used a loopback mail sink and synthetic fixtures.
  None of these tests establishes production delivery or capacity.
