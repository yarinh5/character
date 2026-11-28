# AC01-AC34 acceptance ledger

The [Definition of Done](../definition-of-done.md) separates engineering completion, product acceptance, public launch readiness, and contractual delivery. This public ledger summarizes scoped results. Raw test receipts and operational details are maintained separately.

| Criterion | Observed scope                                                                                          |
| --------- | ------------------------------------------------------------------------------------------------------- |
| AC01      | Local pass                                                                                              |
| AC02      | Local pass                                                                                              |
| AC03      | Local browser and API pass                                                                              |
| AC04      | Local pass                                                                                              |
| AC05      | Local business-flow pass                                                                                |
| AC06      | Local controlled-clock, job, API, and UI pass                                                           |
| AC07      | Local concurrency, API, and UI pass                                                                     |
| AC08      | Local pass                                                                                              |
| AC09      | Local pass. Commercial providers and approved legal content are pending.                                |
| AC10      | Local DB, HTTP, and UI pass                                                                             |
| AC11      | Local pass based on prior evidence                                                                      |
| AC12      | Local pass based on prior evidence                                                                      |
| AC13      | Local pass based on prior evidence                                                                      |
| AC14      | Local Storage, Edge, and HTTP pass                                                                      |
| AC15      | Local DB, HTTP, and UI pass                                                                             |
| AC16-A    | Local DB, Edge, HTTP, and UI pass                                                                       |
| AC16-B    | Deferred. Prior deletion and retry evidence is retained.                                                |
| AC17      | Local Auth, DB, and HTTP pass                                                                           |
| AC18      | Local RPC and HTTP pass                                                                                 |
| AC19      | Local DB, Edge, and UI pass                                                                             |
| AC20      | Local pass based on prior evidence                                                                      |
| AC21      | Local DB ordering and bounded concurrency pass                                                          |
| AC22      | Local DB, concurrency, and ledger pass                                                                  |
| AC23      | Local pass                                                                                              |
| AC24      | Local unit, DB, and UI pass                                                                             |
| AC25      | Local Auth, HTTP, and browser pass                                                                      |
| AC26      | Local synthetic account deletion, Auth, and Finalize pass on M206                                       |
| AC27      | Local DB, UI, and notifications pass                                                                    |
| AC28      | Local DB and analytics pass                                                                             |
| AC29      | Clean M207 install and populated M206-to-M207 upgrade passed; historical evidence through M205 retained |
| AC30      | M207 affected SQL, HTTP, Edge/Storage, concurrency and restart passed; broader M205 evidence retained   |
| AC31      | Four-role browser handoff and Realtime passed on M207; prior journey evidence retains its scope         |
| AC32      | Local restore and signed conversation Replay/Release pass; account retention replay passed in SQL       |
| AC33      | Local legacy HTTP pass on M199 and legacy DB continuity on M205                                         |
| AC34      | M207 active-cycle closure and deletion DB/HTTP pass; M205 scoped Storage/Finalize evidence retained     |

### Latest local verification

- The M206 financial-retention evaluator recognizes an expressly approved rule pinned to a request. Unknown, unapproved, unsupported, or expired rules and active holds remain blocking. The default policy was not approved or changed. The focused PostgreSQL suites passed 107 assertions.
- On M206, both DB passes ran all 1,811 assertions, and the exact local build passed cold startup and restart. The browser journey exposed a server-side handoff failure when the wall clock moved behind the active cycle start. The forward fix preserves authorization and orders live cycle and message timestamps. Six affected SQL suites passed 422 assertions before the corrected migration was installed.
- On the exact corrected revision `38f3e14cbe00d0bc2a59ac893dc434d66c14cc69`, the isolated forward upgrade installed only M207. A Client, two Operators and an Admin stayed in the same browser documents through handoff. The former owner became read-only and the server rejected the stale token. Four messages produced 12 single Realtime deliveries, an audited transfer, the expected credit balance and two score entries. This run was limited to the affected path; it was not a complete Product run.
- On product revision `6aa545f`, clean M207 installation and release restart passed. Two affected HTTP suites passed 8/8. Four selected media cases passed; an additive test also fetched the exact Operator-sent attachment through Edge and Storage and denied another Client. The additive AC34 suite passed 32/32, including deletion with an active cycle during simulated clock regression. Unselected tests were not rerun.
- A local recovery rehearsal restored PostgreSQL and separately rehydrated exact archived media through the Storage API. It replayed one pending deletion, matched the source receipt, and reopened access only after current-version Admin approval and a separate signed release. The replayed media stayed absent; control records and shared media were preserved.
- Account retention replay passed 26/26 in each of the two M206 DB passes. M207 did not change the retention or signed-recovery implementation. The signed live receipt is for a conversation; a live signed account variant is not recorded here.
- This ledger combines the new scoped evidence with prior evidence for unchanged paths. A new full Product run was not performed; scoped local verification and green CI are not a declaration of `PRODUCT ACCEPTED`.

### External inputs

- AC09: approved terms and privacy text, commercial email and bot providers.
- AC26 and AC34: approved legal retention, holds and deletion rules and accounting classification of the affected records. AC16-B remains deferred, subject to contract and privacy compatibility.
- AC32: provider evidence for backup and Storage coverage and expiry, a measured commercial recovery exercise, and explicit authority for signed release and escalation.
- Public launch and contractual delivery need separate owner, procurement, operational and delivery approvals.
