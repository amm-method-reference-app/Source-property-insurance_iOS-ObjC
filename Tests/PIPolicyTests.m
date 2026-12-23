#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "PIPolicyService.h"
#import "PICustomerService.h"
#import "PIUnderwritingService.h"
#import "PIDatabase.h"
#import "PIConfig.h"
#import "PIContext.h"
#import "PIClock.h"
#import "PIDates.h"
#import "PIError.h"

// Asserts that err is set and carries the expected PIErrorCode (a macro so XCTest can see self).
#define PIAssertErrorCode(err, expected) do { XCTAssertNotNil(err); XCTAssertEqual((err).code, (NSInteger)(expected)); } while (0)

// Fixed "today" for a test: noon UTC on the given YYYY-MM-DD day.
static void PITestSetToday(NSString *day) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    f.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    f.dateFormat = @"yyyy-MM-dd HH:mm";
    [PIClock setNowForTesting:[f dateFromString:[day stringByAppendingString:@" 12:00"]]];
}

// Context for a named user; the username is the actor written to the audit log.
static PIContext *PITestCtx(NSString *username, NSString *role) {
    return [PIContext contextWithUsername:username role:role sessionToken:@"test-token"];
}

// Quote fields: 1,000,000.00 building, 500,000.00 contents, 200,000.00 liability, 1,000.00 deductible.
static NSDictionary *PITestQuoteFields(NSString *termStart, NSString *producer) {
    return @{@"term_start": termStart, @"building_limit_cents": @100000000, @"contents_limit_cents": @50000000,
             @"liability_limit_cents": @20000000, @"deductible_cents": @100000, @"producer_username": producer};
}

