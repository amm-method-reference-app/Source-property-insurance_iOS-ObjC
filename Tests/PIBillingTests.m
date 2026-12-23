#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "../Core/PIClock.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIError.h"
#import "../Services/PIBillingService.h"

#pragma mark - Fixture helpers

// UTC noon for the given day, so the UTC business date string is stable.
static NSDate *PIBillingTestInstant(NSString *day) {
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
  formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
  return [formatter dateFromString:[day stringByAppendingString:@" 12:00:00"]];
}

static PIContext *PIBillingTestActor(NSString *username, NSString *role) {
  return [PIContext contextWithUsername:username role:role sessionToken:@"test-session"];
}

static int64_t PIBillingTestCount(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  return [db scalarInt:sql params:params error:&error];
}

static BOOL PIBillingTestRun(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  return [db run:sql params:params error:&error];
}

static NSDictionary *PIBillingTestRowOf(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  NSArray *rows = [db query:sql params:params error:&error];
  return rows.count > 0 ? rows[0] : nil;
}

static BOOL PIBillingTestIsError(NSError *error, PIErrorCode code) {
  return error != nil && [error.domain isEqualToString:PIErrorDomain] && error.code == code;
}

static void PIBillingTestAddUser(PIDatabase *db, NSString *username, NSString *role) {
  PIBillingTestRun(db, @"INSERT INTO users (username, display_name, role, password_hash, password_salt, hash_iterations, active, must_change_password, failed_attempts, locked_until, created_at) VALUES (?, ?, ?, 'test-hash', 'test-salt', 20000, 1, 0, 0, NULL, '2026-01-01T00:00:00Z')",
                   @[username, username, role]);
}

// Inserts customer, property and policy rows directly; returns the policy id.
static int64_t PIBillingTestMakePolicy(PIDatabase *db, NSString *status, int64_t premium) {
  NSString *now = @"2026-01-01T00:00:00Z";
  int64_t customerSeq = PIBillingTestCount(db, @"SELECT COUNT(*) FROM customers", @[]) + 1;
  PIBillingTestRun(db, @"INSERT INTO customers (customer_no, full_name, date_of_birth, email, phone, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES (?, 'Test Insured', '1980-01-01', NULL, NULL, '1 Main St', 'Springfield', 'IL', '62701', 'ACTIVE', 'fixture', ?, ?)",
                   @[[NSString stringWithFormat:@"CUS-%06lld", (long long)customerSeq], now, now]);
  int64_t customerId = [db lastInsertRowId];
  PIBillingTestRun(db, @"INSERT INTO properties (customer_id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory, created_at) VALUES (?, '1 Main St', 'Springfield', 'IL', '62701', 'FRAME', 1990, 5, 'OWNER_OCCUPIED', 50000000, 'X', 'T2', ?)",
                   @[@(customerId), now]);
  int64_t propertyId = [db lastInsertRowId];
  int64_t policySeq = PIBillingTestCount(db, @"SELECT COUNT(*) FROM policies", @[]) + 1;
  PIBillingTestRun(db, @"INSERT INTO policies (policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, producer_username, created_by, created_at, updated_at) VALUES (?, ?, ?, ?, '2027-01-01', '2028-01-01', 10000000, 2000000, 1000000, 100000, ?, 'fixture rating', 'agent1', 'fixture', ?, ?)",
                   @[[NSString stringWithFormat:@"POL-%06lld", (long long)policySeq], @(customerId), @(propertyId), status, @(premium), now, now]);
  return [db lastInsertRowId];
}

#pragma mark - Tests

@interface PIBillingTests : XCTestCase {
  PIDatabase *_db;
  PIBillingService *_service;
  int64_t _policyId;
}
@end

@implementation PIBillingTests

