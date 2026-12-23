#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "PIUnderwritingService.h"
#import "PIPolicyService.h"
#import "PICustomerService.h"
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

// Count of audit rows with the given action and outcome.
static int64_t PIAuditCount(PIDatabase *db, NSString *action, NSString *outcome) {
    return [db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE action = ? AND outcome = ?" params:@[action, outcome] error:nil];
}

@interface PIUnderwritingTests : XCTestCase
@property (nonatomic) PIDatabase *db;
@property (nonatomic) PIPolicyService *policies;
@property (nonatomic) PICustomerService *customers;
@property (nonatomic) PIUnderwritingService *underwriting;
@end

@implementation PIUnderwritingTests

// Fresh schema database and services; users producer (agent1), underwriters uw1 and uw2; clock fixed to 2026-06-01.
- (void)setUp {
    [super setUp];
    PITestSetToday(@"2026-06-01");
    self.db = [PITestSupport newDatabaseWithSchema];
    PIConfig *config = [PIConfig defaultConfig];
    self.policies = [[PIPolicyService alloc] initWithDatabase:self.db config:config];
    self.customers = [[PICustomerService alloc] initWithDatabase:self.db config:config];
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

// Quotes a flood AE property (always referred) with the given producer; returns the REFERRED policy row.
- (NSDictionary *)referredPolicyWithProducer:(NSString *)producer name:(NSString *)name {
    NSError *err = nil;
    PIContext *agent = PITestCtx(@"agent1", @"AGENT");
    NSDictionary *customer = [self.customers createCustomer:@{@"full_name": name, @"date_of_birth": @"1980-02-03", @"email": @"owner@example.com",
                                                              @"phone": @"5550100", @"address_line": @"1 Main St", @"city": @"Springfield",
                                                              @"region": @"IL", @"postal_code": @"62701"}
                                                    context:agent error:&err];
    XCTAssertNotNil(customer, @"%@", err);
    NSDictionary *property = [self.customers addProperty:@{@"address_line": @"9 Oak Ave", @"city": @"Springfield", @"region": @"IL",
                                                           @"postal_code": @"62702", @"construction": @"MASONRY", @"year_built": @1990,
                                                           @"protection_class": @3, @"occupancy": @"OWNER_OCCUPIED",
                                                           @"replacement_cost_cents": @30000000, @"flood_zone": @"AE", @"territory": @"T1"}
                                              customerId:[customer[@"id"] longLongValue] context:agent error:&err];
    XCTAssertNotNil(property, @"%@", err);
    NSDictionary *policy = [self.policies quoteForPropertyId:[property[@"id"] longLongValue]
                                                      fields:@{@"term_start": @"2026-06-01", @"building_limit_cents": @100000000,
                                                               @"contents_limit_cents": @50000000, @"liability_limit_cents": @20000000,
                                                               @"deductible_cents": @100000, @"producer_username": producer}
                                                     context:agent error:&err];
    XCTAssertEqualObjects(policy[@"status"], @"REFERRED", @"%@", err);
    return policy;
}

// The open referral id for a policy.
- (int64_t)referralIdForPolicy:(NSDictionary *)policy {
    return [self.db scalarInt:@"SELECT id FROM underwriting_referrals WHERE policy_id = ?" params:@[policy[@"id"]] error:nil];
}

// Approving a referral moves the policy to QUOTED, the referral to APPROVED, and writes a SUCCESS audit row.
- (void)testApproveReferralMovesPolicyToQuoted {
    NSDictionary *policy = [self referredPolicyWithProducer:@"agent1" name:@"Approve Me"];
    NSError *err = nil;
    XCTAssertTrue([self.underwriting decideReferralId:[self referralIdForPolicy:policy] approve:YES note:@"Acceptable risk"
                                              context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err]);
    XCTAssertEqualObjects([self.policies policyById:[policy[@"id"] longLongValue] context:PITestCtx(@"uw1", @"UNDERWRITER") error:nil][@"status"], @"QUOTED");
    NSDictionary *referral = [self.db query:@"SELECT status, decided_by FROM underwriting_referrals WHERE policy_id = ?" params:@[policy[@"id"]] error:nil].firstObject;
    XCTAssertEqualObjects(referral[@"status"], @"APPROVED");
    XCTAssertEqualObjects(referral[@"decided_by"], @"uw1");
    XCTAssertEqual(PIAuditCount(self.db, @"REFERRAL_APPROVE", @"SUCCESS"), 1);
}

// Declining a referral moves the policy to DECLINED and the referral to DECLINED.
- (void)testDeclineReferralMovesPolicyToDeclined {
    NSDictionary *policy = [self referredPolicyWithProducer:@"agent1" name:@"Decline Me"];
    NSError *err = nil;
    XCTAssertTrue([self.underwriting decideReferralId:[self referralIdForPolicy:policy] approve:NO note:nil
                                              context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err]);
    XCTAssertEqualObjects([self.policies policyById:[policy[@"id"] longLongValue] context:PITestCtx(@"uw1", @"UNDERWRITER") error:nil][@"status"], @"DECLINED");
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM underwriting_referrals WHERE policy_id = ? AND status = 'DECLINED'" params:@[policy[@"id"]] error:nil], 1);
}

// The producer may not decide a referral on its own policy; the refusal is PIErrorPermissionDenied, changes nothing, and is audited as DENIED.
- (void)testProducerCannotDecideOwnReferral {
    NSDictionary *policy = [self referredPolicyWithProducer:@"uw1" name:@"Self Decide"];
    NSError *err = nil;
    XCTAssertFalse([self.underwriting decideReferralId:[self referralIdForPolicy:policy] approve:YES note:nil
                                               context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err]);
    PIAssertErrorCode(err, PIErrorPermissionDenied);
    XCTAssertEqualObjects([self.policies policyById:[policy[@"id"] longLongValue] context:PITestCtx(@"uw1", @"UNDERWRITER") error:nil][@"status"], @"REFERRED");
    XCTAssertEqual(PIAuditCount(self.db, @"REFERRAL_DECIDE", @"DENIED"), 1);
}

// A referral can be decided only once; the second decision is an invalid transition.
- (void)testReferralDecidedOnlyOnce {
    NSDictionary *policy = [self referredPolicyWithProducer:@"agent1" name:@"Twice"];
    int64_t rid = [self referralIdForPolicy:policy];
    NSError *err = nil;
    XCTAssertTrue([self.underwriting decideReferralId:rid approve:YES note:nil context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err]);
    XCTAssertFalse([self.underwriting decideReferralId:rid approve:NO note:nil context:PITestCtx(@"uw2", @"UNDERWRITER") error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
}

// Referral decisions are limited to PI_PERM_UNDERWRITE: AGENT and BILLING are refused and each denial is audited.
- (void)testDecisionDeniedForNonUnderwriters {
    NSDictionary *policy = [self referredPolicyWithProducer:@"agent1" name:@"Denied Decide"];
    int64_t rid = [self referralIdForPolicy:policy];
    for (NSString *role in @[@"AGENT", @"BILLING"]) {
        NSError *err = nil;
        XCTAssertFalse([self.underwriting decideReferralId:rid approve:YES note:nil context:PITestCtx(role, role) error:&err], @"%@", role);
        PIAssertErrorCode(err, PIErrorPermissionDenied);
    }
    XCTAssertEqual(PIAuditCount(self.db, @"ACCESS", @"DENIED"), 2);
    XCTAssertEqualObjects([self.policies policyById:[policy[@"id"] longLongValue] context:PITestCtx(@"uw1", @"UNDERWRITER") error:nil][@"status"], @"REFERRED");
}

// Open referrals list contains only OPEN rows; after a decision the list is empty.
- (void)testOpenReferralsListsOnlyOpen {
    NSDictionary *policy = [self referredPolicyWithProducer:@"agent1" name:@"List Me"];
    PIContext *uw = PITestCtx(@"uw1", @"UNDERWRITER");
    NSError *err = nil;
    XCTAssertEqual([self.underwriting openReferralsContext:uw error:&err].count, 1u);
    XCTAssertTrue([self.underwriting decideReferralId:[self referralIdForPolicy:policy] approve:NO note:nil context:uw error:&err]);
    XCTAssertEqual([self.underwriting openReferralsContext:uw error:&err].count, 0u);
}

// A moratorium with an end before its start is rejected; a bad territory code is rejected; nothing is inserted.
- (void)testMoratoriumValidation {
    PIContext *uw = PITestCtx(@"uw1", @"UNDERWRITER");
    NSError *err = nil;
    XCTAssertNil([self.underwriting addMoratoriumTerritory:@"T1" start:@"2026-06-10" end:@"2026-06-01" reason:@"bad range" context:uw error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    err = nil;
    XCTAssertNil([self.underwriting addMoratoriumTerritory:@"T9" start:@"2026-06-01" end:@"2026-06-10" reason:@"bad code" context:uw error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    err = nil;
    XCTAssertNil([self.underwriting addMoratoriumTerritory:@"T1" start:@"2026-02-30" end:@"2026-06-10" reason:@"bad date" context:uw error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM moratoriums" params:@[] error:nil], 0);
}

// A valid moratorium is stored and covers its inclusive date range only.
- (void)testMoratoriumCoversInclusiveRange {
    PIContext *uw = PITestCtx(@"uw1", @"UNDERWRITER");
    NSError *err = nil;
    XCTAssertNotNil([self.underwriting addMoratoriumTerritory:@"T3" start:@"2026-06-01" end:@"2026-06-30" reason:@"flood event" context:uw error:&err]);
    XCTAssertTrue([self.underwriting territoryIsUnderMoratorium:@"T3" onDate:@"2026-06-01" context:uw error:&err]);
    XCTAssertTrue([self.underwriting territoryIsUnderMoratorium:@"T3" onDate:@"2026-06-30" context:uw error:&err]);
    XCTAssertFalse([self.underwriting territoryIsUnderMoratorium:@"T3" onDate:@"2026-07-01" context:uw error:&err]);
    XCTAssertFalse([self.underwriting territoryIsUnderMoratorium:@"T2" onDate:@"2026-06-15" context:uw error:&err]);
    XCTAssertEqual([self.underwriting moratoriumsContext:uw error:&err].count, 1u);
}

// Adjusters and agents are refused for moratorium writes and reads, with DENIED audit rows.
- (void)testMoratoriumDeniedForAdjuster {
    NSError *err = nil;
    XCTAssertNil([self.underwriting addMoratoriumTerritory:@"T1" start:@"2026-06-01" end:@"2026-06-10" reason:@"nope" context:PITestCtx(@"adj1", @"ADJUSTER") error:&err]);
    PIAssertErrorCode(err, PIErrorPermissionDenied);
    err = nil;
    XCTAssertNil([self.underwriting moratoriumsContext:PITestCtx(@"agent1", @"AGENT") error:&err]);
    PIAssertErrorCode(err, PIErrorPermissionDenied);
    XCTAssertEqual(PIAuditCount(self.db, @"ACCESS", @"DENIED"), 2);
}

// A nil context is refused before any work.
- (void)testNilContextRefused {
    NSError *err = nil;
    XCTAssertNil([self.underwriting openReferralsContext:nil error:&err]);
    XCTAssertNotNil(err);
}

// Decision notes longer than 500 characters are rejected and the referral stays OPEN.
- (void)testDecisionNoteTooLongIsRejected {
    NSDictionary *policy = [self referredPolicyWithProducer:@"agent1" name:@"Long Note"];
    int64_t rid = [self referralIdForPolicy:policy];
    NSString *note = [@"" stringByPaddingToLength:501 withString:@"n" startingAtIndex:0];
    NSError *err = nil;
    XCTAssertFalse([self.underwriting decideReferralId:rid approve:YES note:note context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    XCTAssertEqual([self.underwriting openReferralsContext:PITestCtx(@"uw1", @"UNDERWRITER") error:nil].count, 1u);
}

// Deciding a referral id that does not exist is not found.
- (void)testDecideUnknownReferralIsNotFound {
    NSError *err = nil;
    XCTAssertFalse([self.underwriting decideReferralId:999 approve:YES note:nil context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err]);
    PIAssertErrorCode(err, PIErrorNotFound);
}

// Territory codes are checked case-sensitively against T1 to T5 (lowercase is rejected).
- (void)testLowercaseTerritoryRejected {
    NSError *err = nil;
    XCTAssertNil([self.underwriting addMoratoriumTerritory:@"t1" start:@"2026-06-01" end:@"2026-06-10" reason:@"case" context:PITestCtx(@"uw1", @"UNDERWRITER") error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}
@end
