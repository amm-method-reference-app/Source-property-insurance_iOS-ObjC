#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "../Core/PIClock.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIError.h"
#import "../Services/PIClaimService.h"

#pragma mark - Fixture helpers

// UTC noon for the given day, so the UTC business date string is stable.
static NSDate *PIClaimTestInstant(NSString *day) {
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
  formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
  return [formatter dateFromString:[day stringByAppendingString:@" 12:00:00"]];
}

static PIContext *PIClaimTestActor(NSString *username, NSString *role) {
  return [PIContext contextWithUsername:username role:role sessionToken:@"test-session"];
}

static int64_t PIClaimTestCount(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  return [db scalarInt:sql params:params error:&error];
}

static BOOL PIClaimTestRun(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  return [db run:sql params:params error:&error];
}

static NSDictionary *PIClaimTestRowOf(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  NSArray *rows = [db query:sql params:params error:&error];
  return rows.count > 0 ? rows[0] : nil;
}

static BOOL PIClaimTestIsError(NSError *error, PIErrorCode code) {
  return error != nil && [error.domain isEqualToString:PIErrorDomain] && error.code == code;
}

static void PIClaimTestAddUser(PIDatabase *db, NSString *username, NSString *role, BOOL active) {
  PIClaimTestRun(db, @"INSERT INTO users (username, display_name, role, password_hash, password_salt, hash_iterations, active, must_change_password, failed_attempts, locked_until, created_at) VALUES (?, ?, ?, 'test-hash', 'test-salt', 20000, ?, 0, 0, NULL, '2026-01-01T00:00:00Z')",
                 @[username, username, role, @(active ? 1 : 0)]);
}

// Inserts customer, property and policy rows directly; returns the policy id.
static int64_t PIClaimTestMakePolicy(PIDatabase *db, NSString *status, NSString *termStart, NSString *termEnd, int64_t building, int64_t contents, int64_t premium) {
  NSString *now = @"2026-01-01T00:00:00Z";
  int64_t customerSeq = PIClaimTestCount(db, @"SELECT COUNT(*) FROM customers", @[]) + 1;
  PIClaimTestRun(db, @"INSERT INTO customers (customer_no, full_name, date_of_birth, email, phone, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES (?, 'Test Insured', '1980-01-01', NULL, NULL, '1 Main St', 'Springfield', 'IL', '62701', 'ACTIVE', 'fixture', ?, ?)",
                 @[[NSString stringWithFormat:@"CUS-%06lld", (long long)customerSeq], now, now]);
  int64_t customerId = [db lastInsertRowId];
  PIClaimTestRun(db, @"INSERT INTO properties (customer_id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory, created_at) VALUES (?, '1 Main St', 'Springfield', 'IL', '62701', 'FRAME', 1990, 5, 'OWNER_OCCUPIED', 50000000, 'X', 'T2', ?)",
                 @[@(customerId), now]);
  int64_t propertyId = [db lastInsertRowId];
  int64_t policySeq = PIClaimTestCount(db, @"SELECT COUNT(*) FROM policies", @[]) + 1;
  PIClaimTestRun(db, @"INSERT INTO policies (policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, producer_username, created_by, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1000000, 100000, ?, 'fixture rating', 'agent1', 'fixture', ?, ?)",
                 @[[NSString stringWithFormat:@"POL-%06lld", (long long)policySeq], @(customerId), @(propertyId), status, termStart, termEnd, @(building), @(contents), @(premium), now, now]);
  return [db lastInsertRowId];
}

static NSDictionary *PIClaimTestFields(NSString *lossDate, NSString *cause, NSString *text, int64_t reserve) {
  return @{@"loss_date": lossDate, @"cause_code": cause, @"description": text, @"reserve_cents": @(reserve)};
}

static NSString *PIClaimTestPaymentStatus(PIDatabase *db, int64_t paymentId) {
  return PIClaimTestRowOf(db, @"SELECT * FROM claim_payments WHERE id = ?", @[@(paymentId)])[@"status"];
}

#pragma mark - Tests

@interface PIClaimTests : XCTestCase {
  PIDatabase *_db;
  PIClaimService *_service;
  int64_t _policyId;
}
@end