- (void)setUp {
  [super setUp];
  [PIClock setNowForTesting:PIBillingTestInstant(@"2026-12-21")];
  _db = [PITestSupport newDatabaseWithSchema];
  XCTAssertNotNil(_db);
  _service = [[PIBillingService alloc] initWithDatabase:_db config:[PIConfig defaultConfig]];
  PIBillingTestAddUser(_db, @"billing1", @"BILLING");
  PIBillingTestAddUser(_db, @"supervisor1", @"SUPERVISOR");
  PIBillingTestAddUser(_db, @"admin1", @"ADMIN");
  PIBillingTestAddUser(_db, @"adjuster1", @"ADJUSTER");
  PIBillingTestAddUser(_db, @"auditor1", @"AUDITOR");
  PIBillingTestAddUser(_db, @"agent1", @"AGENT");
  PIBillingTestAddUser(_db, @"underwriter1", @"UNDERWRITER");
  _policyId = PIBillingTestMakePolicy(_db, @"ACTIVE", 250000);
}

- (void)tearDown {
  [PIClock setNowForTesting:nil];
  [_db close];
  _db = nil;
  _service = nil;
  [super tearDown];
}

- (PIContext *)billing {
  return PIBillingTestActor(@"billing1", @"BILLING");
}

- (PIContext *)supervisor {
  return PIBillingTestActor(@"supervisor1", @"SUPERVISOR");
}

- (PIContext *)admin {
  return PIBillingTestActor(@"admin1", @"ADMIN");
}

// Creates an OPEN invoice on the fixture policy and returns its id.
- (int64_t)invoiceWithCents:(int64_t)cents due:(NSString *)due {
  NSError *error = nil;
  NSDictionary *invoice = [_service createInvoiceForPolicyId:_policyId amountCents:cents dueDate:due context:[self billing] error:&error];
  XCTAssertNil(error);
  XCTAssertNotNil(invoice);
  return [invoice[@"id"] longLongValue];
}

// Records a payment of the given amount and asserts success.
- (void)payInvoice:(int64_t)invoiceId cents:(int64_t)cents {
  NSError *error = nil;
  XCTAssertTrue([_service recordPaymentInvoiceId:invoiceId amountCents:cents method:@"CARD" reference:@"REF-1" context:[self billing] error:&error]);
  XCTAssertNil(error);
}

#pragma mark Invoices and payments

- (void)testCreateInvoiceValidIsOpenWithInvoiceNumberAndAudit {
  NSError *error = nil;
  NSDictionary *invoice = [_service createInvoiceForPolicyId:_policyId amountCents:100000 dueDate:@"2027-01-15" context:[self billing] error:&error];
  XCTAssertNil(error);
  XCTAssertEqualObjects(invoice[@"status"], @"OPEN");
  XCTAssertTrue([invoice[@"invoice_no"] hasPrefix:@"INV-"]);
  XCTAssertEqual([invoice[@"amount_cents"] longLongValue], 100000LL);
  XCTAssertEqual([invoice[@"paid_cents"] longLongValue], 0LL);
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'SUCCESS' AND action = 'INVOICE_CREATE'", @[]), 1LL);
}

