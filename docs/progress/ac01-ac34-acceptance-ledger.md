# AC01-AC34 acceptance ledger

The table records the original M208 acceptance evidence. The [independent findings validation](../engineering-handoff-m208.md#independent-findings-validation) supersedes the original delivery decision and records the affected-path reruns and outstanding owner decisions.

The [Definition of Done](../definition-of-done.md) separates engineering completion, product acceptance, public launch readiness, and contractual delivery. The [M208 engineering handoff](../engineering-handoff-m208.md) identifies the candidate, configuration boundaries, contractual questions and external inputs. Earlier revisions below identify the original tested sources, including sources kept in the private acceptance archive. They do not imply a rerun on M208 or publication of raw receipts.

| Criterion | Local status | Evidence scope and tested source                                                                                                                                                |
| --------- | ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| AC01      | PASS         | Exclusive claim with two Operators; DB `a27f4bd`, browser and HTTP `97dc804`.                                                                                                   |
| AC02      | PASS         | ONLINE read-only, send denial and assignment boundary; browser `7524fb8`, A02 `e590b3b`.                                                                                        |
| AC03      | PASS         | Ownership/Realtime and read access after assignment revocation; browser `e590b3b`, HTTP `a27f4bd`, M184 follow-up.                                                              |
| AC04      | PASS         | Admin view, take and transfer; DB/HTTP `a27f4bd`, browser `e590b3b`.                                                                                                            |
| AC05      | PASS         | Multiple Client messages and replies in the same cycle; `a27f4bd`, `97dc804`, `5360c4b` (M189).                                                                                 |
| AC06      | PASS         | Timeout/Next/Done switch on pending state; controlled clock/job `a27f4bd`, browser/HTTP `97dc804`.                                                                              |
| AC07      | PASS         | Races involving client and operator activity; DB `a27f4bd`, browser/HTTP `97dc804`.                                                                                             |
| AC08      | PASS         | ONLINE navigation and retired standalone path; UI `dfbbdaf`, browser `97dc804`.                                                                                                 |
| AC09      | PASS         | Synthetic signup, age, verification and onboarding; browser/DB `7524fb8` (M187). Commercial providers and texts pending.                                                        |
| AC10      | PASS         | Like/retry, Leads, exhaustion and location fallback; `369963c`, `6f4d417`, `52ef373` (DB/HTTP/UI).                                                                              |
| AC11      | PASS         | Hide and restart contact without losing history; baseline `56ef18e` and fix `005e50d`.                                                                                          |
| AC12      | PASS         | Same catalog asset for separate eligible Clients; DB/HTTP `6ad1622`, R27 `a27f4bd`.                                                                                             |
| AC13      | PASS         | Same-client asset reuse/concurrency guard across characters; HTTP `6ad1622`, R27 `a27f4bd`.                                                                                     |
| AC14      | PASS         | Invalid upload and cross-scope media controls; Storage/Edge/HTTP `6acc5dd`, browser `9f059df`.                                                                                  |
| AC15      | PASS         | Finalize, retries and insufficient balance; HTTP `f7d3e7a`, UI `c6df4f0`, replay `e590b3b`.                                                                                     |
| AC16-A    | PASS         | 24-hour access expiry without cleanup dependency; HTTP `37c359e`, browser `9f059df`.                                                                                            |
| AC16-B    | DEFERRED     | Prior Storage deletion/retry evidence at `6acc5dd`/`9f059df`; remaining physical cleanup deferred, subject to contract and privacy approval.                                    |
| AC17      | PASS         | Initial credits, spend boundaries, ledger and idempotency; Auth/DB/HTTP `7524fb8` (M187).                                                                                       |
| AC18      | PASS         | A different Gift cannot open restricted media; DB `a27f4bd`, HTTP `e590b3b`.                                                                                                    |
| AC19      | PASS         | The designated Gift opens only its intended media; DB/Edge/UI `d5b2857` (M199) with follow-up.                                                                                  |
| AC20      | PASS         | Retry preserves entitlement; a fresh purchase opens a new window. HTTP `866faa8`, browser `95a871c`, R27 `a27f4bd`.                                                             |
| AC21      | PASS         | Operator reply streak ordering and limits; DB `3c25278` (M189), bounded race `c798cf1`.                                                                                         |
| AC22      | PASS         | Gift Pool conservation, retry, multi-tab and eligibility; DB/concurrency `fab77a5`, test `d1f0bd3`.                                                                             |
| AC23      | PASS         | Historical scoring/backfill; upgrade `fab77a5`, HTTP `7524fb8`, WP08 `7d886d1`.                                                                                                 |
| AC24      | PASS         | Level thresholds and once-only counts; DB `a27f4bd`, browser `3e83a68`.                                                                                                         |
| AC25      | PASS         | Missing, expired, spent and wrong-account deletion confirmation; HTTP `e590b3b`, browser `7e26ca4`/`3b2a51b`.                                                                   |
| AC26      | PASS         | Synthetic partial-failure recovery `44d9be1` (M200) and completion through Auth/Storage/Finalize `8126154` (M206). Commercial retention pending.                                |
| AC27      | PASS         | Local reports/blocks vs global actions and notifications; DB `a27f4bd`, browser `f7849e9`.                                                                                      |
| AC28      | PASS         | Wait/handling events and analytics beyond earlier caps; DB `a27f4bd`, UI `ff53f11`, journey `97dc804`.                                                                          |
| AC29      | PASS         | Clean M208 and M207-to-M208 migration `98c6527`; populated M206-to-M207 `38f3e14` and historical upgrade `5187d88`.                                                             |
| AC30      | PASS         | Exact M208 build, integrated restart, affected Sticker DB and signed account recovery `98c6527`; M205-M207 HTTP/Edge/concurrency for unchanged paths.                           |
| AC31      | PASS         | Four-role handoff and Realtime `38f3e14` (M207); direct two-browser Sticker delivery under clock regression on `98c6527` (M208); original mobile/RTL journey receipts retained. |
| AC32      | PASS         | Populated physical restore and signed conversation recovery `8126154` (M206); signed account Replay/Release `98c6527` (M208). Commercial recovery/signing pending.              |
| AC33      | PASS         | Legacy HTTP `64e5f4d` and Gift/UI `d5b2857` (M199); M205 legacy DB/Storage continuity `5187d88`.                                                                                |
| AC34      | PASS         | M207 active-cycle closure and deletion DB/HTTP `6aa545f` with additive tested coverage; M205 Storage/Finalize `9bbe2a8`. Commercial retention pending.                          |

### Latest local verification

- The M206 financial-retention evaluator recognizes an expressly approved rule pinned to a request. Unknown, unapproved, unsupported, or expired rules and active holds remain blocking. The default policy was not approved or changed. The focused PostgreSQL suites passed 107 assertions.
- On M206, both DB passes ran all 1,811 assertions, and the exact local build passed cold startup and restart. The browser journey exposed a server-side handoff failure when the wall clock moved behind the active cycle start. The forward fix preserves authorization and orders live cycle and message timestamps. Six affected SQL suites passed 422 assertions before the corrected migration was installed.
- On the exact corrected revision `38f3e14cbe00d0bc2a59ac893dc434d66c14cc69`, the isolated forward upgrade installed only M207. A Client, two Operators and an Admin stayed in the same browser documents through handoff. The former owner became read-only and the server rejected the stale token. Four messages produced 12 single Realtime deliveries, an audited transfer, the expected credit balance and two score entries. This run was limited to the affected path; it was not a complete Product run.
- On product revision `6aa545f`, clean M207 installation and release restart passed. Two affected HTTP suites passed 8/8. Four selected media cases passed; an additive test also fetched the exact Operator-sent attachment through Edge and Storage and denied another Client. The additive AC34 suite passed 32/32, including deletion with an active cycle during simulated clock regression. Unselected tests were not rerun.
- M208 closes the same clock-step defect in the separate Operator Sticker writer: the focused regression reproduced the authority error on M207 and passed 19/19 on the installed M208 migration after DB restart. The authorized Sticker stays inside its active cycle; the Client debit, payout and idempotency assertions still pass. Revision: `98c6527`.
- The final focused AC31 browser check used the exact M208 application after restart and an isolated synthetic cycle ahead of the database wall clock. One authorized Operator request inserted one message whose timestamp matched its active cycle, and the Client received one Realtime INSERT and decoded one Sticker in the unchanged document. The Operator document was also unchanged. No unrelated browser journey was rerun.
- On exact product revision `98c6527`, a clean build checked all 706 Git blobs and produced 323 artifacts. The same built application, DB, Auth, REST, Realtime, gateway, Storage and Edge services started on a clean M208 installation and came back after a controlled stop/start. Login and Auth health returned 200, served asset bytes matched the build, the recovery RPC reported open and all 208 migrations, the synthetic baseline and protected flags were unchanged.
- A local recovery rehearsal restored PostgreSQL and separately rehydrated exact archived media through the Storage API. It replayed one pending deletion, matched the source receipt, and reopened access only after current-version Admin approval and a separate signed release. The replayed media stayed absent; control records and shared media were preserved.
- Account retention replay passed 26/26 in each of the two M206 DB passes. On M208, the signed account Import/Replay/Release passed on real local Auth, DB, and Storage using a reconstructed synthetic preimage and a pinned receipt from the earlier live deletion. The evidence digest matched, premature or unsigned transitions were denied, and access reopened only after current-version approval and a signed release. This was not a second physical backup restore.

### Engineering closeout

- **DEVELOPMENT COMPLETE** for the approved engineering scope on M208 (`98c6527`). No known open P0/P1 engineering defect remains in that scope.
- **PRODUCT ACCEPTED locally** for that scope. This uses the integrated release restart and affected-path evidence above plus earlier passing evidence for unchanged paths. It does not claim that the complete Product suite was rerun on M208. AC16-B is the documented deferral, not a pass. Public launch readiness and contractual delivery are not approved.
- The local ledger contains 34 passing in-scope rows and one deferred subsection (AC16-B), across the 34 numbered criteria. The final handoff added one affected-path live receipt, not a new acceptance criterion.

### External inputs

- AC09: approved terms and privacy text, commercial email and bot providers.
- AC26 and AC34: approved legal retention, holds and deletion rules and accounting classification of the affected records. AC16-B remains deferred, subject to contract and privacy compatibility.
- AC32: provider evidence for backup and Storage coverage and expiry, a measured commercial recovery exercise, and explicit authority for signed release and escalation.
- Public launch and contractual delivery need separate owner, procurement, operational and delivery approvals.
