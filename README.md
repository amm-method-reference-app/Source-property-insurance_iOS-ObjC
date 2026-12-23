# Property Insurance Management - iOS Objective-C / UIKit (UI-M061 source sample)

**Read this first: the Objective-C code, the Xcode project and the XCTest suite have never been compiled, linked, launched or run.** This machine is Windows 11 with no Xcode, no clang, no iOS SDK and no simulator. What was run is the SQL (schema and seed) through SQLite by Node.js, plus text-based static analysis. Every result below carries one of three labels: **Verified by execution**, **Statically checked**, or **Not run**.

This is a synthetic, non-production training application. It uses only invented data, no network, no external services, and no real insurance or financial system.

- Technology: Objective-C with ARC, UIKit built entirely in code (no storyboards or xibs).
- Era profile: 2008-2017. Target: Xcode 8.3.3 (2017-06-05), iOS 10.3.1 SDK, deployment target iOS 9.0.
- Persistence: SQLite through the C API (`libsqlite3`), SQL limited to SQLite 3.8.10 features.
- Scope: the migration column of the screenshot matrix (SwiftUI, Jetpack Compose, Kotlin Multiplatform) was deliberately **not** built.
- Nothing is committed. The folder is not a git repository.

## What the application covers

| Area | Where |
| --- | --- |
| Login, logout, session expiry, lockout, password change/reset, role-based menus | `Security/`, `UI/PILoginViewController`, `UI/PIMenuViewController` |
| Customers and properties (bounded search, duplicate check, history) | `Services/PICustomerService` |
| Policies: quote, rating, referral, bind, endorse, renew, cancel, reinstate | `Services/PIPolicyService`, `PIRatingEngine`, `PIUnderwritingService` |
| Claims: filing, assignment, activities, reserves, payments with approval, fraud review, recoveries, settle, close | `Services/PIClaimService` |
| Billing: invoices, payments, balances, refunds, payment plans, commissions | `Services/PIBillingService` |
| Reinsurance: treaties and cessions | `Services/PIReinsuranceService` |
| Documents, correspondence templates, tasks, notifications | `Services/PIDocumentService`, `PIWorkflowService` |
| Reports with CSV export | `Services/PIReportService` |
| Administration, audit search, system information | `Services/PIAdminService`, `PIAuditService` |
| Batch jobs: RENEWAL, EXPIRATION, FRAUD, PAYMENT, RESERVE (repeatable per as-of date) | `Services/PIJobService` |
| Demo seeding and guarded reset | `Services/PIDemoSeeder`, `scripts/generate-seed.js` |

Rules that hold across the code: money is integer cents, dates are `YYYY-MM-DD` text, every service method checks permission at the service boundary (not in the UI) and writes denials to the audit log, related updates run inside one transaction, SQL uses bound parameters, and passwords are stored as per-user salted PBKDF2-HMAC-SHA256.

## Results at a glance (final run, 2026-12-22)

| Check | Label | Result |
| --- | --- | --- |
| `node scripts/db-check.js` (schema + seed applied to SQLite, invariants, PBKDF2 recomputation) | Verified by execution | 55 passed, 0 failed |
| `node scripts/schema-tests.js` (constraints, FKs, indexes, hostile strings, seed re-apply) | Verified by execution | 142 passed, 0 failed |
| `node scripts/static-check.js` (13 sections over 88 Objective-C files) | Statically checked | 13 of 13 sections without failures; heuristic only |
| `scripts/check-env.ps1` (read-only host inventory) | Verified by execution | exit 0 |
| `node scripts/gen-xcodeproj.js` (writes `project.pbxproj`; re-run unchanged) | Verified by execution (file written) | The project file has never been opened in Xcode |
| Xcode build of both targets | Not run | no Xcode here |
| 339 XCTest methods in 17 test files | Not run | no Xcode here |
| iOS Simulator / device launch, UI at 1024 x 768 | Not run | no Xcode here |

The Node checks exercise `Resources/schema.sql` and `Resources/seed.sql` only. They do not exercise any Objective-C code.

## Size (measured by `node scripts/loc.js`, final run)

Code lines are non-blank lines that are not comment-only.

| Group | Files | Code lines |
| --- | --- | --- |
| Objective-C application | 69 | 7,991 |
| Objective-C tests | 19 | 4,423 |
| Node tests (`db-check.js`, `schema-tests.js`) | 2 | 1,741 |
| Tooling scripts | 4 | 2,937 |
| SQL (schema + seed) | 2 | 2,403 |
| Plist / project config | 3 | 1,418 |
| PowerShell | 1 | 60 |
| **Application + tests (Objective-C app + Objective-C tests + Node tests)** | 90 | **14,155** |
| **Objective-C only (app + tests)** | 88 | **12,414** |

**The 8,500-11,500 target was exceeded.** The Objective-C application plus tests measure 12,414 code lines, which is 914 over the upper bound, and the loc.js "application + tests" total of 14,155 is higher still because it includes the Node tests. Nothing was trimmed or padded to hit the range; the overshoot comes from several authors writing in parallel to a shared contract and from the test suite being large (4,423 Objective-C test lines plus 1,741 Node test lines).

## Demo data and credentials

`scripts/generate-seed.js` creates `Resources/seed.sql` (hashes and salts only) and writes the plain demo passwords to `scripts/out/demo-credentials.txt`, which is git-ignored. **No password appears in any document.** Open that file locally to log in. Demo users: `admin1` (ADMIN), `uw1`, `uw2` (UNDERWRITER), `adj1`, `adj2` (ADJUSTER), `bill1` (BILLING), `sup1` (SUPERVISOR), `aud1` (AUDITOR), `agent1`, `agent2` (AGENT).

The app seeds an empty demo database only when launched with the `-seedDemo` argument.

## Document map

| File | Purpose |
| --- | --- |
| [STATUS.md](STATUS.md) | What is done, verified, open, and known gaps |
| [TECHNOLOGY_RESEARCH.md](TECHNOLOGY_RESEARCH.md) | Sourced version research; web search returned HTTP 400, so pages were fetched directly |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Layers, data flow, security model |
| [BUILD_AND_RUN.md](BUILD_AND_RUN.md) | How to build and run on a Mac (Not run here) and what runs on Windows |
| [TESTING.md](TESTING.md) | Test inventory and how to run each suite |
| [OPERATIONS.md](OPERATIONS.md) | Jobs, backup, troubleshooting |
| [NETWORK.md](NETWORK.md) | No network use |
| [DEPLOYMENT.md](DEPLOYMENT.md) | Packaging notes (Not run) |
| [NATIVE_BRINGUP.md](NATIVE_BRINGUP.md) | First-build checklist for a Mac |
| [ENVIRONMENT_REQUEST_DRAFT.md](ENVIRONMENT_REQUEST_DRAFT.md) | Draft request for a macOS build environment; **not submitted** |
| [docs/INTERNAL_CONTRACT.md](docs/INTERNAL_CONTRACT.md), [docs/CONTRACT_DECISIONS.md](docs/CONTRACT_DECISIONS.md) | API contract; the decisions file wins where they differ |
| [docs/project-summary.html](docs/project-summary.html) | One-page summary |
| [docs/token-usage-and-time.html](docs/token-usage-and-time.html) | Token and time report (telemetry mostly unavailable) |

## Folder map

`App/` entry point and service container, `Core/` database, config, money, dates, errors, `Security/` authentication and permissions, `Services/` business rules, `UI/` UIKit screens, `Tests/` XCTest, `Resources/` schema, seed, plists, `scripts/` Node and PowerShell tooling, `project/` generated Xcode project, `docs/` contract and summaries.