- (void)testCreateInvoiceRejectsInvalidInputsAndNonActivePolicy {
  NSError *error = nil;
  XCTAssertNil([_service createInvoiceForPolicyId:_policyId amountCents:0 dueDate:@"2027-01-15" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertNil([_service createInvoiceForPolicyId:_policyId amountCents:100 dueDate:@"2027-02-30" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertNil([_service createInvoiceForPolicyId:_policyId amountCents:100 dueDate:nil context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));

  int64_t quoted = PIBillingTestMakePolicy(_db, @"QUOTED", 90000);
  error = nil;
  XCTAssertNil([_service createInvoiceForPolicyId:quoted amountCents:90000 dueDate:@"2027-01-15" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorInvalidTransition));
  error = nil;
  XCTAssertNil([_service createInvoiceForPolicyId:987654 amountCents:100 dueDate:@"2027-01-15" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorNotFound));
}

- (void)testPartialThenPaidAndOverpaymentRejected {
  int64_t invoiceId = [self invoiceWithCents:100000 due:@"2027-01-15"];
  [self payInvoice:invoiceId cents:60000];
  NSDictionary *invoice = PIBillingTestRowOf(_db, @"SELECT * FROM invoices WHERE id = ?", @[@(invoiceId)]);
  XCTAssertEqualObjects(invoice[@"status"], @"PARTIAL");

  NSError *error = nil;
  XCTAssertFalse([_service recordPaymentInvoiceId:invoiceId amountCents:40001 method:@"CARD" reference:@"REF-2" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  invoice = PIBillingTestRowOf(_db, @"SELECT * FROM invoices WHERE id = ?", @[@(invoiceId)]);
  XCTAssertEqual([invoice[@"paid_cents"] longLongValue], 60000LL);

  [self payInvoice:invoiceId cents:40000];
  invoice = PIBillingTestRowOf(_db, @"SELECT * FROM invoices WHERE id = ?", @[@(invoiceId)]);
  XCTAssertEqualObjects(invoice[@"status"], @"PAID");
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM payments WHERE invoice_id = ?", @[@(invoiceId)]), 2LL);

  error = nil;
  XCTAssertFalse([_service recordPaymentInvoiceId:invoiceId amountCents:1 method:@"CARD" reference:@"REF-3" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorInvalidTransition));
}

- (void)testPaymentRejectsUnknownMethodBlankReferenceAndZeroAmount {
  int64_t invoiceId = [self invoiceWithCents:10000 due:@"2027-01-15"];
  NSError *error = nil;
  XCTAssertFalse([_service recordPaymentInvoiceId:invoiceId amountCents:100 method:@"CRYPTO" reference:@"REF" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service recordPaymentInvoiceId:invoiceId amountCents:100 method:@"CASH" reference:@"   " context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service recordPaymentInvoiceId:invoiceId amountCents:0 method:@"CASH" reference:@"REF" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM payments", @[]), 0LL);
}

- (void)testBalanceSumsNonVoidInvoices {
  int64_t first = [self invoiceWithCents:100000 due:@"2027-01-15"];
  [self invoiceWithCents:50000 due:@"2027-02-15"];
  [self payInvoice:first cents:30000];
  NSError *error = nil;
  NSDictionary *balance = [_service balanceForPolicyId:_policyId context:[self billing] error:&error];
  XCTAssertNil(error);
  XCTAssertEqual([balance[@"invoiced_cents"] longLongValue], 150000LL);
  XCTAssertEqual([balance[@"paid_cents"] longLongValue], 30000LL);
  XCTAssertEqual([balance[@"outstanding_cents"] longLongValue], 120000LL);

  XCTAssertTrue(PIBillingTestRun(_db, @"UPDATE invoices SET status = 'VOID' WHERE id = ?", @[@(first)]));
  balance = [_service balanceForPolicyId:_policyId context:[self billing] error:&error];
  XCTAssertEqual([balance[@"invoiced_cents"] longLongValue], 50000LL);
  XCTAssertEqual([balance[@"paid_cents"] longLongValue], 0LL);
}

- (void)testOverdueListingIsStrictlyBeforeAsOfAndUnpaidOnly {
  int64_t dueEarly = [self invoiceWithCents:10000 due:@"2026-12-01"];
  [self invoiceWithCents:10000 due:@"2026-12-31"];
  int64_t paidEarly = [self invoiceWithCents:10000 due:@"2026-11-01"];
  [self payInvoice:paidEarly cents:10000];
  NSError *error = nil;
  NSArray *overdue = [_service overdueInvoicesAsOf:@"2026-12-21" context:[self billing] error:&error];
  XCTAssertNil(error);
  XCTAssertEqual(overdue.count, 1U);
  XCTAssertEqualObjects(overdue[0][@"id"], @(dueEarly));

  error = nil;
  XCTAssertNil([_service overdueInvoicesAsOf:@"2026-02-30" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
}

- (void)testCommissionsListingReturnsRows {
  PIBillingTestRun(_db, @"INSERT INTO commissions (policy_id, producer, rate_bps, amount_cents, status, created_at) VALUES (?, 'agent1', 1000, 25000, 'ACCRUED', '2026-01-01T00:00:00Z')", @[@(_policyId)]);
  NSError *error = nil;
  NSArray *rows = [_service commissionsContext:[self admin] error:&error];
  XCTAssertNil(error);
  XCTAssertEqual(rows.count, 1U);
  XCTAssertEqual([rows[0][@"amount_cents"] longLongValue], 25000LL);
}

#pragma mark Refunds

- (void)testRefundCapThenApprovalThenDoubleDecisionFails {
  int64_t invoiceId = [self invoiceWithCents:250000 due:@"2027-01-15"];
  [self payInvoice:invoiceId cents:250000];
  NSError *error = nil;
  NSInteger refundId = [_service requestRefundPolicyId:_policyId cents:200000 reason:@"Cancelled early" context:[self billing] error:&error];
  XCTAssertNil(error);
  XCTAssertTrue(refundId > 0);

  error = nil;
  XCTAssertEqual([_service requestRefundPolicyId:_policyId cents:50001 reason:@"Second refund" context:[self billing] error:&error], 0);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));

  error = nil;
  XCTAssertTrue([_service decideRefundId:refundId approve:YES context:[self supervisor] error:&error]);
  NSDictionary *refund = PIBillingTestRowOf(_db, @"SELECT * FROM refunds WHERE id = ?", @[@(refundId)]);
  XCTAssertEqualObjects(refund[@"status"], @"APPROVED");
  XCTAssertEqualObjects(refund[@"approved_by"], @"supervisor1");

  error = nil;
  XCTAssertFalse([_service decideRefundId:refundId approve:YES context:[self admin] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorInvalidTransition));
  error = nil;
  XCTAssertFalse([_service decideRefundId:refundId approve:NO context:[self supervisor] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorInvalidTransition));
}

- (void)testRefundRejectionLeavesStatusRejected {
  int64_t invoiceId = [self invoiceWithCents:100000 due:@"2027-01-15"];
  [self payInvoice:invoiceId cents:100000];
  NSError *error = nil;
  NSInteger refundId = [_service requestRefundPolicyId:_policyId cents:100000 reason:@"Duplicate payment" context:[self billing] error:&error];
  XCTAssertTrue(refundId > 0);
  error = nil;
  XCTAssertTrue([_service decideRefundId:refundId approve:NO context:[self supervisor] error:&error]);
  NSDictionary *refund = PIBillingTestRowOf(_db, @"SELECT * FROM refunds WHERE id = ?", @[@(refundId)]);
  XCTAssertEqualObjects(refund[@"status"], @"REJECTED");
}

- (void)testSelfRefundApprovalDeniedAndAudited {
  int64_t invoiceId = [self invoiceWithCents:100000 due:@"2027-01-15"];
  [self payInvoice:invoiceId cents:100000];
  NSError *error = nil;
  NSInteger refundId = [_service requestRefundPolicyId:_policyId cents:10000 reason:@"Goodwill" context:[self admin] error:&error];
  XCTAssertTrue(refundId > 0);
  error = nil;
  XCTAssertFalse([_service decideRefundId:refundId approve:YES context:[self admin] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorPermissionDenied));
  NSDictionary *refund = PIBillingTestRowOf(_db, @"SELECT * FROM refunds WHERE id = ?", @[@(refundId)]);
  XCTAssertEqualObjects(refund[@"status"], @"PENDING_APPROVAL");
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED' AND action = 'REFUND_APPROVE'", @[]), 1LL);
}

#pragma mark Payment plans

- (void)testPaymentPlanCeilInstallmentsRemainderOnLastAndMonthlyDueDates {
  int64_t policyId = PIBillingTestMakePolicy(_db, @"ACTIVE", 100001);
  NSError *error = nil;
  XCTAssertTrue([_service createPaymentPlanPolicyId:policyId installments:3 startDate:@"2027-01-31" context:[self billing] error:&error]);
  XCTAssertNil(error);
  NSArray *rows = [_db query:@"SELECT amount_cents, due_date, status FROM invoices WHERE policy_id = ? ORDER BY id" params:@[@(policyId)] error:&error];
  XCTAssertEqual(rows.count, 3U);
  XCTAssertEqual([rows[0][@"amount_cents"] longLongValue], 33334LL);
  XCTAssertEqual([rows[1][@"amount_cents"] longLongValue], 33334LL);
  XCTAssertEqual([rows[2][@"amount_cents"] longLongValue], 33333LL);
  XCTAssertEqualObjects(rows[0][@"due_date"], @"2027-01-31");
  XCTAssertEqualObjects(rows[1][@"due_date"], @"2027-02-28");
  XCTAssertEqualObjects(rows[2][@"due_date"], @"2027-03-31");
  int64_t total = PIBillingTestCount(_db, @"SELECT SUM(amount_cents) FROM invoices WHERE policy_id = ? AND status = 'OPEN'", @[@(policyId)]);
  XCTAssertEqual(total, 100001LL);
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT installment_cents FROM payment_plans WHERE policy_id = ?", @[@(policyId)]), 33334LL);
}

- (void)testPaymentPlanReplacesUnpaidInvoicesAndVoidsThem {
  int64_t old = [self invoiceWithCents:250000 due:@"2027-01-15"];
  NSError *error = nil;
  XCTAssertTrue([_service createPaymentPlanPolicyId:_policyId installments:3 startDate:@"2027-01-01" context:[self billing] error:&error]);
  NSDictionary *oldRow = PIBillingTestRowOf(_db, @"SELECT * FROM invoices WHERE id = ?", @[@(old)]);
  XCTAssertEqualObjects(oldRow[@"status"], @"VOID");
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT SUM(amount_cents) FROM invoices WHERE policy_id = ? AND status <> 'VOID'", @[@(_policyId)]), 250000LL);
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM payment_plans WHERE policy_id = ?", @[@(_policyId)]), 1LL);
}

- (void)testPaymentPlanRejectsOneCentPremiumOverSevenInstallments {
  int64_t policyId = PIBillingTestMakePolicy(_db, @"ACTIVE", 1);
  NSError *error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:policyId installments:7 startDate:@"2027-01-01" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM invoices WHERE policy_id = ?", @[@(policyId)]), 0LL);
}

- (void)testPaymentPlanRejectsOutOfRangeInstallmentsAndBadDate {
  NSError *error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:_policyId installments:1 startDate:@"2027-01-01" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:_policyId installments:13 startDate:@"2027-01-01" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:_policyId installments:4 startDate:@"01/01/2027" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorValidation));
}

- (void)testPaymentPlanSecondPlanIsConflictAndNonActivePolicyRejected {
  NSError *error = nil;
  XCTAssertTrue([_service createPaymentPlanPolicyId:_policyId installments:2 startDate:@"2027-01-01" context:[self billing] error:&error]);
  error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:_policyId installments:4 startDate:@"2027-01-01" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorConflict));

  int64_t quoted = PIBillingTestMakePolicy(_db, @"QUOTED", 100000);
  error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:quoted installments:2 startDate:@"2027-01-01" context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorInvalidTransition));
}

- (void)testFailedPaymentPlanRollsBackInvoicesAndVoids {
  int64_t old = [self invoiceWithCents:250000 due:@"2027-01-15"];
  NSError *error = nil;
  // Injected failure: the plan row is written after the installment invoices and the voiding update.
  XCTAssertTrue([_db executeScript:@"CREATE TRIGGER inject_plan_failure BEFORE INSERT ON payment_plans BEGIN SELECT RAISE(ABORT, 'injected failure'); END;" error:&error]);
  error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:_policyId installments:3 startDate:@"2027-01-01" context:[self billing] error:&error]);
  XCTAssertNotNil(error);
  NSDictionary *oldRow = PIBillingTestRowOf(_db, @"SELECT * FROM invoices WHERE id = ?", @[@(old)]);
  XCTAssertEqualObjects(oldRow[@"status"], @"OPEN");
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM invoices WHERE policy_id = ?", @[@(_policyId)]), 1LL);
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE action = 'PAYMENT_PLAN_CREATE'", @[]), 0LL);
}

