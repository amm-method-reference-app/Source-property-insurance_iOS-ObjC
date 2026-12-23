# Contract decisions (binding; these override INTERNAL_CONTRACT.md where they differ)

## Roles and permissions (PIPermissions role matrix)

| Permission | Granted to |
| --- | --- |
| PI_PERM_CUSTOMER_READ | ADMIN, UNDERWRITER, ADJUSTER, BILLING, SUPERVISOR, AUDITOR, AGENT |
| PI_PERM_CUSTOMER_WRITE | ADMIN, UNDERWRITER, AGENT |
| PI_PERM_POLICY_READ | ADMIN, UNDERWRITER, ADJUSTER, BILLING, SUPERVISOR, AUDITOR, AGENT |
| PI_PERM_POLICY_WRITE | ADMIN, UNDERWRITER, AGENT |
| PI_PERM_UNDERWRITE | ADMIN, UNDERWRITER, SUPERVISOR |
| PI_PERM_CLAIM_READ | ADMIN, ADJUSTER, SUPERVISOR, AUDITOR |
| PI_PERM_CLAIM_WRITE | ADMIN, ADJUSTER, SUPERVISOR |
| PI_PERM_CLAIM_FRAUD | ADMIN, SUPERVISOR, ADJUSTER |
| PI_PERM_PAYMENT_REQUEST | ADMIN, ADJUSTER, SUPERVISOR |
| PI_PERM_PAYMENT_APPROVE | ADMIN, SUPERVISOR |
| PI_PERM_BILLING_READ | ADMIN, UNDERWRITER, BILLING, SUPERVISOR, AUDITOR, AGENT |
| PI_PERM_BILLING_WRITE | ADMIN, BILLING |
| PI_PERM_REFUND_APPROVE | ADMIN, SUPERVISOR |
| PI_PERM_REINSURANCE | ADMIN, UNDERWRITER |
| PI_PERM_DOCUMENT | ADMIN, UNDERWRITER, ADJUSTER, BILLING, SUPERVISOR, AGENT |
| PI_PERM_REPORT | ADMIN, UNDERWRITER, ADJUSTER, BILLING, SUPERVISOR, AUDITOR |
| PI_PERM_ADMIN | ADMIN |
| PI_PERM_AUDIT_READ | ADMIN, AUDITOR, SUPERVISOR |
| PI_PERM_JOB_RUN | ADMIN, SUPERVISOR |

Tasks and notifications: any signed-in user may read their own; only the assignee or ADMIN may complete a task.

## Payments (claims)

- `requestPayment`: amount > 0, amount <= reserve_cents, and (pending total for the claim + amount) <= reserve_cents. Status PENDING_APPROVAL. Requires PI_PERM_PAYMENT_REQUEST.
- `decidePayment`: requires PI_PERM_PAYMENT_APPROVE; approver must differ from the requester (also enforced by the table CHECK). Amount >= `highValuePaymentCents` additionally requires the approver's role to be ADMIN.
- Approve: status PAID, paid_at set, claim.paid_cents += amount, claim.reserve_cents -= amount, activity PAYMENT written, all in one transaction.
- Reject: status REJECTED, nothing else changes.
- Settlement: `settleClaimId` requires no PENDING_APPROVAL payments, sets reserve_cents = 0, status SETTLED.
- `recordRecovery`: recovery_cents + amount must be <= paid_cents.

## Reserves

`setReserveCents` sets the outstanding reserve. It must be >= pending payment total, <= building_limit + contents_limit of the policy, and the claim must be OPEN.

## Policy lifecycle

- Quote -> QUOTED (or REFERRED when `needsReferral` is true, or DECLINED when the rating engine rejects the request). A referral creates an underwriting_referrals row with status OPEN.
- Referral decision: approve -> policy QUOTED and referral APPROVED; decline -> policy DECLINED and referral DECLINED. The decider must not be the producer (policy.producer_username). Requires PI_PERM_UNDERWRITE.
- Bind: QUOTED -> ACTIVE only; a REFERRED policy cannot be bound. Creates one invoice for the full premium, due 30 days after term_start, and a commission row (rate 1000 bps, amount = PIMoneyApplyBps(premium, 1000)).
- Endorse: ACTIVE only. Writes a policy_endorsements row (next seq), adjusts premium_cents by premium_delta and the building or contents limit by limit_delta (contents for the default). Premium delta may be negative but premium_cents must stay >= 0.
- Renew: ACTIVE only and term_end within 60 days of today. Creates a QUOTED renewal (term = next year, same limits, re-rated) linked through renewed_from_id. The original stays ACTIVE until expiry.
- Cancel: ACTIVE only; status CANCELLED; cancelled_at set; a pro rata refund row (PENDING_APPROVAL) is created for the unexpired days with PIRatingEngine's pro rata helper. The refund is not paid automatically.
- Reinstate: CANCELLED only and cancelled_at within 30 days of today; status ACTIVE; cancelled_at and cancel_reason cleared.

