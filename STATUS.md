# Status

Date of final run: 2026-12-22. Nothing is committed (this folder is not a git repository).

## Summary

The source is complete on disk for every functional area in the README. **It has never been compiled or run.** The only executed evidence is Node.js running the SQL and static text analysis. A first build on a Mac will probably surface compile errors or warnings (the project treats warnings as errors); expect a fix-up pass.

## Labelled results

| Item | Label | Detail |
| --- | --- | --- |
| schema.sql and seed.sql accepted by SQLite (51 and 56 statements), FK/integrity checks, money reconciliations, rating recomputed for 150 policies, PBKDF2 recomputed for 10 users | Verified by execution | `db-check.js`: 55 passed, 0 failed |
| Constraints, FKs, 18 indexes, 30 tables, transactions, hostile strings, seed re-apply refused | Verified by execution | `schema-tests.js`: 142 passed, 0 failed |
| Brace balance, interface/implementation match, imports, permission constants, SQL names against schema, risky constructs, API availability watch-list, float money, ARC, project file contents, plists | Statically checked | `static-check.js`: 13 of 13 sections without failures; 18 string-built SQL sites reviewed and marked audited; heuristic only |
| Host inventory | Verified by execution | `check-env.ps1`, exit 0 |
| Compilation and linking of 88 Objective-C files, both Xcode targets | Not run | |
| 339 XCTest methods (17 test files) | Not run | |
| Simulator / device run, layout at 1024 x 768 and iPhone sizes | Not run | |
| Opening `project.pbxproj` in Xcode | Not run | written from memory of the format by `gen-xcodeproj.js` |

## Seed data (from `db-check.js`)

10 users, 100 customers, 130 properties, 150 policies (ACTIVE 106, CANCELLED 7, DECLINED 5, EXPIRED 8, QUOTED 10, REFERRED 8, RENEWED 6), 60 claims, 127 invoices, 147 payments, 207 cessions, 188 audit rows, plus endorsements, referrals, fraud flags, tasks, notifications, documents metadata and job runs.

## Fixes made during integration

- A SUPERVISOR running the RENEWAL job failed and rolled back, because the job reused a method that needs the policy-write permission. The job now calls `createRenewalForJobPolicyId:`, which checks `PI_PERM_JOB_RUN`. A test `testSupervisorCanRunRenewalWithCandidates` was added. Not compiled or run.
- The PAYMENT job now notifies only active BILLING users.
- `INTERNAL_CONTRACT.md` said the demo database is seeded unconditionally; corrected to "only with `-seedDemo`".
- 18 SQL string-building sites were read and marked with `static-check: allow-sql-format <reason>` comments. Each builds only table or column names from code constants; all values are bound parameters.

## Known gaps and open decisions

1. **Size target missed on the high side**: 12,414 Objective-C code lines (see README).
2. **No Xcode scheme files**: the generated project has no shared schemes; Xcode creates default ones on open (Not run).
3. **Mixed import styles**: some files import headers by bare name (needs the header search paths set in the project), others use relative `../Core/...` paths. Static analysis reports both as resolvable; a compiler has not confirmed it.
4. **Contract discrepancy**: `INTERNAL_CONTRACT.md` and `CONTRACT_DECISIONS.md` differ on who may approve high-value claim payments; the code follows `CONTRACT_DECISIONS.md` (ADMIN at or above 500,000 cents).
5. **Unspecified choices made by authors**: number formats (`INV-<policy_no>`, `CLM-%06lld`), end-exclusive loss dates, refunds stop at APPROVED, task and notification permissions. They are recorded in the agents' reports, not all yet in the contract.
6. **UI gaps from missing list APIs**: payment and refund approvals take a typed request id; quote form takes a property id; some screens filter client-side; cause-of-loss choices are hard-coded; `PILoginViewController` reads `must_change_password` directly from the database.
7. **Schema gaps** (documented as `GAP:` tests in `schema-tests.js`): no date-format CHECKs, money columns not constrained to integers, a tab-only customer name passes the `trim()` check, `claims.cause_code` has no foreign key, status/`cancelled_at` consistency is not enforced by the schema. The service layer validates these.
8. **Concurrency**: tests for double approval run sequentially; there is no multi-process test.
9. **Compiler-dependent unknowns**: mixed-type `XCTAssertEqual`, block return-type inference in the menu code, `-Werror` warnings, `NSFileProtectionComplete` availability on the chosen target, `CREATE TRIGGER` inside `executeScript:` in two tests.
10. Three public service methods are not referenced by any test: `searchAuditForContext:...`, `policiesForCustomerId:...`, and `createRenewalForJobPolicyId:...` (the last is exercised indirectly by the job test).

## Not done by design

No SwiftUI, Jetpack Compose or Kotlin Multiplatform migration code. No network features. No push notifications, no cloud services. The environment request draft is not submitted.

## Research disclosure

The web search tool returned HTTP 400 during this task. All version facts were taken from pages fetched directly (Apple archive and developer pages, Wikipedia, sqlite.org). Pages that returned 404 are listed as not verified in `TECHNOLOGY_RESEARCH.md`.
