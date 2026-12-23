# Internal contract (for developers and build agents)

Scope: names and signatures every module must use. Not user documentation. Target: Xcode 8.3.3, iOS SDK 10.3.1, deployment target iOS 9.0, Objective-C with ARC, SQLite C API (`libsqlite3`). Nothing here has been compiled (Not run).

## Global conventions

- Language: Objective-C (`.h` / `.m`), ARC, Foundation + UIKit + CommonCrypto + libsqlite3 only. No third-party code.
- Prefix: every class, constant and enum begins with `PI`. Files live in the folder named below.
- Money: `int64_t` cents everywhere. Never `float`/`double` for money. Parse with `PIMoneyParseString`, format with `PIMoneyFormatCents`.
- Dates: `NSString` `YYYY-MM-DD` for business dates; UTC `YYYY-MM-DDTHH:MM:SSZ` for timestamps. Compare as strings (valid for ISO format).
- Records: services return `NSDictionary<NSString *, id>` keyed by column name (snake_case), `NSArray` of those for lists. Booleans/ints are `NSNumber`; NULL is absent or `NSNull`.
- Errors: `NSError **` out-parameter on every fallible method, domain `PIErrorDomain`, codes from `PIErrorCode`. Failure returns `NO`/`nil`.
- Authorization: every service public method takes a `PIContext *ctx` as its first argument and calls `PIRequirePermission(db, ctx, PI_PERM_X, error)` before any read or write.
- Audit: state-changing methods call `PIAuditWrite(db, ctx.username, action, entityType, entityId, outcome, detail, error)` inside the same transaction. Denials are written with outcome `DENIED`.
- Transactions: multi-row writes go through `[db runInTransaction:^BOOL(NSError **e) { ... } error:error]` (BEGIN IMMEDIATE, COMMIT or ROLLBACK).
- SQL: parameterized only (`?` placeholders). No string concatenation of user input into SQL. Identifiers come from code constants.
- No passwords, hashes or session tokens in logs, audit detail, or error text.

## Folder map and classes

| Folder | Files | Responsibility |
| --- | --- | --- |
| `Core/` | `PIError.h/.m`, `PIMoney.h/.m`, `PIDates.h/.m`, `PIDatabase.h/.m`, `PIConfig.h/.m`, `PIContext.h/.m`, `PIClock.h/.m` | errors, money, dates, SQLite wrapper, configuration, actor context, injectable clock |
| `Security/` | `PISecurity.h/.m`, `PIPermissions.h/.m`, `PIAuthService.h/.m` | hashing, role matrix, login/session/lockout |
| `Services/` | `PIAuditService.h/.m`, `PICustomerService.h/.m`, `PIRatingEngine.h/.m`, `PIPolicyService.h/.m`, `PIUnderwritingService.h/.m`, `PIClaimService.h/.m`, `PIBillingService.h/.m`, `PIReinsuranceService.h/.m`, `PIDocumentService.h/.m`, `PIWorkflowService.h/.m`, `PIReportService.h/.m`, `PIAdminService.h/.m`, `PIJobService.h/.m` | business rules and persistence |
| `Services/` (seed) | `PIDemoSeeder.h/.m` | loads `Resources/seed.sql` into an EMPTY demo database only |
| `App/` | `AppDelegate.h/.m`, `main.m` | app lifecycle, database open, service wiring |
| `UI/` | `PILoginViewController`, `PIMenuViewController`, `PIListViewController`, `PIFormViewController`, `PIDetailViewController`, `PIDashboardViewController`, `PIAlert` | UIKit screens (see below) |
| `Tests/` | `PITestSupport.h/.m`, one `*Tests.m` per service area (XCTest) | automated tests |

## Core API

