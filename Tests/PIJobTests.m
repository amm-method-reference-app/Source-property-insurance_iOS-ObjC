#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"
#import "../Core/PIDates.h"
#import "../Services/PIJobService.h"

// Inserts a customer and a property and returns the property id (0 on failure).
static int64_t PJInsertProperty(PIDatabase *db) {
    if (![db run:@"INSERT INTO customers (customer_no, full_name, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES ('C-J1', 'Job Customer', '1 Elm', 'Springfield', 'IL', '62701', 'ACTIVE', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')" params:@[] error:nil]) { return 0; }
    int64_t customerId = [db lastInsertRowId];
    NSString *sql = @"INSERT INTO properties (customer_id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory, created_at) VALUES (?, '1 Elm', 'Springfield', 'IL', '62701', 'MASONRY', 2000, 3, 'OWNER_OCCUPIED', 50000000, 'X', 'T2', '2026-01-01T00:00:00Z')";
    if (![db run:sql params:@[@(customerId)] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Inserts a policy with explicit term dates and status; returns its id (0 on failure).
static int64_t PJInsertPolicy(PIDatabase *db, int64_t propertyId, NSString *policyNo, NSString *status, NSString *termStart, NSString *termEnd) {
    NSString *sql = @"INSERT INTO policies (policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, producer_username, created_by, created_at, updated_at) VALUES (?, (SELECT customer_id FROM properties WHERE id = ?), ?, ?, ?, ?, 20000000, 5000000, 1000000, 100000, 123450, 'test', 'test_agent', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')";
    if (![db run:sql params:@[policyNo, @(propertyId), @(propertyId), status, termStart, termEnd] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Inserts a claim with explicit dates, reserve and assignee; returns its id (0 on failure).
static int64_t PJInsertClaim(PIDatabase *db, int64_t policyId, NSString *claimNo, NSString *loss, NSString *reported, NSString *createdAt, int64_t reserve, NSString *assignee) {
    NSString *sql = @"INSERT INTO claims (claim_no, policy_id, customer_id, loss_date, reported_date, cause_code, description, status, assigned_to, reserve_cents, created_by, created_at, updated_at) VALUES (?, ?, (SELECT customer_id FROM policies WHERE id = ?), ?, ?, 'WATER', 'Pipe burst', 'OPEN', ?, ?, 'seed', ?, ?)";
    id assigneeParam = assignee ? (id)assignee : (id)[NSNull null];
    if (![db run:sql params:@[claimNo, @(policyId), @(policyId), loss, reported, assigneeParam, @(reserve), createdAt, createdAt] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Inserts an invoice due on the given date with the given status; returns its id (0 on failure).
static int64_t PJInsertInvoice(PIDatabase *db, int64_t policyId, NSString *invoiceNo, NSString *due, NSString *status) {
    NSString *sql = @"INSERT INTO invoices (invoice_no, policy_id, amount_cents, paid_cents, due_date, status, created_at) VALUES (?, ?, 100000, 0, ?, ?, '2026-05-01T08:00:00Z')";
    if (![db run:sql params:@[invoiceNo, @(policyId), due, status] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Returns the count of job_runs rows with the given name and status.
static int64_t PJRunCount(PIDatabase *db, NSString *name, NSString *status) {
    return [db scalarInt:@"SELECT COUNT(*) FROM job_runs WHERE job_name = ? AND status = ?" params:@[name, status] error:nil];
}

// Returns the single value of a column from a one-row query.
static id PJValue(PIDatabase *db, NSString *sql, NSArray *params, NSString *column) {
    NSArray *rows = [db query:sql params:params error:nil];
    return rows.count > 0 ? rows[0][column] : nil;
}

@interface PIJobTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, strong) PIJobService *jobs;
@end

@implementation PIJobTests

// Creates a schema database with an admin, a supervisor, a billing user and an adjuster, then the job service.
- (void)setUp {
    [super setUp];
    [PITestSupport setClockToISO:@"2026-06-15T12:00:00Z"];
    self.db = [PITestSupport newDatabaseWithSchema];
    XCTAssertNotNil(self.db);
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"ADMIN" username:@"test_admin" password:@"Password123456"]);
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"SUPERVISOR" username:@"test_supervisor" password:@"Password123456"]);
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"BILLING" username:@"test_billing" password:@"Password123456"]);
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"ADJUSTER" username:@"test_adjuster" password:@"Password123456"]);
    self.jobs = [[PIJobService alloc] initWithDatabase:self.db config:[PIConfig defaultConfig]];
}

// Closes the database and restores the clock.
- (void)tearDown {
    [PITestSupport removeDatabase:self.db];
    [PITestSupport resetClock];
    self.jobs = nil;
    self.db = nil;
    [super tearDown];
}

// The five job names are returned in run order.
- (void)testJobNamesInOrder {
    XCTAssertEqualObjects([self.jobs jobNames], (@[@"RENEWAL", @"EXPIRATION", @"FRAUD", @"PAYMENT", @"RESERVE"]));
}

// EXPIRATION moves past-due ACTIVE policies to EXPIRED, or to RENEWED when a renewal row exists.
- (void)testExpirationEffect {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t plain = PJInsertPolicy(self.db, propertyId, @"P-E1", @"ACTIVE", @"2025-06-01", @"2026-06-01");
    int64_t renewed = PJInsertPolicy(self.db, propertyId, @"P-E2", @"ACTIVE", @"2025-06-02", @"2026-06-02");
    PJInsertPolicy(self.db, propertyId, @"P-E3", @"ACTIVE", @"2026-01-01", @"2027-01-01");
    XCTAssertTrue([self.db run:@"INSERT INTO policies (policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, renewed_from_id, producer_username, created_by, created_at, updated_at) SELECT 'P-E2R', customer_id, property_id, 'QUOTED', '2026-06-02', '2027-06-02', 20000000, 5000000, 1000000, 100000, 123450, 'test', id, 'test_agent', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z' FROM policies WHERE id = ?" params:@[@(renewed)] error:nil]);
    NSError *error = nil;
    NSDictionary *result = [self.jobs runJobNamed:@"EXPIRATION" asOf:@"2026-06-15" context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertNotNil(result, @"%@", error);
    XCTAssertEqualObjects(result[@"status"], @"SUCCESS");
    XCTAssertEqualObjects(result[@"processed_count"], @2);
    XCTAssertEqualObjects(result[@"as_of"], @"2026-06-15");
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM policies WHERE id = ?", @[@(plain)], @"status"), @"EXPIRED");
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM policies WHERE id = ?", @[@(renewed)], @"status"), @"RENEWED");
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM policies WHERE policy_no = 'P-E3'", @[], @"status"), @"ACTIVE");
}

// Running EXPIRATION again for the same date does nothing and writes no second job_runs row.
- (void)testExpirationIsIdempotentForSameDate {
    int64_t propertyId = PJInsertProperty(self.db);
    PJInsertPolicy(self.db, propertyId, @"P-I1", @"ACTIVE", @"2025-06-01", @"2026-06-01");
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *first = [self.jobs runJobNamed:@"EXPIRATION" asOf:@"2026-06-15" context:admin error:&error];
    NSDictionary *second = [self.jobs runJobNamed:@"EXPIRATION" asOf:@"2026-06-15" context:admin error:&error];
    XCTAssertNotNil(second, @"%@", error);
    XCTAssertEqualObjects(second[@"message"], first[@"message"]);
    XCTAssertEqualObjects(second[@"processed_count"], first[@"processed_count"]);
    XCTAssertEqual(PJRunCount(self.db, @"EXPIRATION", @"SUCCESS"), 1);
}

// A different as_of date is a new run and can act again.
- (void)testNewDateRunsAgain {
    NSError *error = nil;
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    XCTAssertNotNil([self.jobs runJobNamed:@"EXPIRATION" asOf:@"2026-06-15" context:admin error:&error]);
    XCTAssertNotNil([self.jobs runJobNamed:@"EXPIRATION" asOf:@"2026-06-16" context:admin error:&error]);
    XCTAssertEqual(PJRunCount(self.db, @"EXPIRATION", @"SUCCESS"), 2);
}

// RENEWAL creates one QUOTED renewal for an ACTIVE policy ending within 60 days; a second run creates none.
- (void)testRenewalEffectAndIdempotency {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t due = PJInsertPolicy(self.db, propertyId, @"P-R1", @"ACTIVE", @"2025-08-01", @"2026-07-01");
    PJInsertPolicy(self.db, propertyId, @"P-R2", @"ACTIVE", @"2025-01-01", @"2027-01-01");
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *result = [self.jobs runJobNamed:@"RENEWAL" asOf:@"2026-06-15" context:admin error:&error];
    XCTAssertNotNil(result, @"%@", error);
    XCTAssertEqualObjects(result[@"processed_count"], @1);
    int64_t renewals = [self.db scalarInt:@"SELECT COUNT(*) FROM policies WHERE renewed_from_id = ? AND status = 'QUOTED'" params:@[@(due)] error:nil];
    XCTAssertEqual(renewals, 1);
    NSDictionary *again = [self.jobs runJobNamed:@"RENEWAL" asOf:@"2026-06-15" context:admin error:&error];
    XCTAssertEqualObjects(again[@"processed_count"], @1, @"same-date repeat returns the stored summary");
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM policies" params:@[] error:nil], 3);
}

// A SUPERVISOR (JOB_RUN, not POLICY_WRITE) can run RENEWAL with candidates; the run succeeds and creates the renewal.
- (void)testSupervisorCanRunRenewalWithCandidates {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t due = PJInsertPolicy(self.db, propertyId, @"P-RS1", @"ACTIVE", @"2025-08-01", @"2026-07-01");
    NSError *error = nil;
    NSDictionary *result = [self.jobs runJobNamed:@"RENEWAL" asOf:@"2026-06-15" context:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error];
    XCTAssertNotNil(result, @"%@", error);
    XCTAssertEqualObjects(result[@"processed_count"], @1);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM policies WHERE renewed_from_id = ?" params:@[@(due)] error:nil], 1);
}

// PAYMENT marks due OPEN and PARTIAL invoices OVERDUE and notifies every active BILLING user; a repeat does nothing.
- (void)testPaymentEffectAndNotifications {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t policyId = PJInsertPolicy(self.db, propertyId, @"P-P1", @"ACTIVE", @"2026-01-01", @"2027-01-01");
    int64_t overdue = PJInsertInvoice(self.db, policyId, @"INV-P1", @"2026-06-01", @"OPEN");
    int64_t partial = PJInsertInvoice(self.db, policyId, @"INV-P2", @"2026-06-05", @"PARTIAL");
    int64_t notYet = PJInsertInvoice(self.db, policyId, @"INV-P3", @"2026-07-01", @"OPEN");
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *result = [self.jobs runJobNamed:@"PAYMENT" asOf:@"2026-06-15" context:admin error:&error];
    XCTAssertEqualObjects(result[@"processed_count"], @2, @"%@", error);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM invoices WHERE id = ?", @[@(overdue)], @"status"), @"OVERDUE");
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM invoices WHERE id = ?", @[@(partial)], @"status"), @"OVERDUE");
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM invoices WHERE id = ?", @[@(notYet)], @"status"), @"OPEN");
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM notifications WHERE username = 'test_billing'" params:@[] error:nil], 1);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM notifications WHERE username = 'test_adjuster'" params:@[] error:nil], 0);
    XCTAssertEqualObjects([self.jobs runJobNamed:@"PAYMENT" asOf:@"2026-06-15" context:admin error:&error][@"processed_count"], @2);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM notifications" params:@[] error:nil], 1, @"repeat run must not notify again");
}

// FRAUD scores a claim with early loss and late report to 70, sets FRAUD_REVIEW, writes flags and an activity; a clean claim stays OPEN.
- (void)testFraudEffectAndFlags {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t policyId = PJInsertPolicy(self.db, propertyId, @"P-F1", @"ACTIVE", @"2026-06-10", @"2027-06-10");
    int64_t suspicious = PJInsertClaim(self.db, policyId, @"CLM-F1", @"2026-06-12", @"2026-08-01", @"2026-08-01T08:00:00Z", 0, nil);
    int64_t clean = PJInsertClaim(self.db, policyId, @"CLM-F2", @"2026-12-01", @"2026-12-02", @"2026-12-02T08:00:00Z", 0, nil);
    NSError *error = nil;
    NSDictionary *result = [self.jobs runJobNamed:@"FRAUD" asOf:@"2026-06-15" context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertNotNil(result, @"%@", error);
    XCTAssertEqualObjects(result[@"processed_count"], @1);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM claims WHERE id = ?", @[@(suspicious)], @"status"), @"FRAUD_REVIEW");
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT fraud_score FROM claims WHERE id = ?", @[@(suspicious)], @"fraud_score"), @70);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM claim_fraud_flags WHERE claim_id = ?" params:@[@(suspicious)] error:nil], 2);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM claim_activities WHERE claim_id = ? AND activity_type = 'FRAUD'" params:@[@(suspicious)] error:nil], 1);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM claims WHERE id = ?", @[@(clean)], @"status"), @"OPEN");
}