@implementation PIClaimTests

- (void)setUp {
  [super setUp];
  [PIClock setNowForTesting:PIClaimTestInstant(@"2026-12-21")];
  _db = [PITestSupport newDatabaseWithSchema];
  XCTAssertNotNil(_db);
  _service = [[PIClaimService alloc] initWithDatabase:_db config:[PIConfig defaultConfig]];
  PIClaimTestAddUser(_db, @"adjuster1", @"ADJUSTER", YES);
  PIClaimTestAddUser(_db, @"supervisor1", @"SUPERVISOR", YES);
  PIClaimTestAddUser(_db, @"admin1", @"ADMIN", YES);
  PIClaimTestAddUser(_db, @"billing1", @"BILLING", YES);
  PIClaimTestAddUser(_db, @"auditor1", @"AUDITOR", YES);
  PIClaimTestAddUser(_db, @"agent1", @"AGENT", YES);
  PIClaimTestAddUser(_db, @"retired1", @"ADJUSTER", NO);
  _policyId = PIClaimTestMakePolicy(_db, @"ACTIVE", @"2026-06-01", @"2027-06-01", 10000000, 2000000, 250000);
}

- (void)tearDown {
  [PIClock setNowForTesting:nil];
  [_db close];
  _db = nil;
  _service = nil;
  [super tearDown];
}

- (PIContext *)adjuster {
  return PIClaimTestActor(@"adjuster1", @"ADJUSTER");
}

- (PIContext *)supervisor {
  return PIClaimTestActor(@"supervisor1", @"SUPERVISOR");
}

- (PIContext *)admin {
  return PIClaimTestActor(@"admin1", @"ADMIN");
}

// Files a valid claim on the fixture policy and returns its id.
- (int64_t)fileClaimWithReserve:(int64_t)reserve {
  NSError *error = nil;
  NSDictionary *claim = [_service fileClaimForPolicyId:_policyId fields:PIClaimTestFields(@"2026-07-01", @"FIRE", @"Kitchen fire damage to cabinets", reserve) context:[self adjuster] error:&error];
  XCTAssertNil(error);
  XCTAssertNotNil(claim);
  return [claim[@"id"] longLongValue];
}

// Requests a payment and returns its id (0 when the request failed).
- (int64_t)requestPayment:(int64_t)cents onClaim:(int64_t)claimId requester:(PIContext *)ctx {
  NSError *error = nil;
  NSInteger paymentId = [_service requestPaymentClaimId:claimId payee:@"Repair Shop" cents:cents context:ctx error:&error];
  XCTAssertNil(error);
  XCTAssertTrue(paymentId > 0);
  return paymentId;
}

#pragma mark Filing

- (void)testFileClaimValidCreatesOpenClaimReportedToday {
  NSError *error = nil;
  NSDictionary *claim = [_service fileClaimForPolicyId:_policyId fields:PIClaimTestFields(@"2026-07-01", @"FIRE", @"Kitchen fire damage to cabinets", 500000) context:[self adjuster] error:&error];
  XCTAssertNil(error);
  XCTAssertEqualObjects(claim[@"status"], @"OPEN");
  XCTAssertEqualObjects(claim[@"reported_date"], @"2026-12-21");
  XCTAssertEqualObjects(claim[@"loss_date"], @"2026-07-01");
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 500000LL);
  XCTAssertEqual([claim[@"paid_cents"] longLongValue], 0LL);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'SUCCESS' AND action = 'CLAIM_FILE'", @[]), 1LL);
}