```objc
// PIError.h
extern NSString *const PIErrorDomain;
typedef NS_ENUM(NSInteger, PIErrorCode) {
  PIErrorValidation = 1, PIErrorNotFound, PIErrorPermissionDenied, PIErrorAuthentication,
  PIErrorLocked, PIErrorConflict, PIErrorInvalidTransition, PIErrorDatabase, PIErrorInternal
};
NSError *PIMakeError(PIErrorCode code, NSString *message);

// PIMoney.h
int64_t PIMoneyParseString(NSString *text, BOOL *ok);          // "1234.5" -> 123450; rejects >2 decimals, negatives, letters
NSString *PIMoneyFormatCents(int64_t cents);                    // 123450 -> "1,234.50"
int64_t PIMoneyApplyBps(int64_t cents, NSInteger bps);          // half-up: round(cents * bps / 10000)
int64_t PIMoneyApplyPercent(int64_t cents, NSInteger percent);  // same, percent integer

// PIDates.h
NSString *PIDateTodayString(void);                               // uses PIClock
NSString *PITimestampNowString(void);                            // UTC ISO-8601, uses PIClock
BOOL PIDateIsValid(NSString *text);                              // strict YYYY-MM-DD with real calendar check
NSString *PIDateAddDays(NSString *date, NSInteger days);
NSString *PIDateAddMonths(NSString *date, NSInteger months);     // clamps day to month end
NSInteger PIDateDaysBetween(NSString *from, NSString *to);

// PIClock.h
@interface PIClock : NSObject
+ (NSDate *)now;
+ (void)setNowForTesting:(NSDate *)date;   // nil restores the real clock
@end

// PIConfig.h   (values from Resources/app.config.plist or defaults; no secrets)
@interface PIConfig : NSObject
@property (nonatomic, readonly) NSInteger lockoutThreshold;          // default 5
@property (nonatomic, readonly) NSInteger lockoutMinutes;            // default 15
@property (nonatomic, readonly) NSInteger sessionMinutes;            // default 30
@property (nonatomic, readonly) NSInteger passwordHashIterations;    // default 20000 (stored per user)
@property (nonatomic, readonly) NSInteger searchLimit;               // default 200
@property (nonatomic, readonly) int64_t highValuePaymentCents;       // default 500000 (5,000.00): needs second approver
@property (nonatomic, readonly) int64_t maxUnderwriteLimitCents;     // default 1000000000 (10,000,000.00)
+ (instancetype)defaultConfig;
+ (instancetype)configFromPlistAtPath:(NSString *)path;
@end

// PIDatabase.h
@interface PIDatabase : NSObject
- (instancetype)initWithPath:(NSString *)path;                       // ":memory:" allowed for unit tests only
- (BOOL)open:(NSError **)error;                                       // sets PRAGMA foreign_keys=ON, busy_timeout 5000
- (void)close;
- (BOOL)executeScript:(NSString *)sql error:(NSError **)error;        // multiple statements, no parameters
- (BOOL)run:(NSString *)sql params:(NSArray *)params error:(NSError **)error;
- (NSArray<NSDictionary *> *)query:(NSString *)sql params:(NSArray *)params error:(NSError **)error;
- (int64_t)scalarInt:(NSString *)sql params:(NSArray *)params error:(NSError **)error;
- (int64_t)lastInsertRowId;
- (BOOL)runInTransaction:(BOOL (^)(NSError **error))work error:(NSError **)error;
- (BOOL)tableIsEmpty:(NSString *)table error:(NSError **)error;      // table name from code constants only
- (BOOL)isOpen;
@end
// params: NSString, NSNumber (int64/double/BOOL), NSNull for NULL. Other types are rejected.

// PIContext.h
@interface PIContext : NSObject
@property (nonatomic, readonly) NSString *username;
@property (nonatomic, readonly) NSString *role;
@property (nonatomic, readonly) NSString *sessionToken;   // never logged
+ (instancetype)contextWithUsername:(NSString *)username role:(NSString *)role sessionToken:(NSString *)token;
@end
```

## Security API