## Batch jobs (PIJobService, names RENEWAL, EXPIRATION, FRAUD, PAYMENT, RESERVE)

Each run writes one job_runs row. The message text always contains `as_of=YYYY-MM-DD`. If a SUCCESS run with the same job name and the same `as_of=` exists, the job returns that run's summary and does nothing. Otherwise it runs inside one transaction.

- RENEWAL: for each ACTIVE policy with term_end within 60 days of asOf and no existing renewal, create the renewal quote (same rule as the Renew operation, without the actor check on the date). Processed count = renewals created. Permission: the job requires PI_PERM_JOB_RUN (ADMIN, SUPERVISOR) and the renewal is created through `createRenewalForJobPolicyId:`, which checks PI_PERM_JOB_RUN rather than PI_PERM_POLICY_WRITE. The user-facing Renew operation keeps PI_PERM_POLICY_WRITE. Without this split a SUPERVISOR-triggered run failed and rolled back.
- EXPIRATION: ACTIVE policies with term_end < asOf become RENEWED when a renewal row exists, otherwise EXPIRED.
- FRAUD: for each OPEN claim, rules with a score: loss within 30 days of term_start (+40, rule `EARLY_LOSS`); reported more than 30 days after loss (+30, rule `LATE_REPORT`); three or more claims for the same customer within 365 days (+30, rule `FREQUENCY`). Each rule writes at most one claim_fraud_flags row (UNIQUE constraint). Score >= 60 sets FRAUD_REVIEW, activity FRAUD written.
- PAYMENT: invoices with status OPEN or PARTIAL and due_date < asOf become OVERDUE; a notification is written to every user with the BILLING role and `active = 1`.
- RESERVE: OPEN claims with reserve_cents = 0 and created at least 3 days before asOf get a task for the assignee (or SUPERVISOR when unassigned), title `Set reserve on <claim_no>`; no duplicate task for the same claim while one is OPEN.

## Demo seed and demo credentials

- `scripts/generate-seed.js` (Node.js) generates `Resources/seed.sql` deterministically from a fixed pseudo-random seed (no committed passwords).
- Demo passwords are generated randomly when the script runs. Plain text is written only to `scripts/out/demo-credentials.txt`, which is git-ignored. The generated `seed.sql` holds only PBKDF2-HMAC-SHA256 hashes and salts, computed with Node's crypto module (same algorithm as CCKeyDerivationPBKDF).
- Demo documents never contain plain-text passwords.
- Seed counts (targets until a recorded run): 100 customers, 150 policies, 10 users, 500+ operational rows across properties, endorsements, invoices, payments, claims, activities, documents metadata, tasks, notifications, audit rows.
- `PIDemoSeeder` runs `seed.sql` only on an empty database (no rows in customers, users or policies), and `resetDemoDatabase:` deletes all data only when the phrase is exactly `RESET DEMO DATA`, and only for the demo file path under Application Support.

## Trusted boundary

No UI code performs an authorization decision. Every service method checks `PIRequirePermission` first. Services never trust a client-supplied role or username: the actor is always `ctx.username`, taken from the server-side session.

## Session storage

Sessions live in memory (`PIAuthService`) and are lost on app restart; this is documented as a limitation.

## Transactions and denial audit (binding)

- `PIDatabase runInTransaction:` is re-entrant. A depth counter is kept per connection: the outermost call issues BEGIN IMMEDIATE and COMMIT or ROLLBACK; nested calls run their block directly and return its result. If any nested block fails, the outermost transaction is rolled back (the nested failure propagates as NO).
- Service methods may call other service methods inside their own transaction block; no SAVEPOINT is needed.
- `PIRequirePermission` writes its DENIED audit row outside any caller's transaction when it is called before the work starts. Denials are therefore kept even when the caller later fails.

## Result shapes (binding)

- Money results are always `NSNumber` cents, keys ending `_cents`.
- Dates are strings (`YYYY-MM-DD`); timestamps are UTC strings.
- Services never return rows containing `password_hash` or `password_salt`.
- Batch job result dictionary keys: `status` (SUCCESS or FAILED), `processed_count`, `message`, `as_of`.

## Test seams (binding)