- (void)testUniqueCollisionOnSecondInstallmentRollsBackWholePlan {
  int64_t old = [self invoiceWithCents:250000 due:@"2027-02-01"];
  NSError *error = nil;
  // The old invoice is voided first, the first installment (2027-01-01) is inserted, and the second
  // installment (2027-02-01) collides with the old invoice on this injected UNIQUE index.
  XCTAssertTrue([_db executeScript:@"CREATE UNIQUE INDEX inject_unique_due ON invoices (policy_id, due_date);" error:&error]);
  error = nil;
  XCTAssertFalse([_service createPaymentPlanPolicyId:_policyId installments:3 startDate:@"2027-01-01" context:[self billing] error:&error]);
  XCTAssertNotNil(error);
  NSDictionary *oldRow = PIBillingTestRowOf(_db, @"SELECT * FROM invoices WHERE id = ?", @[@(old)]);
  XCTAssertEqualObjects(oldRow[@"status"], @"OPEN");
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM invoices WHERE policy_id = ?", @[@(_policyId)]), 1LL);
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM payment_plans", @[]), 0LL);
  NSDictionary *balance = [_service balanceForPolicyId:_policyId context:[self billing] error:&error];
  XCTAssertEqual([balance[@"outstanding_cents"] longLongValue], 250000LL);
}