```objc
// PIPermissions.h
extern NSString *const PI_PERM_CUSTOMER_READ, *const PI_PERM_CUSTOMER_WRITE;
extern NSString *const PI_PERM_POLICY_READ, *const PI_PERM_POLICY_WRITE;
extern NSString *const PI_PERM_UNDERWRITE;          // referral decisions, moratoriums
extern NSString *const PI_PERM_CLAIM_READ, *const PI_PERM_CLAIM_WRITE;
extern NSString *const PI_PERM_CLAIM_FRAUD;         // fraud review decisions
extern NSString *const PI_PERM_PAYMENT_REQUEST, *const PI_PERM_PAYMENT_APPROVE;
extern NSString *const PI_PERM_BILLING_READ, *const PI_PERM_BILLING_WRITE;
extern NSString *const PI_PERM_REFUND_APPROVE;
extern NSString *const PI_PERM_REINSURANCE;
extern NSString *const PI_PERM_DOCUMENT;
extern NSString *const PI_PERM_REPORT;
extern NSString *const PI_PERM_ADMIN;               // users, roles, lookups, config
extern NSString *const PI_PERM_AUDIT_READ;
extern NSString *const PI_PERM_JOB_RUN;
@interface PIPermissions : NSObject
+ (BOOL)role:(NSString *)role grants:(NSString *)permission;
+ (NSArray<NSString *> *)allRoles;   // ADMIN, UNDERWRITER, ADJUSTER, BILLING, SUPERVISOR, AUDITOR, AGENT
@end
BOOL PIRequirePermission(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error);
// Denied -> writes audit DENIED row (best effort), returns NO with PIErrorPermissionDenied.

// PISecurity.h
@interface PISecurity : NSObject
+ (NSString *)newSaltHex;                                        // 16 random bytes, SecRandomCopyBytes
+ (NSString *)newSessionTokenHex;                                // 32 random bytes
+ (NSString *)pbkdf2HexForPassword:(NSString *)password saltHex:(NSString *)saltHex iterations:(NSUInteger)iterations;  // PBKDF2-HMAC-SHA256, 32-byte output, CCKeyDerivationPBKDF
+ (BOOL)password:(NSString *)password matchesHash:(NSString *)hashHex saltHex:(NSString *)saltHex iterations:(NSUInteger)iterations; // constant-time compare
+ (BOOL)validatePasswordPolicy:(NSString *)password error:(NSError **)error;   // >= 12 chars, letter and digit
+ (NSString *)sha256HexOfData:(NSData *)data;
@end

// PIAuthService.h
@interface PIAuthService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
- (PIContext *)loginWithUsername:(NSString *)username password:(NSString *)password error:(NSError **)error;
- (PIContext *)contextForToken:(NSString *)token error:(NSError **)error;   // expired or unknown -> PIErrorAuthentication
- (BOOL)logoutToken:(NSString *)token;
- (BOOL)changePasswordForContext:(PIContext *)ctx oldPassword:(NSString *)oldPw newPassword:(NSString *)newPw error:(NSError **)error;
- (BOOL)resetPasswordForUsername:(NSString *)username newPassword:(NSString *)newPw actor:(PIContext *)ctx error:(NSError **)error;  // ADMIN only
- (NSDictionary *)createUserWithUsername:(NSString *)username displayName:(NSString *)name role:(NSString *)role password:(NSString *)password actor:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)listUsersForContext:(PIContext *)ctx error:(NSError **)error;   // never returns hash or salt
- (BOOL)setActive:(BOOL)active forUsername:(NSString *)username actor:(PIContext *)ctx error:(NSError **)error;
@end
```

Login: verify hash with per-user salt and iteration count from the row; increment `failed_attempts`; set `locked_until` at threshold; reset on success; sessions live in an in-memory map with expiry (documented as a limitation: lost on app restart).

## Service API (all methods take `PIContext *ctx` first; all return `nil`/`NO` with error on failure)