- (void)testFileClaimRejectsLossOutsidePolicyTermEndExclusive {
  // Past-dated term so the end boundary can be tested without tripping the future-date rule.
  int64_t pastPolicy = PIClaimTestMakePolicy(_db, @"ACTIVE", @"2026-01-01", @"2026-06-01", 1000000, 0, 90000);
  NSArray *dates = @[@"2025-12-31", @"2026-06-01"];
  for (NSString *loss in dates) {
    NSError *error = nil;
    NSDictionary *claim = [_service fileClaimForPolicyId:pastPolicy fields:PIClaimTestFields(loss, @"FIRE", @"Kitchen fire damage to cabinets", 0) context:[self adjuster] error:&error];
    XCTAssertNil(claim, @"loss %@", loss);
    XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation), @"loss %@", loss);
  }
  NSError *error = nil;
  NSDictionary *last = [_service fileClaimForPolicyId:pastPolicy fields:PIClaimTestFields(@"2026-05-31", @"FIRE", @"Kitchen fire damage to cabinets", 0) context:[self adjuster] error:&error];
  XCTAssertNotNil(last);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claims", @[]), 1LL);
}

- (void)testFileClaimRejectsLossDateInFuture {
  NSError *error = nil;
  NSDictionary *claim = [_service fileClaimForPolicyId:_policyId fields:PIClaimTestFields(@"2026-12-22", @"FIRE", @"Kitchen fire damage to cabinets", 0) context:[self adjuster] error:&error];
  XCTAssertNil(claim);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
}

- (void)testFileClaimRejectsInvalidFields {
  NSString *text = @"Kitchen fire damage to cabinets";
  NSArray *cases = @[
    PIClaimTestFields(@"2026-02-30", @"FIRE", text, 0),
    PIClaimTestFields(@"2026-07-01", @"ALIEN", text, 0),
    PIClaimTestFields(@"2026-07-01", @"FIRE", @"short", 0),
    PIClaimTestFields(@"2026-07-01", @"FIRE", text, -5),
    PIClaimTestFields(@"2026-07-01", @"FIRE", text, 12000001)
  ];
  for (NSDictionary *fields in cases) {
    NSError *error = nil;
    NSDictionary *claim = [_service fileClaimForPolicyId:_policyId fields:fields context:[self adjuster] error:&error];
    XCTAssertNil(claim, @"%@", fields);
    XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation), @"%@", fields);
  }
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claims", @[]), 0LL);
}

- (void)testFileClaimAcceptsReserveExactlyAtLimits {
  NSError *error = nil;
  NSDictionary *claim = [_service fileClaimForPolicyId:_policyId fields:PIClaimTestFields(@"2026-07-01", @"FIRE", @"Kitchen fire damage to cabinets", 12000000) context:[self adjuster] error:&error];
  XCTAssertNil(error);
  XCTAssertNotNil(claim);
}

- (void)testFileClaimRejectsInactiveCauseAndNonActivePolicy {
  XCTAssertTrue(PIClaimTestRun(_db, @"UPDATE lookups SET active = 0 WHERE category = 'CAUSE' AND code = 'HAIL'", @[]));
  NSError *error = nil;
  XCTAssertNil([_service fileClaimForPolicyId:_policyId fields:PIClaimTestFields(@"2026-07-01", @"HAIL", @"Hail dents on the roof", 0) context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));

  int64_t quoted = PIClaimTestMakePolicy(_db, @"QUOTED", @"2026-06-01", @"2027-06-01", 1000000, 0, 90000);
  error = nil;
  XCTAssertNil([_service fileClaimForPolicyId:quoted fields:PIClaimTestFields(@"2026-07-01", @"FIRE", @"Kitchen fire damage to cabinets", 0) context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
}

- (void)testFileClaimDeniedForRolesWithoutClaimWrite {
  int64_t before = PIClaimTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'", @[]);
  NSArray *roles = @[@"BILLING", @"AGENT", @"AUDITOR"];
  for (NSString *role in roles) {
    NSError *error = nil;
    PIContext *ctx = [PITestSupport contextForRole:role];
    NSDictionary *claim = [_service fileClaimForPolicyId:_policyId fields:PIClaimTestFields(@"2026-07-01", @"FIRE", @"Kitchen fire damage to cabinets", 0) context:ctx error:&error];
    XCTAssertNil(claim, @"role %@", role);
    XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied), @"role %@", role);
  }
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'", @[]) - before, 3LL);
}

#pragma mark Assignment, reserves, notes