#pragma mark Rollback on payment write

- (void)testFailedPaymentRecordRollsBackPaymentRow {
  int64_t invoiceId = [self invoiceWithCents:100000 due:@"2027-01-15"];
  NSError *error = nil;
  XCTAssertTrue([_db executeScript:@"CREATE TRIGGER inject_invoice_failure BEFORE UPDATE ON invoices BEGIN SELECT RAISE(ABORT, 'injected failure'); END;" error:&error]);
  error = nil;
  XCTAssertFalse([_service recordPaymentInvoiceId:invoiceId amountCents:100000 method:@"BANK" reference:@"WIRE-9" context:[self billing] error:&error]);
  XCTAssertNotNil(error);
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM payments", @[]), 0LL);
  NSDictionary *invoice = PIBillingTestRowOf(_db, @"SELECT * FROM invoices WHERE id = ?", @[@(invoiceId)]);
  XCTAssertEqual([invoice[@"paid_cents"] longLongValue], 0LL);
  XCTAssertEqualObjects(invoice[@"status"], @"OPEN");
}

#pragma mark Permissions

- (void)testWriteDeniedForAdjusterUnderwriterAndAgent {
  NSArray *roles = @[@"ADJUSTER", @"UNDERWRITER", @"AGENT"];
  int64_t before = PIBillingTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'", @[]);
  for (NSString *role in roles) {
    NSError *error = nil;
    PIContext *ctx = [PITestSupport contextForRole:role];
    XCTAssertNil([_service createInvoiceForPolicyId:_policyId amountCents:100 dueDate:@"2027-01-15" context:ctx error:&error], @"role %@", role);
    XCTAssertTrue(PIBillingTestIsError(error, PIErrorPermissionDenied), @"role %@", role);
  }
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'", @[]) - before, 3LL);
  XCTAssertEqual(PIBillingTestCount(_db, @"SELECT COUNT(*) FROM invoices", @[]), 0LL);
}