```objc
// PIAuditService.h
BOOL PIAuditWrite(PIDatabase *db, NSString *actor, NSString *action, NSString *entityType, NSString *entityId, NSString *outcome, NSString *detail, NSError **error);
@interface PIAuditService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db;
- (NSArray *)searchAuditForContext:(PIContext *)ctx entityType:(NSString *)type actor:(NSString *)actor limit:(NSInteger)limit error:(NSError **)error;
@end

// PICustomerService.h
@interface PICustomerService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
- (NSDictionary *)createCustomer:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;      // fields: full_name, date_of_birth, email, phone, address_line, city, region, postal_code. Duplicate check on name + date_of_birth + postal_code -> PIErrorConflict
- (BOOL)updateCustomerId:(int64_t)customerId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;
- (NSDictionary *)customerById:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)searchCustomers:(NSString *)query context:(PIContext *)ctx error:(NSError **)error;   // LIKE with bounded limit, query <= 80 chars
- (NSDictionary *)addProperty:(NSDictionary *)fields customerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;   // fields: address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory
- (NSArray *)propertiesForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)policiesForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)historyForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;    // audit rows for the customer
@end

// PIRatingEngine.h  (pure; no database access)
typedef struct { int64_t premiumCents; NSInteger basisPoints; NSString *detail; } PIRatingResult; // detail = human text of factors
@interface PIRatingEngine : NSObject
+ (PIRatingResult)rateBuildingCents:(int64_t)buildingCents contentsCents:(int64_t)contentsCents liabilityCents:(int64_t)liabilityCents
                        construction:(NSString *)construction protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year
                           territory:(NSString *)territory floodZone:(NSString *)zone deductibleCents:(int64_t)deductible;
+ (BOOL)needsReferralForBuildingCents:(int64_t)buildingCents floodZone:(NSString *)zone protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year currentYear:(NSInteger)currentYear;
+ (int64_t)pricedPremiumForEndorsementCents:(int64_t)annualPremiumCents remainingDays:(NSInteger)remaining termDays:(NSInteger)termDays;   // pro rata, half-up
@end

// PIPolicyService.h
@interface PIPolicyService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
- (NSDictionary *)quoteForPropertyId:(int64_t)propertyId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;   // fields: term_start, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, producer_username. Creates QUOTED or REFERRED policy
- (BOOL)bindPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;          // QUOTED -> ACTIVE, creates first invoice and commission
- (BOOL)endorsePolicyId:(int64_t)policyId description:(NSString *)text premiumDeltaCents:(int64_t)delta limitDeltaCents:(int64_t)limitDelta context:(PIContext *)ctx error:(NSError **)error;
- (NSDictionary *)renewPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;  // ACTIVE -> EXPIRED/RENEWED, new QUOTED policy linked by renewed_from_id
- (BOOL)cancelPolicyId:(int64_t)policyId reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;   // ACTIVE -> CANCELLED, pro rata refund row
- (BOOL)reinstatePolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;    // CANCELLED within 30 days -> ACTIVE
- (NSDictionary *)policyById:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)searchPoliciesWithStatus:(NSString *)status context:(PIContext *)ctx error:(NSError **)error;  // status may be nil for all
- (NSArray *)endorsementsForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
@end

// PIUnderwritingService.h
@interface PIUnderwritingService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db;
- (NSArray *)openReferralsContext:(PIContext *)ctx error:(NSError **)error;
- (BOOL)decideReferralId:(int64_t)referralId approve:(BOOL)approve note:(NSString *)note context:(PIContext *)ctx error:(NSError **)error;  // approve -> policy QUOTED; decline -> policy DECLINED; decider must not be the producer
- (NSDictionary *)addMoratoriumTerritory:(NSString *)territory start:(NSString *)start end:(NSString *)end reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)moratoriumsContext:(PIContext *)ctx error:(NSError **)error;
- (BOOL)territoryIsUnderMoratorium:(NSString *)territory onDate:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;
@end

// PIClaimService.h
@interface PIClaimService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
- (NSDictionary *)fileClaimForPolicyId:(int64_t)policyId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;  // fields: loss_date, cause_code, description, reserve_cents. Loss date must be inside policy term; reported date = today; status OPEN
- (NSArray *)searchClaimsWithStatus:(NSString *)status context:(PIContext *)ctx error:(NSError **)error;
- (NSDictionary *)claimById:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)assignClaimId:(int64_t)claimId toUsername:(NSString *)username context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)setReserveCents:(int64_t)cents claimId:(int64_t)claimId reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;   // may not exceed building_limit + contents_limit of the policy
- (BOOL)addNoteClaimId:(int64_t)claimId text:(NSString *)text context:(PIContext *)ctx error:(NSError **)error;
- (NSInteger)requestPaymentClaimId:(int64_t)claimId payee:(NSString *)payee cents:(int64_t)cents context:(PIContext *)ctx error:(NSError **)error;  // returns payment id; pending; paid total + pending must not exceed reserve
- (BOOL)decidePaymentId:(int64_t)paymentId approve:(BOOL)approve context:(PIContext *)ctx error:(NSError **)error;   // approver must differ from requester; amounts >= highValuePaymentCents need PI_PERM_PAYMENT_APPROVE from SUPERVISOR/ADMIN
- (BOOL)recordRecoveryClaimId:(int64_t)claimId cents:(int64_t)cents source:(NSString *)source context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)setSubrogationClaimId:(int64_t)claimId status:(NSString *)status context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)setFraudScoreClaimId:(int64_t)claimId score:(NSInteger)score context:(PIContext *)ctx error:(NSError **)error;   // score >= 60 -> FRAUD_REVIEW
- (BOOL)decideFraudClaimId:(int64_t)claimId clear:(BOOL)clear context:(PIContext *)ctx error:(NSError **)error;      // clear -> OPEN, otherwise DENIED
- (BOOL)settleClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;   // OPEN -> SETTLED; reserve released
- (BOOL)closeClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;    // SETTLED -> CLOSED
- (NSArray *)activitiesForClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;
@end

// PIBillingService.h
@interface PIBillingService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
- (NSDictionary *)createInvoiceForPolicyId:(int64_t)policyId amountCents:(int64_t)cents dueDate:(NSString *)due context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)recordPaymentInvoiceId:(int64_t)invoiceId amountCents:(int64_t)cents method:(NSString *)method reference:(NSString *)ref context:(PIContext *)ctx error:(NSError **)error;  // amount > balance rejected; status PARTIAL/PAID
- (NSDictionary *)balanceForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;  // keys: invoiced_cents, paid_cents, outstanding_cents
- (NSInteger)requestRefundPolicyId:(int64_t)policyId cents:(int64_t)cents reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)decideRefundId:(int64_t)refundId approve:(BOOL)approve context:(PIContext *)ctx error:(NSError **)error;   // REFUND_APPROVE permission; requester != approver
- (BOOL)createPaymentPlanPolicyId:(int64_t)policyId installments:(NSInteger)n startDate:(NSString *)start context:(PIContext *)ctx error:(NSError **)error;  // installment = ceil(premium/n) with remainder added to last
- (NSArray *)invoicesForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)overdueInvoicesAsOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)commissionsContext:(PIContext *)ctx error:(NSError **)error;
@end

// PIReinsuranceService.h
@interface PIReinsuranceService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db;
- (NSDictionary *)addTreatyCode:(NSString *)code reinsurer:(NSString *)name shareBps:(NSInteger)share retentionCents:(int64_t)retention effectiveYear:(NSInteger)year context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)treatiesContext:(PIContext *)ctx error:(NSError **)error;
- (BOOL)cedePolicyId:(int64_t)policyId treatyId:(int64_t)treatyId context:(PIContext *)ctx error:(NSError **)error;  // premium and limit ceded = share of amounts above retention; UNIQUE per policy+treaty
- (NSArray *)cessionsForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
@end

// PIDocumentService.h
@interface PIDocumentService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db storageDirectory:(NSString *)dir;
- (NSDictionary *)storeDocumentData:(NSData *)data originalName:(NSString *)name ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;  // sniffs content type by magic bytes (%PDF, \x89PNG, else UTF-8 text); max 2 MB; stored name is random hex, never the original name
- (NSData *)readDocumentId:(int64_t)documentId context:(PIContext *)ctx error:(NSError **)error;   // verifies sha256 before returning
- (NSArray *)documentsForOwnerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;
- (NSString *)renderTemplateCode:(NSString *)code values:(NSDictionary *)values ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;  // placeholders {{name}}, unknown placeholder -> error
@end

// PIWorkflowService.h  (tasks + notifications)
@interface PIWorkflowService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db;
- (NSInteger)addTaskTitle:(NSString *)title assignedTo:(NSString *)user dueDate:(NSString *)due ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)completeTaskId:(int64_t)taskId context:(PIContext *)ctx error:(NSError **)error;   // only assignee or ADMIN
- (NSArray *)tasksForUsername:(NSString *)user openOnly:(BOOL)openOnly context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)notificationsForUsername:(NSString *)user context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)markNotificationRead:(int64_t)notificationId context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)notifyUsername:(NSString *)user message:(NSString *)message context:(PIContext *)ctx error:(NSError **)error;
@end

// PIReportService.h
@interface PIReportService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db;
- (NSString *)csvEscapeField:(NSString *)value;                         // quotes fields containing , " CR LF; doubles quotes; leading = + - @ prefixed with '
- (NSString *)policyReportCSVWithStatus:(NSString *)status fromDate:(NSString *)from toDate:(NSString *)to context:(PIContext *)ctx error:(NSError **)error;
- (NSString *)claimsReportCSVFromDate:(NSString *)from toDate:(NSString *)to context:(PIContext *)ctx error:(NSError **)error;
- (NSString *)billingReportCSVAsOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;
- (NSDictionary *)dashboardCountsContext:(PIContext *)ctx error:(NSError **)error;   // keys: active_policies, open_claims, overdue_invoices, open_referrals, outstanding_cents
- (NSString *)generatedHeaderForReportTitle:(NSString *)title;    // includes UTC timestamp and actor
@end

// PIAdminService.h
@interface PIAdminService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db;
- (NSArray *)lookupsForCategory:(NSString *)category context:(PIContext *)ctx error:(NSError **)error;
- (BOOL)setLookupActive:(BOOL)active category:(NSString *)category code:(NSString *)code context:(PIContext *)ctx error:(NSError **)error;
- (NSArray *)jobRunsContext:(PIContext *)ctx error:(NSError **)error;
- (NSDictionary *)systemInfoContext:(PIContext *)ctx error:(NSError **)error;   // schema_version, row counts per main table, db file path basename only
@end

// PIJobService.h  (repeatable batch jobs; each run is a job_runs row)
@interface PIJobService : NSObject
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
- (NSDictionary *)runJobNamed:(NSString *)name asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;  // names: RENEWAL, EXPIRATION, FRAUD, PAYMENT, RESERVE. Idempotent for the same date. Returns {status, processed_count, message}
- (NSArray *)jobNames;
@end

// PIDemoSeeder.h
@interface PIDemoSeeder : NSObject
+ (BOOL)seedIfEmptyDatabase:(PIDatabase *)db seedSQLPath:(NSString *)path error:(NSError **)error;  // refuses if any of customers/users/policies is non-empty
+ (BOOL)resetDemoDatabase:(PIDatabase *)db confirmationPhrase:(NSString *)phrase error:(NSError **)error;   // phrase must equal "RESET DEMO DATA"
@end
```

