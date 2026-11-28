# AC01-AC34 acceptance ledger

The [Definition of Done](../definition-of-done.md) separates engineering completion, product acceptance, public launch readiness, and contractual delivery. This public ledger summarizes scoped results. Raw test receipts and operational details are maintained separately.

| Criterion | Observed scope                                                                                         |
| --------- | ------------------------------------------------------------------------------------------------------ |
| AC01      | Local pass                                                                                             |
| AC02      | Local pass                                                                                             |
| AC03      | Local browser and API pass                                                                             |
| AC04      | Local pass                                                                                             |
| AC05      | Local business-flow pass                                                                               |
| AC06      | Local controlled-clock, job, API, and UI pass                                                          |
| AC07      | Local concurrency, API, and UI pass                                                                    |
| AC08      | Local pass                                                                                             |
| AC09      | Local pass. Commercial providers and approved legal content are pending.                               |
| AC10      | Local DB, HTTP, and UI pass                                                                            |
| AC11      | Local pass based on prior evidence                                                                     |
| AC12      | Local pass based on prior evidence                                                                     |
| AC13      | Local pass based on prior evidence                                                                     |
| AC14      | Local Storage, Edge, and HTTP pass                                                                     |
| AC15      | Local DB, HTTP, and UI pass                                                                            |
| AC16-A    | Local DB, Edge, HTTP, and UI pass                                                                      |
| AC16-B    | Deferred. Prior deletion and retry evidence is retained.                                               |
| AC17      | Local Auth, DB, and HTTP pass                                                                          |
| AC18      | Local RPC and HTTP pass                                                                                |
| AC19      | Local DB, Edge, and UI pass                                                                            |
| AC20      | Local pass based on prior evidence                                                                     |
| AC21      | Local DB ordering and bounded concurrency pass                                                         |
| AC22      | Local DB, concurrency, and ledger pass                                                                 |
| AC23      | Local pass                                                                                             |
| AC24      | Local unit, DB, and UI pass                                                                            |
| AC25      | Local Auth, HTTP, and browser pass                                                                     |
| AC26      | Local synthetic account deletion, Auth, and Finalize pass on M206                                      |
| AC27      | Local DB, UI, and notifications pass                                                                   |
| AC28      | Local DB and analytics pass                                                                            |
| AC29      | Local historical migration pass through M205                                                           |
| AC30      | Local integrated technical gates passed on M205                                                        |
| AC31      | Prior browser scope passed. M206 handoff failed; database regression passes with the fix.              |
| AC32      | Local synthetic database and media restore, nonempty Replay, and signed Release pass on an M206 target |
| AC33      | Local legacy HTTP pass on M199 and legacy DB continuity on M205                                        |
| AC34      | Local synthetic conversation and scoped media deletion and Finalize pass on M205                       |

### Latest local verification

- The M206 financial-retention evaluator recognizes an expressly approved rule pinned to a request. Unknown, unapproved, unsupported, or expired rules and active holds remain blocking. The default policy was not approved or changed. The focused PostgreSQL suites passed 107 assertions.
- On M206, both DB passes ran all 1,811 assertions, and the exact local build passed cold startup and restart. The integrated browser journey exposed a server-side handoff failure when the wall clock moved behind the active cycle start. The forward fix preserves authorization and the order of live cycle and message timestamps. Six affected suites passed 422 assertions in rollback-only database verification. A browser run on the corrected revision is still required.
- A local recovery rehearsal restored PostgreSQL and separately rehydrated exact archived media through the Storage API. It replayed one pending deletion, matched the source receipt, and reopened access only after current-version Admin approval and a separate signed release. The replayed media stayed absent; control records and shared media were preserved.
- These results are tied to the scopes and migration baselines above. A new complete Product run was not performed on M206. Neither this ledger nor green CI is a declaration of `PRODUCT ACCEPTED`.

### External inputs

Commercial retention classification, provider backup expiry, a measured commercial recovery exercise, the authorized recovery signer and escalation contacts, and the approved commercial registration providers and legal content remain pending. Public launch and contractual delivery are not approved by these local results.
