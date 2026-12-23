#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "../Core/PIClock.h"
#import "../Core/PIContext.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIError.h"
#import "../Services/PIReinsuranceService.h"

#pragma mark - Fixture helpers

// UTC noon for the given day, so the UTC business date string is stable.
static NSDate *PIReinsTestInstant(NSString *day) {
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
  formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
  return [formatter dateFromString:[day stringByAppendingString:@" 12:00:00"]];
}

static PIContext *PIReinsTestActor(NSString *username, NSString *role) {
  return [PIContext contextWithUsername:username role:role sessionToken:@"test-session"];
}

static int64_t PIReinsTestCount(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  return [db scalarInt:sql params:params error:&error];
}

static BOOL PIReinsTestRun(PIDatabase *db, NSString *sql, NSArray *params) {
  NSError *error = nil;
  return [db run:sql params:params error:&error];
}

static BOOL PIReinsTestIsError(NSError *error, PIErrorCode code) {
  return error != nil && [error.domain isEqualToString:PIErrorDomain] && error.code == code;
}

// Inserts customer, property and policy rows directly; returns the policy id.
static int64_t PIReinsTestMakePolicy(PIDatabase *db, NSString *status, NSString *termStart, int64_t premium, int64_t building, int64_t contents, int64_t liability) {
  NSString *now = @"2026-01-01T00:00:00Z";
  int64_t customerSeq = PIReinsTestCount(db, @"SELECT COUNT(*) FROM customers", @[]) + 1;
  PIReinsTestRun(db, @"INSERT INTO customers (customer_no, full_name, date_of_birth, email, phone, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES (?, 'Test Insured', '1980-01-01', NULL, NULL, '1 Main St', 'Springfield', 'IL', '62701', 'ACTIVE', 'fixture', ?, ?)",
                 @[[NSString stringWithFormat:@"CUS-%06lld", (long long)customerSeq], now, now]);
  int64_t customerId = [db lastInsertRowId];
  PIReinsTestRun(db, @"INSERT INTO properties (customer_id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory, created_at) VALUES (?, '1 Main St', 'Springfield', 'IL', '62701', 'FRAME', 1990, 5, 'OWNER_OCCUPIED', 50000000, 'X', 'T2', ?)",
                 @[@(customerId), now]);
  int64_t propertyId = [db lastInsertRowId];
  int64_t policySeq = PIReinsTestCount(db, @"SELECT COUNT(*) FROM policies", @[]) + 1;
  NSString *termEnd = [NSString stringWithFormat:@"%04d-01-01", [[termStart substringToIndex:4] intValue] + 1];
  PIReinsTestRun(db, @"INSERT INTO policies (policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, producer_username, created_by, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 100000, ?, 'fixture rating', 'agent1', 'fixture', ?, ?)",
                 @[[NSString stringWithFormat:@"POL-%06lld", (long long)policySeq], @(customerId), @(propertyId), status, termStart, termEnd, @(building), @(contents), @(liability), @(premium), now, now]);
  return [db lastInsertRowId];
}

#pragma mark - Tests

@interface PIReinsuranceTests : XCTestCase {
  PIDatabase *_db;
  PIReinsuranceService *_service;
  int64_t _treatyId;
  int64_t _policyId;
}
@end

@implementation PIReinsuranceTests

- (void)setUp {
  [super setUp];
  [PIClock setNowForTesting:PIReinsTestInstant(@"2026-12-21")];
  _db = [PITestSupport newDatabaseWithSchema];
  XCTAssertNotNil(_db);
  _service = [[PIReinsuranceService alloc] initWithDatabase:_db];
  // Treaty: 50% share above 1,000,000 cents retention, effective 2027 (matches the fixture policy start year).
  NSError *error = nil;
  NSDictionary *treaty = [_service addTreatyCode:@"TR-2027-A" reinsurer:@"Harbor Re" shareBps:5000 retentionCents:1000000 effectiveYear:2027 context:[self underwriter] error:&error];
  XCTAssertNil(error);
  _treatyId = [treaty[@"id"] longLongValue];
  // Premium 2,500,000; limits 10,000,000 + 2,000,000 + 1,000,000 = 13,000,000.
  _policyId = PIReinsTestMakePolicy(_db, @"ACTIVE", @"2027-03-01", 2500000, 10000000, 2000000, 1000000);
}

- (void)tearDown {
  [PIClock setNowForTesting:nil];
  [_db close];
  _db = nil;
  _service = nil;
  [super tearDown];
}

- (PIContext *)underwriter {
  return PIReinsTestActor(@"underwriter1", @"UNDERWRITER");
}

- (PIContext *)admin {
  return PIReinsTestActor(@"admin1", @"ADMIN");
}

#pragma mark Treaty creation