- (void)testAssignmentRequiresActiveAdjusterOrSupervisor {
  int64_t claimId = [self fileClaimWithReserve:0];
  NSError *error = nil;
  XCTAssertFalse([_service assignClaimId:claimId toUsername:@"admin1" context:[self supervisor] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service assignClaimId:claimId toUsername:@"retired1" context:[self supervisor] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service assignClaimId:claimId toUsername:@"ghost" context:[self supervisor] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorNotFound));
  error = nil;
  XCTAssertTrue([_service assignClaimId:claimId toUsername:@"supervisor1" context:[self supervisor] error:&error]);
  XCTAssertNil(error);
  NSDictionary *claim = [_service claimById:claimId context:[self supervisor] error:&error];
  XCTAssertEqualObjects(claim[@"assigned_to"], @"supervisor1");
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_activities WHERE claim_id = ? AND activity_type = 'ASSIGNMENT'", @[@(claimId)]), 1LL);
}

- (void)testReserveRulesLimitsPendingAndOpenState {
  int64_t claimId = [self fileClaimWithReserve:500000];
  NSError *error = nil;
  XCTAssertFalse([_service setReserveCents:12000001 claimId:claimId reason:@"Above limits" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service setReserveCents:-1 claimId:claimId reason:@"Negative" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));

  [self requestPayment:300000 onClaim:claimId requester:[self adjuster]];
  error = nil;
  XCTAssertFalse([_service setReserveCents:200000 claimId:claimId reason:@"Below pending" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));

  error = nil;
  XCTAssertTrue([_service setReserveCents:800000 claimId:claimId reason:@"Inspection increase" context:[self adjuster] error:&error]);
  XCTAssertNil(error);
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 800000LL);
  // One history row at filing (500000) and one for the 800000 change; the rejected requests wrote none.
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_reserve_history WHERE claim_id = ?", @[@(claimId)]), 2LL);
}

- (void)testReserveCannotChangeOnSettledClaim {
  int64_t claimId = [self fileClaimWithReserve:0];
  NSError *error = nil;
  XCTAssertTrue([_service settleClaimId:claimId context:[self adjuster] error:&error]);
  error = nil;
  XCTAssertFalse([_service setReserveCents:100 claimId:claimId reason:@"Reopen attempt" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
}

- (void)testNoteRulesAndActivityListing {
  int64_t claimId = [self fileClaimWithReserve:0];
  NSError *error = nil;
  XCTAssertFalse([_service addNoteClaimId:claimId text:@"   " context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertTrue([_service addNoteClaimId:claimId text:@"Called insured" context:[self adjuster] error:&error]);
  NSArray *activities = [_service activitiesForClaimId:claimId context:[self adjuster] error:&error];
  XCTAssertNil(error);
  XCTAssertEqual(activities.count, 2U);
  XCTAssertEqualObjects(activities[0][@"activity_type"], @"NOTE");
  XCTAssertEqualObjects(activities[1][@"activity_type"], @"STATUS");
}

- (void)testSearchAndClaimByIdRules {
  [self fileClaimWithReserve:0];
  NSError *error = nil;
  XCTAssertEqual([[_service searchClaimsWithStatus:@"OPEN" context:[self adjuster] error:&error] count], 1U);
  XCTAssertNil(error);
  XCTAssertEqual([[_service searchClaimsWithStatus:nil context:[self adjuster] error:&error] count], 1U);
  error = nil;
  XCTAssertNil([_service searchClaimsWithStatus:@"BOGUS" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertNil([_service claimById:999999 context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorNotFound));
}

#pragma mark Payments

- (void)testPaymentRequestRulesAmountReserveAndPendingTotal {
  int64_t claimId = [self fileClaimWithReserve:500000];
  NSError *error = nil;
  XCTAssertEqual([_service requestPaymentClaimId:claimId payee:@"Repair Shop" cents:0 context:[self adjuster] error:&error], 0);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertEqual([_service requestPaymentClaimId:claimId payee:@"Repair Shop" cents:500001 context:[self adjuster] error:&error], 0);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));

  [self requestPayment:300000 onClaim:claimId requester:[self adjuster]];
  error = nil;
  XCTAssertEqual([_service requestPaymentClaimId:claimId payee:@"Repair Shop" cents:300000 context:[self adjuster] error:&error], 0);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));

  [self requestPayment:200000 onClaim:claimId requester:[self adjuster]];
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_payments WHERE claim_id = ? AND status = 'PENDING_APPROVAL'", @[@(claimId)]), 2LL);
}

- (void)testPaymentRequestDeniedForAuditorAndBilling {
  int64_t claimId = [self fileClaimWithReserve:500000];
  NSError *error = nil;
  XCTAssertEqual([_service requestPaymentClaimId:claimId payee:@"Repair Shop" cents:100 context:PIClaimTestActor(@"auditor1", @"AUDITOR") error:&error], 0);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));
  error = nil;
  XCTAssertEqual([_service requestPaymentClaimId:claimId payee:@"Repair Shop" cents:100 context:PIClaimTestActor(@"billing1", @"BILLING") error:&error], 0);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));
}