// Count of audit rows with the given action and outcome.
static int64_t PIAuditCount(PIDatabase *db, NSString *action, NSString *outcome) {
    return [db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE action = ? AND outcome = ?" params:@[action, outcome] error:nil];
}

@interface PIPolicyTests : XCTestCase
@property (nonatomic) PIDatabase *db;
@property (nonatomic) PIConfig *config;
@property (nonatomic) PIPolicyService *policies;
@property (nonatomic) PICustomerService *customers;
@property (nonatomic) PIUnderwritingService *underwriting;
@end

@implementation PIPolicyTests

// Fresh schema database, services and an active producer user for each test; clock fixed to 2026-06-01.
- (void)setUp {
    [super setUp];
    PITestSetToday(@"2026-06-01");
    self.db = [PITestSupport newDatabaseWithSchema];
    self.config = [PIConfig defaultConfig];
    self.policies = [[PIPolicyService alloc] initWithDatabase:self.db config:self.config];
    self.customers = [[PICustomerService alloc] initWithDatabase:self.db config:self.config];
    self.underwriting = [[PIUnderwritingService alloc] initWithDatabase:self.db];
    [self addUser:@"agent1" role:@"AGENT"];
    [self addUser:@"uw1" role:@"UNDERWRITER"];
    [self addUser:@"uw2" role:@"UNDERWRITER"];
}

// Closes the database and restores the real clock.
- (void)tearDown {
    [self.db close];
    [PIClock setNowForTesting:nil];
    self.db = nil;
    [super tearDown];
}

// Inserts an active user row directly (password fields are placeholders; login is not exercised here).
- (void)addUser:(NSString *)username role:(NSString *)role {
    NSError *err = nil;
    BOOL ok = [self.db run:@"INSERT INTO users (username, display_name, role, password_hash, password_salt, hash_iterations, active, created_at) VALUES (?, ?, ?, 'x', 'y', 10000, 1, ?)"
                    params:@[username, username, role, PITimestampNowString()] error:&err];
    XCTAssertTrue(ok, @"%@", err);
}

// Creates a customer and a T1 masonry property with the given flood zone and protection class; returns the property id.
- (int64_t)propertyWithFlood:(NSString *)zone protectionClass:(NSInteger)pc name:(NSString *)name {
    NSDictionary *customerFields = @{@"full_name": name, @"date_of_birth": @"1980-02-03", @"email": @"owner@example.com",
                                     @"phone": @"5550100", @"address_line": @"1 Main St", @"city": @"Springfield",
                                     @"region": @"IL", @"postal_code": @"62701"};
    NSError *err = nil;
    NSDictionary *customer = [self.customers createCustomer:customerFields context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertNotNil(customer, @"%@", err);
    NSDictionary *property = @{@"address_line": @"9 Oak Ave", @"city": @"Springfield", @"region": @"IL", @"postal_code": @"62702",
                               @"construction": @"MASONRY", @"year_built": @1990, @"protection_class": @(pc), @"occupancy": @"OWNER_OCCUPIED",
                               @"replacement_cost_cents": @30000000, @"flood_zone": zone, @"territory": @"T1"};
    NSDictionary *row = [self.customers addProperty:property customerId:[customer[@"id"] longLongValue] context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertNotNil(row, @"%@", err);
    return [row[@"id"] longLongValue];
}

// Quotes a standard NONE-flood class 3 property as the agent; returns the policy row.
- (NSDictionary *)standardQuoteAs:(NSString *)termStart {
    int64_t pid = [self propertyWithFlood:@"NONE" protectionClass:3 name:[NSString stringWithFormat:@"Owner %@", termStart]];
    NSError *err = nil;
    NSDictionary *policy = [self.policies quoteForPropertyId:pid fields:PITestQuoteFields(termStart, @"agent1") context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertNotNil(policy, @"%@", err);
    return policy;
}

// A valid quote is QUOTED, rated 470,000 cents (250,000 building + 200,000 contents + 20,000 liability), with term_end one year later.
- (void)testQuoteValidCreatesQuotedPolicy {
    NSDictionary *policy = [self standardQuoteAs:@"2026-06-01"];
    XCTAssertEqualObjects(policy[@"status"], @"QUOTED");
    XCTAssertEqualObjects(policy[@"term_end"], @"2027-06-01");
    XCTAssertEqual([policy[@"premium_cents"] longLongValue], 470000);
    XCTAssertEqual([policy[@"version"] longLongValue], 1);
    XCTAssertEqual(PIAuditCount(self.db, @"POLICY_QUOTE", @"SUCCESS"), 1);
}

// A flood AE property is referred: REFERRED policy with one OPEN underwriting referral.
- (void)testQuoteFloodAEIsReferred {
    int64_t pid = [self propertyWithFlood:@"AE" protectionClass:3 name:@"Flood Owner"];
    NSError *err = nil;
    NSDictionary *policy = [self.policies quoteForPropertyId:pid fields:PITestQuoteFields(@"2026-06-01", @"agent1") context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertEqualObjects(policy[@"status"], @"REFERRED");
    XCTAssertNotNil(policy[@"referral_reason"]);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM underwriting_referrals WHERE policy_id = ? AND status = 'OPEN'"
                               params:@[policy[@"id"]] error:nil], 1);
}

// Bad quote input is rejected before anything is written: bad date, zero limit, unknown producer.
- (void)testQuoteRejectsInvalidFields {
    int64_t pid = [self propertyWithFlood:@"NONE" protectionClass:3 name:@"Validation Owner"];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertNil([self.policies quoteForPropertyId:pid fields:PITestQuoteFields(@"2026-02-30", @"agent1") context:ctx error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);

    NSMutableDictionary *zeroBuilding = [PITestQuoteFields(@"2026-06-01", @"agent1") mutableCopy];
    zeroBuilding[@"building_limit_cents"] = @0;
    err = nil;
    XCTAssertNil([self.policies quoteForPropertyId:pid fields:zeroBuilding context:ctx error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);

    err = nil;
    XCTAssertNil([self.policies quoteForPropertyId:pid fields:PITestQuoteFields(@"2026-06-01", @"nobody") context:ctx error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM policies" params:@[] error:nil], 0);
}

// Roles without PI_PERM_POLICY_WRITE (BILLING, ADJUSTER, AUDITOR) are refused and each denial is audited.
- (void)testQuoteDeniedForNonWriterRoles {
    int64_t pid = [self propertyWithFlood:@"NONE" protectionClass:3 name:@"Denied Owner"];
    for (NSString *role in @[@"BILLING", @"ADJUSTER", @"AUDITOR"]) {
        NSError *err = nil;
        XCTAssertNil([self.policies quoteForPropertyId:pid fields:PITestQuoteFields(@"2026-06-01", @"agent1") context:PITestCtx(role, role) error:&err], @"%@", role);
        PIAssertErrorCode(err, PIErrorPermissionDenied);
    }
    XCTAssertEqual(PIAuditCount(self.db, @"ACCESS", @"DENIED"), 3);
}

// A moratorium on the territory covering the term start declines the quote; a term after the moratorium is quoted normally.
- (void)testMoratoriumDeclinesCoveredQuotes {
    NSError *err = nil;
    NSDictionary *row = [self.underwriting addMoratoriumTerritory:@"T1" start:@"2026-01-01" end:@"2026-12-31" reason:@"storm season"
                                                          context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err];
    XCTAssertNotNil(row, @"%@", err);
    int64_t pid = [self propertyWithFlood:@"NONE" protectionClass:3 name:@"Moratorium Owner"];
    NSDictionary *declined = [self.policies quoteForPropertyId:pid fields:PITestQuoteFields(@"2026-06-01", @"agent1") context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertEqualObjects(declined[@"status"], @"DECLINED");
    NSDictionary *quoted = [self.policies quoteForPropertyId:pid fields:PITestQuoteFields(@"2027-06-01", @"agent1") context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertEqualObjects(quoted[@"status"], @"QUOTED");
}

// QUOTED -> ACTIVE creates one invoice of the full premium due 30 days after term start, and a 10% commission; version becomes 2.
- (void)testBindCreatesInvoiceAndCommission {
    NSDictionary *policy = [self standardQuoteAs:@"2026-06-01"];
    int64_t pid = [policy[@"id"] longLongValue];
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    XCTAssertNil(err);
    NSDictionary *after = [self.policies policyById:pid context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertEqualObjects(after[@"status"], @"ACTIVE");
    XCTAssertEqual([after[@"version"] longLongValue], 2);
    NSDictionary *invoice = [self.db query:@"SELECT amount_cents, due_date, status FROM invoices WHERE policy_id = ?" params:@[@(pid)] error:nil].firstObject;
    XCTAssertEqual([invoice[@"amount_cents"] longLongValue], 470000);
    XCTAssertEqualObjects(invoice[@"due_date"], @"2026-07-01");
    NSDictionary *commission = [self.db query:@"SELECT rate_bps, amount_cents, producer FROM commissions WHERE policy_id = ?" params:@[@(pid)] error:nil].firstObject;
    XCTAssertEqual([commission[@"rate_bps"] longLongValue], 1000);
    XCTAssertEqual([commission[@"amount_cents"] longLongValue], 47000);
    XCTAssertEqualObjects(commission[@"producer"], @"agent1");
}

// A REFERRED policy cannot be bound until underwriting approves it.
- (void)testBindRejectsReferredPolicy {
    int64_t pid = [self propertyWithFlood:@"AE" protectionClass:3 name:@"Referred Owner"];
    NSError *err = nil;
    NSDictionary *policy = [self.policies quoteForPropertyId:pid fields:PITestQuoteFields(@"2026-06-01", @"agent1") context:PITestCtx(@"agent1", @"AGENT") error:&err];
    XCTAssertFalse([self.policies bindPolicyId:[policy[@"id"] longLongValue] context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
}

// Binding an already ACTIVE policy is an invalid transition.
- (void)testBindTwiceIsInvalidTransition {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    XCTAssertFalse([self.policies bindPolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
}

// Rollback: an invoice_no collision on the first insert inside bind leaves the policy QUOTED, version 1, with no commission and no bind audit.
- (void)testBindRollsBackOnInvoiceCollision {
    NSDictionary *policy = [self standardQuoteAs:@"2026-06-01"];
    int64_t pid = [policy[@"id"] longLongValue];
    NSString *collidingNo = [NSString stringWithFormat:@"INV-%@", policy[@"policy_no"]];
    NSError *err = nil;
    XCTAssertTrue([self.db run:@"INSERT INTO invoices (invoice_no, policy_id, amount_cents, paid_cents, due_date, status, created_at) VALUES (?, ?, 100, 0, '2026-07-01', 'OPEN', ?)"
                        params:@[collidingNo, @(pid), PITimestampNowString()] error:&err]);
    NSInteger auditBefore = (NSInteger)PIAuditCount(self.db, @"POLICY_BIND", @"SUCCESS");

    XCTAssertFalse([self.policies bindPolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    XCTAssertNotNil(err);
    NSDictionary *after = [self.policies policyById:pid context:PITestCtx(@"agent1", @"AGENT") error:nil];
    XCTAssertEqualObjects(after[@"status"], @"QUOTED");
    XCTAssertEqual([after[@"version"] longLongValue], 1);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM commissions WHERE policy_id = ?" params:@[@(pid)] error:nil], 0);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM invoices WHERE policy_id = ?" params:@[@(pid)] error:nil], 1);
    XCTAssertEqual(PIAuditCount(self.db, @"POLICY_BIND", @"SUCCESS"), (int64_t)auditBefore);
}

// Endorsement on an ACTIVE policy: seq 1, premium +30,000 and contents +1,000,000; version increments to 3.
- (void)testEndorseAdjustsPremiumAndLimit {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:ctx error:&err]);
    XCTAssertTrue([self.policies endorsePolicyId:pid description:@"Add scheduled jewelry" premiumDeltaCents:30000 limitDeltaCents:1000000 context:ctx error:&err]);
    NSDictionary *after = [self.policies policyById:pid context:ctx error:&err];
    XCTAssertEqual([after[@"premium_cents"] longLongValue], 500000);
    XCTAssertEqual([after[@"contents_limit_cents"] longLongValue], 51000000);
    XCTAssertEqual([after[@"version"] longLongValue], 3);
    NSArray *rows = [self.policies endorsementsForPolicyId:pid context:ctx error:&err];
    XCTAssertEqual(rows.count, 1u);
    XCTAssertEqual([rows[0][@"seq"] longLongValue], 1);
}

// An endorsement that would drive the premium below zero is rejected and nothing changes.
- (void)testEndorseRejectsNegativePremium {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:ctx error:&err]);
    XCTAssertFalse([self.policies endorsePolicyId:pid description:@"Too big" premiumDeltaCents:-600000 limitDeltaCents:0 context:ctx error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    NSDictionary *after = [self.policies policyById:pid context:ctx error:nil];
    XCTAssertEqual([after[@"premium_cents"] longLongValue], 470000);
    XCTAssertEqual([self.policies endorsementsForPolicyId:pid context:ctx error:nil].count, 0u);
}

// Endorsing a QUOTED (not yet bound) policy is an invalid transition.
- (void)testEndorseRequiresActivePolicy {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    NSError *err = nil;
    XCTAssertFalse([self.policies endorsePolicyId:pid description:@"Early" premiumDeltaCents:100 limitDeltaCents:0 context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
}

// Renewal window: 60 days before term end is allowed; 61 days is refused.
- (void)testRenewalWindowBoundary {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"uw1", @"UNDERWRITER");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    XCTAssertNil([self.policies createRenewalForPolicyId:pid asOf:@"2027-04-01" context:ctx error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
    err = nil;
    NSDictionary *renewal = [self.policies createRenewalForPolicyId:pid asOf:@"2027-04-02" context:ctx error:&err];
    XCTAssertNotNil(renewal, @"%@", err);
    XCTAssertEqualObjects(renewal[@"status"], @"QUOTED");
    XCTAssertEqualObjects(renewal[@"term_start"], @"2027-06-01");
    XCTAssertEqualObjects(renewal[@"term_end"], @"2028-06-01");
    XCTAssertEqual([renewal[@"renewed_from_id"] longLongValue], pid);
    XCTAssertEqualObjects(renewal[@"producer_username"], @"agent1");
    XCTAssertEqual([renewal[@"premium_cents"] longLongValue], 470000);
}

// A second renewal of the same policy is a conflict; the original stays ACTIVE.
- (void)testNoDoubleRenewal {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"uw1", @"UNDERWRITER");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    XCTAssertNotNil([self.policies createRenewalForPolicyId:pid asOf:@"2027-04-02" context:ctx error:&err]);
    err = nil;
    XCTAssertNil([self.policies createRenewalForPolicyId:pid asOf:@"2027-04-02" context:ctx error:&err]);
    PIAssertErrorCode(err, PIErrorConflict);
    XCTAssertEqualObjects([self.policies policyById:pid context:ctx error:nil][@"status"], @"ACTIVE");
}

// renewPolicyId uses today's clock: on 2027-04-02 the renewal is created.
- (void)testRenewPolicyUsesToday {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"uw1", @"UNDERWRITER");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PITestSetToday(@"2027-04-02");
    NSDictionary *renewal = [self.policies renewPolicyId:pid context:ctx error:&err];
    XCTAssertEqualObjects(renewal[@"status"], @"QUOTED");
}

// Cancel on 2026-12-21 with 162 unexpired days of 365: 470,000 x 162 / 365 = 208,602.74 -> 208,603 refund row (PENDING_APPROVAL).
- (void)testCancelCreatesProRataRefundRequest {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:ctx error:&err]);
    PITestSetToday(@"2026-12-21");
    XCTAssertTrue([self.policies cancelPolicyId:pid reason:@"Sold property" context:ctx error:&err]);
    NSDictionary *after = [self.policies policyById:pid context:ctx error:&err];
    XCTAssertEqualObjects(after[@"status"], @"CANCELLED");
    XCTAssertNotNil(after[@"cancelled_at"]);
    NSDictionary *refund = [self.db query:@"SELECT amount_cents, status FROM refunds WHERE policy_id = ?" params:@[@(pid)] error:nil].firstObject;
    XCTAssertEqual([refund[@"amount_cents"] longLongValue], 208603);
    XCTAssertEqualObjects(refund[@"status"], @"PENDING_APPROVAL");
}

// Cancelling a QUOTED policy is an invalid transition.
- (void)testCancelRequiresActivePolicy {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    NSError *err = nil;
    XCTAssertFalse([self.policies cancelPolicyId:pid reason:@"Changed mind" context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
}

// Reinstatement within 30 days restores ACTIVE, clears cancel fields and rejects the pending refund.
- (void)testReinstateWithinWindow {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:ctx error:&err]);
    PITestSetToday(@"2026-12-21");
    XCTAssertTrue([self.policies cancelPolicyId:pid reason:@"Payment dispute" context:ctx error:&err]);
    PITestSetToday(@"2027-01-10");
    XCTAssertTrue([self.policies reinstatePolicyId:pid context:ctx error:&err]);
    NSDictionary *after = [self.policies policyById:pid context:ctx error:&err];
    XCTAssertEqualObjects(after[@"status"], @"ACTIVE");
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM refunds WHERE policy_id = ? AND status = 'REJECTED'" params:@[@(pid)] error:nil], 1);
}

// Reinstatement 35 days after cancellation is refused and the policy stays CANCELLED.
- (void)testReinstateAfterWindowIsRefused {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:ctx error:&err]);
    PITestSetToday(@"2026-12-21");
    XCTAssertTrue([self.policies cancelPolicyId:pid reason:@"Sold property" context:ctx error:&err]);
    PITestSetToday(@"2027-01-25");
    XCTAssertFalse([self.policies reinstatePolicyId:pid context:ctx error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
    XCTAssertEqualObjects([self.policies policyById:pid context:ctx error:nil][@"status"], @"CANCELLED");
}

// Optimistic lock: a stale version is refused with PIErrorConflict and the row is untouched.
- (void)testStaleVersionIsConflict {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    NSError *err = nil;
    PIDatabase *db = self.db;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        return PIPolicyUpdateVersioned(db, pid, 7, @{@"status": @"ACTIVE"}, e);
    } error:&err];
    XCTAssertFalse(ok);
    PIAssertErrorCode(err, PIErrorConflict);
    XCTAssertEqualObjects([self.policies policyById:pid context:PITestCtx(@"agent1", @"AGENT") error:nil][@"status"], @"QUOTED");
}

// Reads are allowed for AUDITOR; a status filter returns only matching rows and an unknown status is refused.
- (void)testSearchByStatusAndReadPermission {
    [self standardQuoteAs:@"2026-06-01"];
    PIContext *auditor = PITestCtx(@"aud1", @"AUDITOR");
    NSError *err = nil;
    XCTAssertEqual([self.policies searchPoliciesWithStatus:@"QUOTED" context:auditor error:&err].count, 1u);
    XCTAssertEqual([self.policies searchPoliciesWithStatus:nil context:auditor error:&err].count, 1u);
    XCTAssertNil([self.policies searchPoliciesWithStatus:@"BOGUS" context:auditor error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    err = nil;
    XCTAssertNil([self.policies searchPoliciesWithStatus:nil context:PITestCtx(@"guest1", @"GUEST") error:&err]);
    PIAssertErrorCode(err, PIErrorPermissionDenied);
}

// Bind, endorse, cancel and renew are refused for roles without PI_PERM_POLICY_WRITE (BILLING, ADJUSTER, AUDITOR).
- (void)testLifecycleDeniedForNonWriters {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:ctx error:&err]);
    for (NSString *role in @[@"BILLING", @"ADJUSTER", @"AUDITOR"]) {
        PIContext *denied = PITestCtx(role, role);
        err = nil;
        XCTAssertFalse([self.policies endorsePolicyId:pid description:@"x" premiumDeltaCents:1 limitDeltaCents:0 context:denied error:&err], @"%@", role);
        PIAssertErrorCode(err, PIErrorPermissionDenied);
        err = nil;
        XCTAssertFalse([self.policies cancelPolicyId:pid reason:@"x" context:denied error:&err], @"%@", role);
        PIAssertErrorCode(err, PIErrorPermissionDenied);
        err = nil;
        XCTAssertNil([self.policies renewPolicyId:pid context:denied error:&err], @"%@", role);
        PIAssertErrorCode(err, PIErrorPermissionDenied);
    }
    XCTAssertEqual(PIAuditCount(self.db, @"ACCESS", @"DENIED"), 9);
    XCTAssertEqualObjects([self.policies policyById:pid context:ctx error:nil][@"status"], @"ACTIVE");
}

// A bind attempt by BILLING is refused and the policy stays QUOTED.
- (void)testBindDeniedForBillingLeavesQuoted {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    NSError *err = nil;
    XCTAssertFalse([self.policies bindPolicyId:pid context:PITestCtx(@"bill1", @"BILLING") error:&err]);
    PIAssertErrorCode(err, PIErrorPermissionDenied);
    XCTAssertEqualObjects([self.policies policyById:pid context:PITestCtx(@"agent1", @"AGENT") error:nil][@"status"], @"QUOTED");
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM invoices" params:@[] error:nil], 0);
}

// Operations on an unknown policy id are not found, and the bind path reports it without writing.
- (void)testUnknownPolicyIsNotFound {
    NSError *err = nil;
    XCTAssertFalse([self.policies bindPolicyId:777 context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorNotFound);
    err = nil;
    XCTAssertNil([self.policies policyById:777 context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorNotFound);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM invoices" params:@[] error:nil], 0);
}

// Quoting a property id that does not exist is not found and writes no policy.
- (void)testQuoteUnknownPropertyIsNotFound {
    NSError *err = nil;
    XCTAssertNil([self.policies quoteForPropertyId:555 fields:PITestQuoteFields(@"2026-06-01", @"agent1") context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorNotFound);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM policies" params:@[] error:nil], 0);
}

// Reinstating a policy that was never cancelled is an invalid transition.
- (void)testReinstateRequiresCancelledPolicy {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    NSError *err = nil;
    XCTAssertFalse([self.policies reinstatePolicyId:pid context:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
}

// Endorsement sequence numbers increase per policy: two endorsements give seq 1 and 2.
- (void)testEndorsementSequenceIncreases {
    int64_t pid = [[self standardQuoteAs:@"2026-06-01"][@"id"] longLongValue];
    PIContext *ctx = PITestCtx(@"agent1", @"AGENT");
    NSError *err = nil;
    XCTAssertTrue([self.policies bindPolicyId:pid context:ctx error:&err]);
    XCTAssertTrue([self.policies endorsePolicyId:pid description:@"First" premiumDeltaCents:1000 limitDeltaCents:0 context:ctx error:&err]);
    XCTAssertTrue([self.policies endorsePolicyId:pid description:@"Second" premiumDeltaCents:-1000 limitDeltaCents:0 context:ctx error:&err]);
    NSArray *rows = [self.policies endorsementsForPolicyId:pid context:ctx error:&err];
    XCTAssertEqual(rows.count, 2u);
    XCTAssertEqual([rows[1][@"seq"] longLongValue], 2);
    XCTAssertEqual([[self.policies policyById:pid context:ctx error:nil][@"premium_cents"] longLongValue], 470000);
}
@end