// Three claims for one customer within a year add the FREQUENCY rule once per claim, and the flag rows stay unique.
- (void)testFrequencyRuleAndUniqueFlags {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t policyId = PJInsertPolicy(self.db, propertyId, @"P-F2", @"ACTIVE", @"2026-01-01", @"2027-01-01");
    PJInsertClaim(self.db, policyId, @"CLM-Q1", @"2026-02-01", @"2026-02-02", @"2026-02-02T08:00:00Z", 0, nil);
    PJInsertClaim(self.db, policyId, @"CLM-Q2", @"2026-03-01", @"2026-03-02", @"2026-03-02T08:00:00Z", 0, nil);
    int64_t third = PJInsertClaim(self.db, policyId, @"CLM-Q3", @"2026-04-01", @"2026-04-02", @"2026-04-02T08:00:00Z", 0, nil);
    NSError *error = nil;
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    XCTAssertNotNil([self.jobs runJobNamed:@"FRAUD" asOf:@"2026-06-15" context:admin error:&error], @"%@", error);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM claim_fraud_flags WHERE rule_code = 'FREQUENCY'" params:@[] error:nil], 3);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT fraud_score FROM claims WHERE id = ?", @[@(third)], @"fraud_score"), @30);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM claims WHERE id = ?", @[@(third)], @"status"), @"OPEN");
}