- (void)testApprovePaymentUpdatesPaidReserveAndActivity {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:300000 onClaim:claimId requester:[self adjuster]];
  NSError *error = nil;
  XCTAssertTrue([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);
  XCTAssertNil(error);

  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"paid_cents"] longLongValue], 300000LL);
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 700000LL);
  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"PAID");
  NSDictionary *payment = PIClaimTestRowOf(_db, @"SELECT * FROM claim_payments WHERE id = ?", @[@(paymentId)]);
  XCTAssertEqualObjects(payment[@"approved_by"], @"admin1");
  XCTAssertNotNil(payment[@"paid_at"]);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_activities WHERE claim_id = ? AND activity_type = 'PAYMENT'", @[@(claimId)]), 2LL);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'SUCCESS' AND action = 'PAYMENT_APPROVE'", @[]), 1LL);
}

- (void)testSelfApprovalIsDeniedAndAudited {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:100000 onClaim:claimId requester:[self supervisor]];
  NSError *error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:YES context:[self supervisor] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));
  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"PENDING_APPROVAL");
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED' AND action = 'PAYMENT_APPROVE'", @[]), 1LL);
}

- (void)testSecondDecisionOnSamePaymentFailsWithInvalidTransition {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:100000 onClaim:claimId requester:[self supervisor]];
  NSError *error = nil;
  XCTAssertTrue([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);

  error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
  error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:NO context:[self admin] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));

  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"paid_cents"] longLongValue], 100000LL);
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 900000LL);
}

- (void)testHighValuePaymentNeedsAdminApprover {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:500000 onClaim:claimId requester:[self adjuster]];
  NSError *error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:YES context:[self supervisor] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));
  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"PENDING_APPROVAL");

  error = nil;
  XCTAssertTrue([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);
  XCTAssertNil(error);
  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"PAID");
}

- (void)testRejectedPaymentChangesNothingElse {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:100000 onClaim:claimId requester:[self adjuster]];
  NSError *error = nil;
  XCTAssertTrue([_service decidePaymentId:paymentId approve:NO context:[self supervisor] error:&error]);
  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"REJECTED");
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"paid_cents"] longLongValue], 0LL);
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 1000000LL);
}

- (void)testFailedApprovalRollsBackPaymentClaimAndHistory {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:300000 onClaim:claimId requester:[self adjuster]];
  int64_t historyBefore = PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_reserve_history WHERE claim_id = ?", @[@(claimId)]);
  int64_t activitiesBefore = PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_activities WHERE claim_id = ?", @[@(claimId)]);

  // Injected failure: the activity insert runs after the payment and claim updates inside the transaction.
  NSError *error = nil;
  XCTAssertTrue([_db executeScript:@"CREATE TRIGGER inject_activity_failure BEFORE INSERT ON claim_activities BEGIN SELECT RAISE(ABORT, 'injected failure'); END;" error:&error]);
  error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);
  XCTAssertNotNil(error);

  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"PENDING_APPROVAL");
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"paid_cents"] longLongValue], 0LL);
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 1000000LL);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_reserve_history WHERE claim_id = ?", @[@(claimId)]), historyBefore);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_activities WHERE claim_id = ?", @[@(claimId)]), activitiesBefore);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'SUCCESS' AND action = 'PAYMENT_APPROVE'", @[]), 0LL);
}