## UI (UIKit, iOS 9 target)

- `AppDelegate` opens `PIDatabase` at `Library/Application Support/pi-demo.sqlite`, creates the schema from `Resources/schema.sql` if `schema_version` is missing, seeds an empty demo database only when launched with `-seedDemo` (CONTRACT_DECISIONS), wires services.
- `PILoginViewController`: username, password, sign in; shows lockout message from `PIErrorLocked`.
- `PIMenuViewController`: role-filtered sections (Customers, Policies, Claims, Underwriting, Billing, Reinsurance, Documents, Tasks, Reports, Administration, Operations). Hidden items match `PIPermissions`; the service still enforces.
- `PIListViewController`: table of records from a data-source block; search field; empty state text; pull to refresh.
- `PIFormViewController`: field descriptors (`key`, `title`, `kind` = text/money/date/choice, `required`); validates and returns a dictionary; disables the submit button while work runs (duplicate-submit prevention).
- `PIDetailViewController`: key/value rows plus action buttons that call services.
- `PIDashboardViewController`: counts from `dashboardCountsContext:`.
- Long work runs on a background queue; UI updates on main queue.
- Every screen shows safe error text from `NSError.localizedDescription` (no SQL or stack text).

## Resources

- `Resources/schema.sql` (version 1) — applied by `PIDatabase` on first run.
- `Resources/seed.sql` — generated by `scripts/generate-seed.js` (deterministic, synthetic, no credentials). Contains no password hashes that can be used for login without the documented demo-accounts procedure (see OPERATIONS.md).
- `Resources/app.config.plist` — non-secret configuration values.