- `PIClock setNowForTesting:` replaces the clock. All "today" logic goes through `PIDateTodayString` / `PITimestampNowString`.
- Unit tests use `PIDatabase` with `:memory:` only for pure SQL checks; service tests use a temporary file database created by `PITestSupport` (`PITestSupport newDatabaseWithSchema` applies `Resources/schema.sql`).
- The demo seed is never applied in XCTest; tests build their own minimal fixtures through services.

## Additions made after the first contract (binding)

- `App/PIServices.h/.m` (owned by the App agent): one container object, created once in `AppDelegate`, reached by the UI through `[PIServices sharedServices]`.
  Properties (read-only, set in init): `database`, `config`, `auth` (PIAuthService), `audit`, `customers`, `policies`, `underwriting`, `claims`, `billing`, `reinsurance`, `documents`, `workflow`, `reports`, `admin`, `jobs`.
  Session state (mutable): `context` (PIContext, nil when signed out) and `sessionToken`. `signOut` clears both and calls `logoutToken:`.
- `PIPolicyService` gains: `- (NSDictionary *)createRenewalForPolicyId:(int64_t)policyId asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;`
  `renewPolicyId:context:error:` calls it with `asOf` = today. The RENEWAL job calls it with the job's `asOf` date and the job's own context. The renewal rule "term_end within 60 days of asOf" is checked inside this method.
- `PIDocumentService` and `PIWorkflowService` are in the Services folder, owned by the Services-2 agent.
- Services use the `PIContext` passed in; they never read the session from `PIServices`.

## Renewal rule (binding)

Renewal is allowed when the policy is ACTIVE, its `term_end` is within 60 days after `asOf` (inclusive), and no policy already has `renewed_from_id` equal to its id. The new policy is QUOTED, with `term_start` = old `term_end`, `term_end` = `term_start` + 1 year (PIDateAddMonths 12), same limits, deductible and property, premium re-rated by `PIRatingEngine`, and `producer_username` copied from the original.

## Rating basis (binding, for PIRatingEngine)

Premium in cents = sum of components, each computed with PIMoneyApplyBps on the relevant limit:
- Building: 25 bps of building limit x construction factor (FRAME 12000 bps, MASONRY 10000, STEEL 9000) / 10000.
- Contents: 40 bps of contents limit.
- Liability: 10 bps of liability limit.
- Protection-class surcharge: 0 bps for classes 1-4, 1000 bps for 5-7, 2500 bps for 8-10 applied to the building component.
- Age surcharge: 1500 bps on the building component when year built is before 1970.
- Territory factor on the total: T1 10000, T2 10500, T3 11000, T4 12000, T5 13000 (bps).
- Flood zone surcharge on the total: NONE 0, X 500 bps, A 3000 bps, AE 4000 bps.
- Deductible credit on the total: deductible 500,000 cents or more: minus 500 bps; 1,000,000 or more: minus 1000 bps; otherwise none.
- `rating_detail` is a semicolon-separated text of the factors actually applied.
- Referral needed when: building limit > `maxUnderwriteLimitCents`, OR flood zone A or AE, OR protection class >= 8, OR year built < 1950.

## Language and API limits (binding, from the research in TECHNOLOGY_RESEARCH.md)

- Objective-C only (`.h`/`.m`), ARC, no Swift, no `.xib`/storyboard files (screens are built in code so every file is plain text).
- Do not use anything introduced after Xcode 8.3.3 / iOS 10.3.1 SDK: no `@available(...)` checks (Xcode 9 syntax), no `NSISO8601DateFormatter` (iOS 10), no `os_log`, no `UIStackView`-only assumptions beyond iOS 9, no `UIAlertController` before iOS 8 (fine: deployment is iOS 9).
- Date strings use `NSDateFormatter` with `en_US_POSIX` locale and UTC `timeZone`, never locale-dependent formatting.
- SQL must run on SQLite 3.8.10 (the iOS 9 library): no `RETURNING`, no `UPSERT` (`ON CONFLICT ... DO UPDATE`), no window functions, no `IIF`, no `FILTER`, no generated columns. `INSERT OR IGNORE` and `CASE` are fine.
- Password hashing: `CCKeyDerivationPBKDF` (CommonCrypto, `API_AVAILABLE(ios(5.0))`), algorithm `kCCPBKDF2`, PRF `kCCPRFHmacAlgSHA256`, 32-byte key. Random bytes: `SecRandomCopyBytes`.
- Logging: `NSLog` only; never log passwords, hashes, salts or tokens.

## Build targets (binding)

- Deployment target iOS 9.0; SDK iOS 10.3.1 (Xcode 8.3.3, the last Xcode 8 release).
- Compiler flags: `-fobjc-arc`, `-Wall -Werror` in the Xcode project. Nothing is compiled in this environment, so the Xcode project is marked Not run.