- (void)testUniqueCollisionMidApprovalLeavesNoPartialUpdate {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:250000 onClaim:claimId requester:[self adjuster]];
  int64_t activitiesBefore = PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_activities WHERE claim_id = ?", @[@(claimId)]);

  // The filing already wrote one reserve-history row; approval writes a second one after updating
  // claim_payments and claims, so this index makes the third statement of the transaction collide.
  NSError *error = nil;
  XCTAssertTrue([_db executeScript:@"CREATE UNIQUE INDEX inject_unique_history ON claim_reserve_history (claim_id);" error:&error]);
  error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);
  XCTAssertNotNil(error);

  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"PENDING_APPROVAL");
  NSDictionary *payment = PIClaimTestRowOf(_db, @"SELECT * FROM claim_payments WHERE id = ?", @[@(paymentId)]);
  XCTAssertTrue(payment[@"approved_by"] == nil || payment[@"approved_by"] == [NSNull null]);
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"paid_cents"] longLongValue], 0LL);
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 1000000LL);
  XCTAssertEqual([claim[@"version"] longLongValue], 1LL);
  XCTAssertEqual(PIClaimTestCount(_db, @"SELECT COUNT(*) FROM claim_activities WHERE claim_id = ?", @[@(claimId)]), activitiesBefore);

  // After removing the injected index the same approval succeeds exactly once.
  XCTAssertTrue([_db executeScript:@"DROP INDEX inject_unique_history;" error:&error]);
  error = nil;
  XCTAssertTrue([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);
  claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"paid_cents"] longLongValue], 250000LL);
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 750000LL);
}

#pragma mark Recoveries, subrogation, fraud