// RESERVE creates one task for the assignee on each unreserved claim older than 3 days, and no duplicate while it stays open.
- (void)testReserveTasksAreCreatedOncePerClaim {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t policyId = PJInsertPolicy(self.db, propertyId, @"P-V1", @"ACTIVE", @"2026-01-01", @"2027-01-01");
    PJInsertClaim(self.db, policyId, @"CLM-V1", @"2026-06-01", @"2026-06-02", @"2026-06-01T08:00:00Z", 0, @"test_adjuster");
    PJInsertClaim(self.db, policyId, @"CLM-V2", @"2026-06-14", @"2026-06-14", @"2026-06-14T08:00:00Z", 0, @"test_adjuster");
    NSError *error = nil;
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSDictionary *result = [self.jobs runJobNamed:@"RESERVE" asOf:@"2026-06-15" context:admin error:&error];
    XCTAssertEqualObjects(result[@"processed_count"], @1, @"%@", error);
    NSArray *tasks = [self.db query:@"SELECT title, assigned_to, status FROM tasks" params:@[] error:nil];
    XCTAssertEqual(tasks.count, 1u);
    XCTAssertEqualObjects(tasks[0][@"title"], @"Set reserve on CLM-V1");
    XCTAssertEqualObjects(tasks[0][@"assigned_to"], @"test_adjuster");
    XCTAssertEqualObjects(tasks[0][@"status"], @"OPEN");
    XCTAssertEqualObjects([self.jobs runJobNamed:@"RESERVE" asOf:@"2026-06-16" context:admin error:&error][@"processed_count"], @0);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM tasks" params:@[] error:nil], 1, @"no duplicate while the task is OPEN");
}