- (void)testReadDeniedForAdjusterAndRefundApprovalDeniedForBillingAndAuditor {
  NSError *error = nil;
  XCTAssertNil([_service balanceForPolicyId:_policyId context:PIBillingTestActor(@"adjuster1", @"ADJUSTER") error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorPermissionDenied));

  int64_t invoiceId = [self invoiceWithCents:100000 due:@"2027-01-15"];
  [self payInvoice:invoiceId cents:100000];
  error = nil;
  NSInteger refundId = [_service requestRefundPolicyId:_policyId cents:1000 reason:@"Adjustment" context:[self billing] error:&error];
  XCTAssertTrue(refundId > 0);
  error = nil;
  XCTAssertFalse([_service decideRefundId:refundId approve:YES context:[self billing] error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorPermissionDenied));
  error = nil;
  XCTAssertFalse([_service decideRefundId:refundId approve:YES context:PIBillingTestActor(@"auditor1", @"AUDITOR") error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorPermissionDenied));
  NSDictionary *refund = PIBillingTestRowOf(_db, @"SELECT * FROM refunds WHERE id = ?", @[@(refundId)]);
  XCTAssertEqualObjects(refund[@"status"], @"PENDING_APPROVAL");
}

- (void)testInvoiceListingForPolicyIsBoundedAndReadable {
  [self invoiceWithCents:100 due:@"2027-03-01"];
  [self invoiceWithCents:200 due:@"2027-01-01"];
  NSError *error = nil;
  NSArray *rows = [_service invoicesForPolicyId:_policyId context:[self supervisor] error:&error];
  XCTAssertNil(error);
  XCTAssertEqual(rows.count, 2U);
  XCTAssertEqualObjects(rows[0][@"due_date"], @"2027-01-01");
  error = nil;
  XCTAssertNil([_service invoicesForPolicyId:_policyId context:nil error:&error]);
  XCTAssertTrue(PIBillingTestIsError(error, PIErrorAuthentication));
}

@end
