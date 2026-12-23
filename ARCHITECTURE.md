# Architecture

Status: **Statically checked** for structure and cross-references. Not compiled or run (**Not run**); see [STATUS.md](STATUS.md).

## Flow

UIKit screens (`UI/`) call the services in `Services/` through the container `App/PIServices`. Every service method takes a server-side `PIContext` as its first argument, checks a permission (`Security/PIPermissions`) before any work, runs its SQL through `Core/PIDatabase` (SQLite C API) in a transaction where several rows change, and writes an audit row through `Services/PIAuditService`.

```
UI (UIKit, code-built)  ->  PIServices (session context)  ->  Services (permission, rules, audit)  ->  PIDatabase (SQLite C API)  ->  pi-demo.sqlite
                                                                         |
                                                                         +-> Rating / Reports / Jobs (pure or batch)
```

No layer below the UI trusts a role or user name sent from the UI. The actor is always `ctx.username` from the in-memory session.

## Areas and responsibilities

| Area | Folder / files | Responsibility |
| --- | --- | --- |
| Core | `Core/` | errors, integer-cents money, dates and a clock seam, configuration, the SQLite wrapper with re-entrant transactions, actor context |
| Security | `Security/` | PBKDF2 hashing with per-user salt, role-to-permission matrix, login, lockout, in-memory sessions |
| Audit | `Services/PIAuditService` | `audit_log` writes (success, denied, failure) and search |
| Customers and properties | `Services/PICustomerService` | customers, duplicate check, properties, history, bounded search |
| Rating and underwriting | `Services/PIRatingEngine` (pure), `PIUnderwritingService` | premium arithmetic, referral triggers, referral decisions, moratoriums |
| Policies | `Services/PIPolicyService` | quote, bind, endorse, renew, cancel, reinstate; status transitions |
| Claims | `Services/PIClaimService` | first notice of loss, assignment, reserves, payments with approval, recoveries, subrogation, fraud review, settlement |
| Billing | `Services/PIBillingService` | invoices, payments, balances, refunds, payment plans, overdue list, commissions |
| Reinsurance | `Services/PIReinsuranceService` | treaties and cessions |
| Documents | `Services/PIDocumentService` | synthetic document storage with magic-byte type check, size cap, SHA-256 verification, template rendering |
| Workflow | `Services/PIWorkflowService` | tasks and notifications |
| Reports | `Services/PIReportService` | CSV reports with injection-safe escaping, dashboard counts |
| Administration | `Services/PIAdminService` | lookups, job history, system information |
| Batch jobs | `Services/PIJobService` | RENEWAL, EXPIRATION, FRAUD, PAYMENT, RESERVE; idempotent per `as_of` date |
| Demo data | `Services/PIDemoSeeder`, `Resources/seed.sql` | loads synthetic data into an empty demo database only; reset needs a typed phrase |
| App | `App/` | application lifecycle, schema creation, service container |
| UI | `UI/` | login, menu, generic list/form/detail/dashboard controllers and the workflow screens |

## Persistence

- SQLite 3 through the C API (`libsqlite3`). See [TECHNOLOGY_RESEARCH.md](TECHNOLOGY_RESEARCH.md) for the version reasoning.
- Schema: `Resources/schema.sql` (version 1). Constraints (CHECK, UNIQUE, FOREIGN KEY) enforce money signs, status enumerations, dates and approval separation at the database, in addition to the services.
- Money: `INTEGER` cents everywhere; no floating-point money.
- Dates: `YYYY-MM-DD` text for business dates, UTC ISO-8601 text for timestamps.
- Concurrency: a single connection per app process with a busy timeout; no concurrent writers from this app.

## Security model (training system)

- Roles: ADMIN, UNDERWRITER, ADJUSTER, BILLING, SUPERVISOR, AUDITOR, AGENT. Permission matrix in `Security/PIPermissions.m` and [docs/CONTRACT_DECISIONS.md](docs/CONTRACT_DECISIONS.md).
- Passwords: PBKDF2-HMAC-SHA256 via `CCKeyDerivationPBKDF`, 32-byte key, a random 16-byte salt per user, iteration count stored per user (>= 10000). Compared in constant time.
- Login: a failed attempt increments a counter; reaching the threshold sets a lock-until time; the generic message does not reveal whether the user exists.
- Sessions: random 32-byte tokens held in memory with an expiry; lost when the app restarts (limitation).
- Denials are audited.

## Deviations from a full thick-client profile

- No separate application server: the phone app talks to its local database directly. This is the era-appropriate shape for an offline iOS app; a server is not needed for the row's scope.
- Screens are built in code, not in storyboards or xibs, so every source file is plain text.
- The UI does not make authorization decisions; menu hiding is cosmetic and the services enforce.

## Reference to the domain

The domain is the synthetic property-insurance scope listed in [README.md](README.md): customers and properties, policies, underwriting, claims, billing, reinsurance, documents, workflow, reports, administration, audit and batch jobs.