- (void)testRecoveryCappedAtPaidAmount {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:300000 onClaim:claimId requester:[self adjuster]];
  NSError *error = nil;
  XCTAssertTrue([_service decidePaymentId:paymentId approve:YES context:[self admin] error:&error]);
  error = nil;
  XCTAssertFalse([_service recordRecoveryClaimId:claimId cents:300001 source:@"Subrogation target" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service recordRecoveryClaimId:claimId cents:0 source:@"Subrogation target" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertTrue([_service recordRecoveryClaimId:claimId cents:300000 source:@"Subrogation target" context:[self adjuster] error:&error]);
  error = nil;
  XCTAssertFalse([_service recordRecoveryClaimId:claimId cents:1 source:@"Subrogation target" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqual([claim[@"recovery_cents"] longLongValue], 300000LL);
}

- (void)testSubrogationStateMachine {
  int64_t claimId = [self fileClaimWithReserve:0];
  NSError *error = nil;
  XCTAssertFalse([_service setSubrogationClaimId:claimId status:@"RECOVERED" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
  error = nil;
  XCTAssertFalse([_service setSubrogationClaimId:claimId status:@"BOGUS" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertTrue([_service setSubrogationClaimId:claimId status:@"OPEN" context:[self adjuster] error:&error]);
  error = nil;
  XCTAssertFalse([_service setSubrogationClaimId:claimId status:@"NONE" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
  error = nil;
  XCTAssertTrue([_service setSubrogationClaimId:claimId status:@"RECOVERED" context:[self adjuster] error:&error]);
  error = nil;
  XCTAssertFalse([_service setSubrogationClaimId:claimId status:@"CLOSED" context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqualObjects(claim[@"subrogation_status"], @"RECOVERED");
}

- (void)testFraudScoreThresholdMovesOpenClaimToFraudReview {
  int64_t claimId = [self fileClaimWithReserve:0];
  NSError *error = nil;
  XCTAssertTrue([_service setFraudScoreClaimId:claimId score:59 context:[self adjuster] error:&error]);
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqualObjects(claim[@"status"], @"OPEN");
  XCTAssertEqual([claim[@"fraud_score"] longLongValue], 59LL);

  XCTAssertTrue([_service setFraudScoreClaimId:claimId score:60 context:[self adjuster] error:&error]);
  claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqualObjects(claim[@"status"], @"FRAUD_REVIEW");

  error = nil;
  XCTAssertFalse([_service setFraudScoreClaimId:claimId score:101 context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
  error = nil;
  XCTAssertFalse([_service setFraudScoreClaimId:claimId score:-1 context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorValidation));
}

- (void)testFraudClearReopensAndDenyRejectsPendingAndReleasesReserve {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:200000 onClaim:claimId requester:[self adjuster]];
  NSError *error = nil;
  XCTAssertFalse([_service decideFraudClaimId:claimId clear:YES context:[self supervisor] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));

  XCTAssertTrue([_service setFraudScoreClaimId:claimId score:80 context:[self adjuster] error:&error]);
  XCTAssertTrue([_service decideFraudClaimId:claimId clear:YES context:[self supervisor] error:&error]);
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqualObjects(claim[@"status"], @"OPEN");

  XCTAssertTrue([_service setFraudScoreClaimId:claimId score:80 context:[self adjuster] error:&error]);
  XCTAssertTrue([_service decideFraudClaimId:claimId clear:NO context:[self supervisor] error:&error]);
  claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqualObjects(claim[@"status"], @"DENIED");
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 0LL);
  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"REJECTED");
}

#pragma mark Settlement and closure

- (void)testSettlementBlockedByPendingPaymentThenClosesOnce {
  int64_t claimId = [self fileClaimWithReserve:1000000];
  int64_t paymentId = [self requestPayment:100000 onClaim:claimId requester:[self adjuster]];
  NSError *error = nil;
  XCTAssertFalse([_service settleClaimId:claimId context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));

  XCTAssertTrue([_service decidePaymentId:paymentId approve:NO context:[self supervisor] error:&error]);
  error = nil;
  XCTAssertTrue([_service settleClaimId:claimId context:[self adjuster] error:&error]);
  NSDictionary *claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqualObjects(claim[@"status"], @"SETTLED");
  XCTAssertEqual([claim[@"reserve_cents"] longLongValue], 0LL);

  error = nil;
  XCTAssertTrue([_service closeClaimId:claimId context:[self adjuster] error:&error]);
  claim = PIClaimTestRowOf(_db, @"SELECT * FROM claims WHERE id = ?", @[@(claimId)]);
  XCTAssertEqualObjects(claim[@"status"], @"CLOSED");
  XCTAssertNotNil(claim[@"closed_at"]);

  error = nil;
  XCTAssertFalse([_service closeClaimId:claimId context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
  error = nil;
  XCTAssertFalse([_service settleClaimId:claimId context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
}

- (void)testCloseRequiresSettledClaim {
  int64_t claimId = [self fileClaimWithReserve:0];
  NSError *error = nil;
  XCTAssertFalse([_service closeClaimId:claimId context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorInvalidTransition));
}

#pragma mark Permission denials across methods

- (void)testPermissionDenialsForClaimMethods {
  int64_t claimId = [self fileClaimWithReserve:500000];
  NSError *error = nil;
  XCTAssertNil([_service claimById:claimId context:PIClaimTestActor(@"billing1", @"BILLING") error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));

  error = nil;
  XCTAssertNil([_service searchClaimsWithStatus:nil context:PIClaimTestActor(@"agent1", @"AGENT") error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));

  error = nil;
  XCTAssertFalse([_service settleClaimId:claimId context:PIClaimTestActor(@"auditor1", @"AUDITOR") error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));

  error = nil;
  XCTAssertFalse([_service setFraudScoreClaimId:claimId score:10 context:PIClaimTestActor(@"billing1", @"BILLING") error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));

  int64_t paymentId = [self requestPayment:100000 onClaim:claimId requester:[self adjuster]];
  error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:YES context:[self adjuster] error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));
  error = nil;
  XCTAssertFalse([_service decidePaymentId:paymentId approve:YES context:PIClaimTestActor(@"auditor1", @"AUDITOR") error:&error]);
  XCTAssertTrue(PIClaimTestIsError(error, PIErrorPermissionDenied));
  XCTAssertEqualObjects(PIClaimTestPaymentStatus(_db, paymentId), @"PENDING_APPROVAL");
}

@end