// A claim without an assignee goes to the active supervisor.
- (void)testReserveFallsBackToSupervisor {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t policyId = PJInsertPolicy(self.db, propertyId, @"P-V2", @"ACTIVE", @"2026-01-01", @"2027-01-01");
    PJInsertClaim(self.db, policyId, @"CLM-V3", @"2026-06-01", @"2026-06-02", @"2026-06-01T08:00:00Z", 0, nil);
    NSError *error = nil;
    XCTAssertNotNil([self.jobs runJobNamed:@"RESERVE" asOf:@"2026-06-15" context:[PITestSupport contextForRole:@"ADMIN"] error:&error], @"%@", error);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT assigned_to FROM tasks WHERE title = 'Set reserve on CLM-V3'", @[], @"assigned_to"), @"test_supervisor");
}

// A PAYMENT failure rolls back the overdue update, leaves no notifications, and records one FAILED row with the same as_of.
- (void)testFailedRunLeavesNoPartialChangeAndWritesFailedRow {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t policyId = PJInsertPolicy(self.db, propertyId, @"P-X1", @"ACTIVE", @"2026-01-01", @"2027-01-01");
    int64_t invoiceId = PJInsertInvoice(self.db, policyId, @"INV-X1", @"2026-06-01", @"OPEN");
    XCTAssertTrue([self.db executeScript:@"CREATE TRIGGER pi_test_block_notify BEFORE INSERT ON notifications BEGIN SELECT RAISE(ABORT, 'blocked'); END;" error:nil]);
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *result = [self.jobs runJobNamed:@"PAYMENT" asOf:@"2026-06-15" context:admin error:&error];
    XCTAssertNil(result);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM invoices WHERE id = ?", @[@(invoiceId)], @"status"), @"OPEN", @"the overdue update must be rolled back");
    XCTAssertEqual(PJRunCount(self.db, @"PAYMENT", @"FAILED"), 1);
    XCTAssertEqual(PJRunCount(self.db, @"PAYMENT", @"SUCCESS"), 0);
    XCTAssertNotNil(PJValue(self.db, @"SELECT message FROM job_runs WHERE status = 'FAILED'", @[], @"message"));
    XCTAssertGreaterThanOrEqual([self.db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE action = 'JOB_RUN' AND outcome = 'FAILURE'" params:@[] error:nil], 1);
    // With the trigger removed, the same date can now succeed because no SUCCESS row exists.
    XCTAssertTrue([self.db executeScript:@"DROP TRIGGER pi_test_block_notify;" error:nil]);
    NSDictionary *retry = [self.jobs runJobNamed:@"PAYMENT" asOf:@"2026-06-15" context:admin error:&error];
    XCTAssertEqualObjects(retry[@"status"], @"SUCCESS", @"%@", error);
    XCTAssertEqualObjects(PJValue(self.db, @"SELECT status FROM invoices WHERE id = ?", @[@(invoiceId)], @"status"), @"OVERDUE");
}

// A FAILED message never contains SQL text: only the generic database phrase or a short safe description.
- (void)testFailureTextHasNoSQL {
    int64_t propertyId = PJInsertProperty(self.db);
    int64_t policyId = PJInsertPolicy(self.db, propertyId, @"P-X2", @"ACTIVE", @"2026-01-01", @"2027-01-01");
    PJInsertInvoice(self.db, policyId, @"INV-X2", @"2026-06-01", @"OPEN");
    XCTAssertTrue([self.db executeScript:@"CREATE TRIGGER pi_test_block_notify2 BEFORE INSERT ON notifications BEGIN SELECT RAISE(ABORT, 'blocked'); END;" error:nil]);
    NSError *error = nil;
    XCTAssertNil([self.jobs runJobNamed:@"PAYMENT" asOf:@"2026-06-15" context:[PITestSupport contextForRole:@"ADMIN"] error:&error]);
    NSString *message = PJValue(self.db, @"SELECT message FROM job_runs WHERE status = 'FAILED'", @[], @"message");
    XCTAssertTrue([message hasPrefix:@"as_of=2026-06-15"]);
    XCTAssertFalse([message containsString:@"INSERT"]);
    XCTAssertFalse([message containsString:@"SELECT"]);
    XCTAssertTrue([self.db executeScript:@"DROP TRIGGER pi_test_block_notify2;" error:nil]);
}

// SUPERVISOR holds JOB_RUN and may run EXPIRATION; AUDITOR and AGENT are denied and the denial is audited.
- (void)testPermissions {
    NSError *error = nil;
    XCTAssertNotNil([self.jobs runJobNamed:@"EXPIRATION" asOf:@"2026-06-15" context:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error], @"%@", error);
    XCTAssertNil([self.jobs runJobNamed:@"EXPIRATION" asOf:@"2026-06-16" context:[PITestSupport contextForRole:@"AUDITOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    error = nil;
    XCTAssertNil([self.jobs runJobNamed:@"PAYMENT" asOf:@"2026-06-15" context:[PITestSupport contextForRole:@"AGENT"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    XCTAssertGreaterThanOrEqual([self.db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'" params:@[] error:nil], 2);
}

// Unknown job names and malformed dates are validation errors and write no job_runs row.
- (void)testUnknownJobAndBadDate {
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    XCTAssertNil([self.jobs runJobNamed:@"NIGHTLY" asOf:@"2026-06-15" context:admin error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertNil([self.jobs runJobNamed:@"PAYMENT" asOf:@"2026-02-30" context:admin error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM job_runs" params:@[] error:nil], 0);
}

// The default as_of from the injected clock produces a summary that carries that date.
- (void)testClockDrivenAsOfDate {
    NSError *error = nil;
    NSDictionary *result = [self.jobs runJobNamed:@"RESERVE" asOf:PIDateTodayString() context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertEqualObjects(result[@"as_of"], @"2026-06-15", @"%@", error);
    XCTAssertTrue([result[@"message"] hasPrefix:@"as_of=2026-06-15"]);
}

@end
