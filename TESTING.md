# Testing

Final run: 2026-12-22. Labels: **Verified by execution**, **Statically checked**, **Not run**.

## 1. Node-executed checks (Verified by execution)

These run on Windows with Node v24.18.0 and `node:sqlite`. They test the SQL schema and seed data only, never the Objective-C code.

| Script | Result | What it covers |
| --- | --- | --- |
| `scripts/db-check.js` | 55 passed, 0 failed | schema.sql (51 statements) and seed.sql (56 statements) apply to an empty SQLite database with foreign keys on; foreign_key_check, integrity_check, quick_check; seed volume targets; invoice, claim and recovery money reconciliations; approver differs from requester; high-value payments approved by ADMIN; commission equals half-up 10% for 106 ACTIVE policies; premium recomputed independently from the rating basis for all 150 policies; PBKDF2-HMAC-SHA256 recomputed for all 10 users (plus a wrong-password negative control); no plaintext demo password in any text file except the git-ignored credentials file |
| `scripts/schema-tests.js` | 142 passed, 0 failed | CHECK, UNIQUE, FK and NOT NULL constraints, transactions and savepoints, 18 indexes, the exact list of 30 tables, hostile strings stored verbatim through parameters, seed applied once and refused the second time |

Run:

```powershell
node scripts/db-check.js
```

```powershell
node scripts/schema-tests.js
```

`schema-tests.js` documents known schema gaps as `GAP:` tests (see STATUS.md, item 7).

## 2. Static analysis (Statically checked)

```powershell
node scripts/static-check.js
```

Result: 13 of 13 sections without failures over 88 Objective-C files (exit 0). Sections: (a) balanced delimiters, (b) interface/implementation match, (c) imports and framework whitelist, (d) permission constants and error codes, (e) SQL names against the schema, (f) SQL built by string formatting (18 sites reviewed and marked audited), (g) risky constructs, (h) APIs newer than iOS 10.3.1 / iOS 9.0, (i) floating-point money, (j) manual memory management, (k) Xcode project lists every source, (l) plists, (m) test coverage cross-reference (INFO: 101 of 104 public service methods are referenced by tests).

This is text analysis. A clean result does not mean the project compiles.

## 3. XCTest suite (Not run)

339 test methods in 17 files under `Tests/`, plus `PITestSupport` helpers. Each runs against a fresh temporary SQLite database built from `Resources/schema.sql`. They need Xcode and the iOS Simulator (or `xcodebuild test` on a Mac), neither of which exists on this host.

| File | Methods | Area |
| --- | --- | --- |
| PICoreTests | 18 | money, dates, config, errors, clock |
| PIDatabaseTests | 21 | open, query, transactions, rollback, nesting |
| PISecurityTests | 12 | PBKDF2, tokens, role matrix |
| PIAuthTests | 20 | login, lockout, sessions, password change |
| PICustomerTests | 27 | customers, properties, duplicates, search limits |
| PIRatingTests | 29 | rating arithmetic, half-up rounding, pro rata |
| PIPolicyTests | 27 | quote, bind, endorse, renew, cancel, reinstate, rollback |
| PIUnderwritingTests | 13 | referrals, moratoriums |
| PIClaimTests | 28 | claim lifecycle, reserves, payments, fraud, recoveries |
| PIBillingTests | 21 | invoices, payments, refunds, plans |
| PIReinsuranceTests | 16 | treaties, cessions |
| PIDocumentTests | 24 | documents, templates, file safety |
| PIWorkflowTests | 16 | tasks, notifications |
| PIReportTests | 27 | reports and CSV escaping |
| PIJobTests | 16 | the five batch jobs, idempotency, SUPERVISOR run |
| PISeederTests | 12 | seeding and guarded reset |
| PIUIFormTests | 12 | form validation logic |

Every service has permission-denied cases for several roles that check the DENIED audit rows.

To run on a Mac: open the project, choose the `PropertyInsuranceTests` target, Product > Test. Expect a first-compile fix-up pass (see STATUS.md, item 9).

## 4. Not tested anywhere

UI behaviour on a device or simulator, layout at 1024 x 768 and iPhone sizes, real concurrency across processes, and performance with larger data. There is no UI automation.