- (void)testAddTreatyValidReturnsRowAndAudits {
  NSError *error = nil;
  NSDictionary *treaty = [_service addTreatyCode:@"TR-2028-B" reinsurer:@"Northstar Re" shareBps:10000 retentionCents:0 effectiveYear:2028 context:[self admin] error:&error];
  XCTAssertNil(error);
  XCTAssertEqualObjects(treaty[@"treaty_code"], @"TR-2028-B");
  XCTAssertEqualObjects(treaty[@"active"], @1);
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'SUCCESS' AND action = 'TREATY_CREATE'", @[]), 2LL);
}

- (void)testAddTreatyRejectsInvalidFields {
  NSArray *cases = @[
    @[@"tr-lower", @"Harbor Re", @5000, @0, @2027],
    @[@"", @"Harbor Re", @5000, @0, @2027],
    @[@"TR-X", @"   ", @5000, @0, @2027],
    @[@"TR-X", @"Harbor Re", @0, @0, @2027],
    @[@"TR-X", @"Harbor Re", @10001, @0, @2027],
    @[@"TR-X", @"Harbor Re", @5000, @-1, @2027],
    @[@"TR-X", @"Harbor Re", @5000, @0, @1989],
    @[@"TR-X", @"Harbor Re", @5000, @0, @2101]
  ];
  for (NSArray *c in cases) {
    NSError *error = nil;
    NSDictionary *treaty = [_service addTreatyCode:c[0] reinsurer:c[1] shareBps:[c[2] integerValue] retentionCents:[c[3] longLongValue] effectiveYear:[c[4] integerValue] context:[self underwriter] error:&error];
    XCTAssertNil(treaty, @"%@", c);
    XCTAssertTrue(PIReinsTestIsError(error, PIErrorValidation), @"%@", c);
  }
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM treaties", @[]), 1LL);
}

- (void)testAddTreatyDuplicateCodeIsConflict {
  NSError *error = nil;
  NSDictionary *treaty = [_service addTreatyCode:@"TR-2027-A" reinsurer:@"Other Re" shareBps:2000 retentionCents:0 effectiveYear:2027 context:[self underwriter] error:&error];
  XCTAssertNil(treaty);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorConflict));
}

- (void)testTreatyListingIsOrderedAndReadable {
  NSError *error = nil;
  NSArray *rows = [_service treatiesContext:[self underwriter] error:&error];
  XCTAssertNil(error);
  XCTAssertEqual(rows.count, 1U);
  XCTAssertEqualObjects(rows[0][@"treaty_code"], @"TR-2027-A");
}

#pragma mark Cession arithmetic

- (void)testCessionArithmeticUsesShareAboveRetention {
  NSError *error = nil;
  XCTAssertTrue([_service cedePolicyId:_policyId treatyId:_treatyId context:[self underwriter] error:&error]);
  XCTAssertNil(error);
  NSArray *rows = [_service cessionsForPolicyId:_policyId context:[self underwriter] error:&error];
  XCTAssertNil(error);
  XCTAssertEqual(rows.count, 1U);
  // Premium: (2,500,000 - 1,000,000) * 50% = 750,000.
  XCTAssertEqual([rows[0][@"ceded_premium_cents"] longLongValue], 750000LL);
  // Limits: (13,000,000 - 1,000,000) * 50% = 6,000,000.
  XCTAssertEqual([rows[0][@"ceded_limit_cents"] longLongValue], 6000000LL);
  XCTAssertEqualObjects(rows[0][@"treaty_code"], @"TR-2027-A");
  XCTAssertEqualObjects(rows[0][@"reinsurer"], @"Harbor Re");
}

- (void)testCessionRoundsHalfUpOnOddCents {
  // 100,001 premium with zero retention at 50%: 50,000.5 rounds half-up to 50,001.
  int64_t policyId = PIReinsTestMakePolicy(_db, @"ACTIVE", @"2027-06-01", 100001, 1000000, 0, 0);
  NSError *error = nil;
  NSDictionary *zeroRetention = [_service addTreatyCode:@"TR-ZERO" reinsurer:@"Zero Re" shareBps:5000 retentionCents:0 effectiveYear:2027 context:[self underwriter] error:&error];
  XCTAssertNotNil(zeroRetention);
  XCTAssertTrue([_service cedePolicyId:policyId treatyId:[zeroRetention[@"id"] longLongValue] context:[self underwriter] error:&error]);
  NSArray *rows = [_service cessionsForPolicyId:policyId context:[self underwriter] error:&error];
  XCTAssertEqual([rows[0][@"ceded_premium_cents"] longLongValue], 50001LL);
  XCTAssertEqual([rows[0][@"ceded_limit_cents"] longLongValue], 500000LL);
}

