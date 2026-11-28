# AC01-AC34 acceptance ledger

The [Definition of Done](../definition-of-done.md) separates engineering completion, product acceptance, public launch readiness, and contractual delivery. This public ledger summarizes scoped results. Raw test receipts and operational details are maintained separately.

| Criterion | Observed scope                                                                                                                                                                   |
| --------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| AC01      | Local pass                                                                                                                                                                       |
| AC02      | Local pass                                                                                                                                                                       |
| AC03      | Local browser and API pass                                                                                                                                                       |
| AC04      | Local pass                                                                                                                                                                       |
| AC05      | Local business-flow pass                                                                                                                                                         |
| AC06      | Local controlled-clock, job, API, and UI pass                                                                                                                                    |
| AC07      | Local concurrency, API, and UI pass                                                                                                                                              |
| AC08      | Local pass                                                                                                                                                                       |
| AC09      | Local pass. Commercial providers and approved legal content are pending.                                                                                                         |
| AC10      | Local DB, HTTP, and UI pass                                                                                                                                                      |
| AC11      | Local pass based on prior evidence                                                                                                                                               |
| AC12      | Local pass based on prior evidence                                                                                                                                               |
| AC13      | Local pass based on prior evidence                                                                                                                                               |
| AC14      | Local Storage, Edge, and HTTP pass                                                                                                                                               |
| AC15      | Local DB, HTTP, and UI pass                                                                                                                                                      |
| AC16-A    | Local DB, Edge, HTTP, and UI pass                                                                                                                                                |
| AC16-B    | Deferred by Product Owner for the engineering scope; not a PASS. Contract and privacy approval pending.                                                                          |
| AC17      | Local Auth, DB, and HTTP pass                                                                                                                                                    |
| AC18      | Local RPC and HTTP pass                                                                                                                                                          |
| AC19      | Local DB, Edge, and UI pass                                                                                                                                                      |
| AC20      | Local pass based on prior evidence                                                                                                                                               |
| AC21      | Local DB ordering and bounded concurrency pass                                                                                                                                   |
| AC22      | Local DB, concurrency, and ledger pass                                                                                                                                           |
| AC23      | Local pass                                                                                                                                                                       |
| AC24      | Local unit, DB, and UI pass                                                                                                                                                      |
| AC25      | Local Auth, HTTP, and browser pass                                                                                                                                               |
| AC26      | Local synthetic account deletion, Auth, and Finalize pass on M206                                                                                                                |
| AC27      | Local DB, UI, and notifications pass                                                                                                                                             |
| AC28      | Local DB and analytics pass                                                                                                                                                      |
| AC29      | Clean M208 install and M207-to-M208 migration passed; populated M206-to-M207 and earlier upgrade evidence retained                                                               |
| AC30      | Exact M208 build and integrated restart, affected Sticker DB, and live account recovery passed; earlier HTTP, Edge/Storage and concurrency evidence retained for unchanged paths |
| AC31      | Four-role browser handoff and Realtime passed on M207; prior journey evidence retains its scope                                                                                  |
| AC32      | Local physical restore and signed conversation Replay/Release passed on M206; signed account Replay/Release passed on M208                                                       |
| AC33      | Local legacy HTTP pass on M199 and legacy DB continuity on M205                                                                                                                  |
| AC34      | M207 active-cycle closure and deletion DB/HTTP pass; M205 scoped Storage/Finalize evidence retained                                                                              |

### Latest local verification

- The M206 financial-retention evaluator recognizes an expressly approved rule pinned to a request. Unknown, unapproved, unsupported, or expired rules and active holds remain blocking. The default policy was not approved or changed. The focused PostgreSQL suites passed 107 assertions.
- On M206, both DB passes ran all 1,811 assertions, and the exact local build passed cold startup and restart. The browser journey exposed a server-side handoff failure when the wall clock moved behind the active cycle start. The forward fix preserves authorization and orders live cycle and message timestamps. Six affected SQL suites passed 422 assertions before the corrected migration was installed.
- On the exact corrected revision `38f3e14cbe00d0bc2a59ac893dc434d66c14cc69`, the isolated forward upgrade installed only M207. A Client, two Operators and an Admin stayed in the same browser documents through handoff. The former owner became read-only and the server rejected the stale token. Four messages produced 12 single Realtime deliveries, an audited transfer, the expected credit balance and two score entries. This run was limited to the affected path; it was not a complete Product run.
- On product revision `6aa545f`, clean M207 installation and release restart passed. Two affected HTTP suites passed 8/8. Four selected media cases passed; an additive test also fetched the exact Operator-sent attachment through Edge and Storage and denied another Client. The additive AC34 suite passed 32/32, including deletion with an active cycle during simulated clock regression. Unselected tests were not rerun.
- M208 closes the same clock-step defect in the separate Operator Sticker writer: the focused regression reproduced the authority error on M207 and passed 19/19 on the installed M208 migration after DB restart. The authorized Sticker stays inside its active cycle; the Client debit, payout and idempotency assertions still pass. Revision: `98c6527`.
- On exact product revision `98c6527`, a clean build checked all 706 Git blobs and produced 323 artifacts. The same built application, DB, Auth, REST, Realtime, gateway, Storage and Edge services started on a clean M208 installation and came back after a controlled stop/start. Login and Auth health returned 200, served asset bytes matched the build, the recovery RPC reported open and all 208 migrations, the synthetic baseline and protected flags were unchanged.
- A local recovery rehearsal restored PostgreSQL and separately rehydrated exact archived media through the Storage API. It replayed one pending deletion, matched the source receipt, and reopened access only after current-version Admin approval and a separate signed release. The replayed media stayed absent; control records and shared media were preserved.
- Account retention replay passed 26/26 in each of the two M206 DB passes. On M208, the signed account Import/Replay/Release passed on real local Auth, DB, and Storage using a reconstructed synthetic preimage and a pinned receipt from the earlier live deletion. The evidence digest matched, premature or unsigned transitions were denied, and access reopened only after current-version approval and a signed release. This was not a second physical backup restore.

### Engineering closeout

- **DEVELOPMENT COMPLETE** for the approved engineering scope on M208 (`98c6527`). No known open P0/P1 engineering defect remains in that scope.
- **PRODUCT ACCEPTED locally** for that scope. This uses the integrated release restart and affected-path evidence above plus earlier passing evidence for unchanged paths. It does not claim that the complete Product suite was rerun on M208. AC16-B is the documented deferral, not a pass. Public launch readiness and contractual delivery are not approved.

### External inputs

- AC09: approved terms and privacy text, commercial email and bot providers.
- AC26 and AC34: approved legal retention, holds and deletion rules and accounting classification of the affected records. AC16-B remains deferred, subject to contract and privacy compatibility.
- AC32: provider evidence for backup and Storage coverage and expiry, a measured commercial recovery exercise, and explicit authority for signed release and escalation.
- Public launch and contractual delivery need separate owner, procurement, operational and delivery approvals.