- (void)testCessionIsZeroWhenPolicyBelowRetention {
  int64_t policyId = PIReinsTestMakePolicy(_db, @"ACTIVE", @"2027-06-01", 900000, 900000, 0, 0);
  NSError *error = nil;
  XCTAssertTrue([_service cedePolicyId:policyId treatyId:_treatyId context:[self underwriter] error:&error]);
  NSArray *rows = [_service cessionsForPolicyId:policyId context:[self underwriter] error:&error];
  XCTAssertEqual([rows[0][@"ceded_premium_cents"] longLongValue], 0LL);
  XCTAssertEqual([rows[0][@"ceded_limit_cents"] longLongValue], 0LL);
}

#pragma mark Cession rules

- (void)testDuplicateCessionIsConflictAndWritesOneRow {
  NSError *error = nil;
  XCTAssertTrue([_service cedePolicyId:_policyId treatyId:_treatyId context:[self underwriter] error:&error]);
  error = nil;
  XCTAssertFalse([_service cedePolicyId:_policyId treatyId:_treatyId context:[self underwriter] error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorConflict));
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM cessions WHERE policy_id = ?", @[@(_policyId)]), 1LL);
}

- (void)testInactiveTreatyCannotBeUsed {
  XCTAssertTrue(PIReinsTestRun(_db, @"UPDATE treaties SET active = 0 WHERE id = ?", @[@(_treatyId)]));
  NSError *error = nil;
  XCTAssertFalse([_service cedePolicyId:_policyId treatyId:_treatyId context:[self underwriter] error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorValidation));
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM cessions", @[]), 0LL);
}

- (void)testEffectiveYearMustMatchPolicyStartYear {
  int64_t policyId = PIReinsTestMakePolicy(_db, @"ACTIVE", @"2028-01-15", 2500000, 10000000, 0, 0);
  NSError *error = nil;
  XCTAssertFalse([_service cedePolicyId:policyId treatyId:_treatyId context:[self underwriter] error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorValidation));
}

- (void)testOnlyActivePoliciesCanBeCeded {
  int64_t quoted = PIReinsTestMakePolicy(_db, @"QUOTED", @"2027-03-01", 2500000, 10000000, 0, 0);
  NSError *error = nil;
  XCTAssertFalse([_service cedePolicyId:quoted treatyId:_treatyId context:[self underwriter] error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorInvalidTransition));
}

- (void)testMissingPolicyOrTreatyIsNotFound {
  NSError *error = nil;
  XCTAssertFalse([_service cedePolicyId:777777 treatyId:_treatyId context:[self underwriter] error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorNotFound));
  error = nil;
  XCTAssertFalse([_service cedePolicyId:_policyId treatyId:777777 context:[self underwriter] error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorNotFound));
}

- (void)testFailedCessionAuditRollsBackCessionRow {
  NSError *error = nil;
  // Injected failure: the cession row is written first, then the audit row for the same transaction fails.
  XCTAssertTrue([_db executeScript:@"CREATE TRIGGER inject_cede_audit_failure BEFORE INSERT ON audit_log WHEN NEW.action = 'REINSURANCE_CEDE' BEGIN SELECT RAISE(ABORT, 'injected failure'); END;" error:&error]);
  error = nil;
  XCTAssertFalse([_service cedePolicyId:_policyId treatyId:_treatyId context:[self underwriter] error:&error]);
  XCTAssertNotNil(error);
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM cessions", @[]), 0LL);
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE action = 'REINSURANCE_CEDE'", @[]), 0LL);
}

#pragma mark Permissions

- (void)testReinsuranceDeniedForAdjusterBillingAgentSupervisorAuditor {
  NSArray *roles = @[@"ADJUSTER", @"BILLING", @"AGENT", @"SUPERVISOR", @"AUDITOR"];
  int64_t before = PIReinsTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'", @[]);
  for (NSString *role in roles) {
    PIContext *ctx = [PITestSupport contextForRole:role];
    NSError *error = nil;
    XCTAssertNil([_service treatiesContext:ctx error:&error], @"role %@", role);
    XCTAssertTrue(PIReinsTestIsError(error, PIErrorPermissionDenied), @"role %@", role);
  }
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'", @[]) - before, 5LL);
}

- (void)testWriteDeniedForAdjusterAndCessionDeniedForBilling {
  NSError *error = nil;
  XCTAssertNil([_service addTreatyCode:@"TR-NOPE" reinsurer:@"Nope Re" shareBps:100 retentionCents:0 effectiveYear:2027 context:PIReinsTestActor(@"adjuster1", @"ADJUSTER") error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorPermissionDenied));
  error = nil;
  XCTAssertFalse([_service cedePolicyId:_policyId treatyId:_treatyId context:PIReinsTestActor(@"billing1", @"BILLING") error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorPermissionDenied));
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM treaties", @[]), 1LL);
  XCTAssertEqual(PIReinsTestCount(_db, @"SELECT COUNT(*) FROM cessions", @[]), 0LL);
}

- (void)testNilContextIsAuthenticationError {
  NSError *error = nil;
  XCTAssertNil([_service treatiesContext:nil error:&error]);
  XCTAssertTrue(PIReinsTestIsError(error, PIErrorAuthentication));
}

@end
