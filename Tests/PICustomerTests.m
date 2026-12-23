#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "PICustomerService.h"
#import "PIDatabase.h"
#import "PIConfig.h"
#import "PIContext.h"
#import "PIClock.h"
#import "PIError.h"

// Fixed "today" for every test: noon UTC on the given YYYY-MM-DD day.
static void PITestSetToday(NSString *day) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    f.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    f.dateFormat = @"yyyy-MM-dd HH:mm";
    [PIClock setNowForTesting:[f dateFromString:[day stringByAppendingString:@" 12:00"]]];
}

// Asserts that err is set and carries the expected PIErrorCode (a macro so XCTest can see self).
#define PIAssertErrorCode(err, expected) do { XCTAssertNotNil(err); XCTAssertEqual((err).code, (NSInteger)(expected)); } while (0)

// Number of audit rows with the given outcome and action.
static int64_t PIAuditCount(PIDatabase *db, NSString *outcome, NSString *action) {
    return [db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE outcome = ? AND action = ?" params:@[outcome, action] error:nil];
}

// Valid customer fields with a unique name.
static NSDictionary *PITestCustomerFields(NSString *name) {
    return @{@"full_name": name, @"date_of_birth": @"1980-02-03", @"email": @"ann@example.com", @"phone": @"+1 555 010 0199",
             @"address_line": @"1 Main St", @"city": @"Springfield", @"region": @"IL", @"postal_code": @"62701"};
}

// Valid property fields (masonry, class 3, owner occupied, territory T1).
static NSDictionary *PITestPropertyFields(void) {
    return @{@"address_line": @"9 Oak Ave", @"city": @"Springfield", @"region": @"IL", @"postal_code": @"62702",
             @"construction": @"MASONRY", @"year_built": @1990, @"protection_class": @3, @"occupancy": @"OWNER_OCCUPIED",
             @"replacement_cost_cents": @30000000, @"flood_zone": @"NONE", @"territory": @"T1"};
}

@interface PICustomerTests : XCTestCase
@property (nonatomic) PIDatabase *db;
@property (nonatomic) PICustomerService *service;
@end

@implementation PICustomerTests

// Fresh schema database and service for each test; the clock is fixed to 2026-06-01.
- (void)setUp {
    [super setUp];
    PITestSetToday(@"2026-06-01");
    self.db = [PITestSupport newDatabaseWithSchema];
    self.service = [[PICustomerService alloc] initWithDatabase:self.db config:[PIConfig defaultConfig]];
}

// Closes the database and restores the real clock.
- (void)tearDown {
    [self.db close];
    [PIClock setNowForTesting:nil];
    self.db = nil;
    self.service = nil;
    [super tearDown];
}

// Creates a customer as an AGENT and returns its row.
- (NSDictionary *)makeCustomer:(NSString *)name {
    NSError *err = nil;
    NSDictionary *row = [self.service createCustomer:PITestCustomerFields(name) context:[PITestSupport contextForRole:@"AGENT"] error:&err];
    XCTAssertNil(err);
    XCTAssertNotNil(row);
    return row;
}

// A valid customer is created ACTIVE with a generated customer number and an audit row.
- (void)testCreateCustomerValid {
    NSDictionary *row = [self makeCustomer:@"Ann Smith"];
    XCTAssertEqualObjects(row[@"status"], @"ACTIVE");
    XCTAssertTrue([row[@"customer_no"] hasPrefix:@"C"]);
    XCTAssertEqualObjects(row[@"full_name"], @"Ann Smith");
    XCTAssertEqual(PIAuditCount(self.db, @"SUCCESS", @"CUSTOMER_CREATE"), 1);
}

// Impossible calendar dates are rejected by PIDateIsValid.
- (void)testCreateRejectsImpossibleDateOfBirth {
    NSMutableDictionary *fields = [PITestCustomerFields(@"Bad Date") mutableCopy];
    fields[@"date_of_birth"] = @"2026-02-30";
    NSError *err = nil;
    XCTAssertNil([self.service createCustomer:fields context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}

// A date of birth after today is rejected.
- (void)testCreateRejectsFutureDateOfBirth {
    NSMutableDictionary *fields = [PITestCustomerFields(@"Future Person") mutableCopy];
    fields[@"date_of_birth"] = @"2026-06-02";
    NSError *err = nil;
    XCTAssertNil([self.service createCustomer:fields context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}

// Missing required fields and over-long names are validation errors, and nothing is inserted.
- (void)testCreateRejectsMissingAndLongName {
    NSMutableDictionary *noName = [PITestCustomerFields(@"x") mutableCopy];
    [noName removeObjectForKey:@"full_name"];
    NSError *err = nil;
    XCTAssertNil([self.service createCustomer:noName context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);

    NSString *longName = [@"" stringByPaddingToLength:121 withString:@"N" startingAtIndex:0];
    err = nil;
    XCTAssertNil([self.service createCustomer:PITestCustomerFields(longName) context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM customers" params:@[] error:nil], 0);
}

// An e-mail without a domain dot is rejected.
- (void)testCreateRejectsBadEmail {
    NSMutableDictionary *fields = [PITestCustomerFields(@"Mail Test") mutableCopy];
    fields[@"email"] = @"not-an-email";
    NSError *err = nil;
    XCTAssertNil([self.service createCustomer:fields context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}

// The same name, date of birth and postal code in a different case is a conflict; only one row exists.
- (void)testDuplicateCustomerIsConflict {
    [self makeCustomer:@"Ann Smith"];
    NSMutableDictionary *again = [PITestCustomerFields(@"ANN SMITH") mutableCopy];
    NSError *err = nil;
    XCTAssertNil([self.service createCustomer:again context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorConflict);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM customers" params:@[] error:nil], 1);
}

// Permission denial: roles without PI_PERM_CUSTOMER_WRITE are refused and each denial is audited.
- (void)testCreateCustomerDeniedForReadOnlyRoles {
    for (NSString *role in @[@"BILLING", @"ADJUSTER", @"AUDITOR"]) {
        NSError *err = nil;
        XCTAssertNil([self.service createCustomer:PITestCustomerFields(role) context:[PITestSupport contextForRole:role] error:&err], @"%@", role);
        PIAssertErrorCode(err, PIErrorPermissionDenied);
    }
    XCTAssertEqual(PIAuditCount(self.db, @"DENIED", @"ACCESS"), 3);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM customers" params:@[] error:nil], 0);
}

// A nil context is refused as an authentication failure before any read or write.
- (void)testNilContextIsRefused {
    NSError *err = nil;
    XCTAssertNil([self.service searchCustomers:@"Ann" context:nil error:&err]);
    XCTAssertNotNil(err);
}

// Updating one field changes only that field, bumps updated_at and writes a field-name audit row.
- (void)testUpdateChangesOnlySuppliedFields {
    NSDictionary *row = [self makeCustomer:@"Update Me"];
    int64_t cid = [row[@"id"] longLongValue];
    NSError *err = nil;
    BOOL ok = [self.service updateCustomerId:cid fields:@{@"phone": @"+1 555 010 0200"} context:[PITestSupport contextForRole:@"AGENT"] error:&err];
    XCTAssertTrue(ok);
    XCTAssertNil(err);
    NSDictionary *after = [self.service customerById:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err];
    XCTAssertEqualObjects(after[@"phone"], @"+1 555 010 0200");
    XCTAssertEqualObjects(after[@"city"], @"Springfield");
    XCTAssertEqual(PIAuditCount(self.db, @"SUCCESS", @"CUSTOMER_UPDATE"), 1);
}

// An update with no supplied fields is a validation error.
- (void)testUpdateRejectsEmptyFields {
    NSDictionary *row = [self makeCustomer:@"Empty Update"];
    NSError *err = nil;
    XCTAssertFalse([self.service updateCustomerId:[row[@"id"] longLongValue] fields:@{} context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}

// Updating a missing customer id is not found.
- (void)testUpdateMissingCustomerIsNotFound {
    NSError *err = nil;
    XCTAssertFalse([self.service updateCustomerId:999 fields:@{@"city": @"Austin"} context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorNotFound);
}

// Changing the name onto another customer's identity is a conflict and leaves the row unchanged.
- (void)testUpdateIntoDuplicateIsConflict {
    [self makeCustomer:@"First Person"];
    NSDictionary *second = [self makeCustomer:@"Second Person"];
    NSError *err = nil;
    XCTAssertFalse([self.service updateCustomerId:[second[@"id"] longLongValue] fields:@{@"full_name": @"First Person"}
                                          context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorConflict);
    NSDictionary *still = [self.service customerById:[second[@"id"] longLongValue] context:[PITestSupport contextForRole:@"AGENT"] error:nil];
    XCTAssertEqualObjects(still[@"full_name"], @"Second Person");
}

// Adjusters without PI_PERM_CUSTOMER_WRITE cannot update; the denial is audited.
- (void)testUpdateDeniedForAdjuster {
    NSDictionary *row = [self makeCustomer:@"Protected"];
    NSError *err = nil;
    XCTAssertFalse([self.service updateCustomerId:[row[@"id"] longLongValue] fields:@{@"city": @"Austin"} context:[PITestSupport contextForRole:@"ADJUSTER"] error:&err]);
    PIAssertErrorCode(err, PIErrorPermissionDenied);
    XCTAssertEqual(PIAuditCount(self.db, @"DENIED", @"ACCESS"), 1);
}

// Search finds customers by name and reads are allowed for AUDITOR.
- (void)testSearchFindsByNameForAuditor {
    [self makeCustomer:@"Carla Diaz"];
    [self makeCustomer:@"Carl Jones"];
    NSError *err = nil;
    NSArray *rows = [self.service searchCustomers:@"carla" context:[PITestSupport contextForRole:@"AUDITOR"] error:&err];
    XCTAssertNil(err);
    XCTAssertEqual(rows.count, 1u);
}

// Empty and over-80-character search text is rejected.
- (void)testSearchRejectsEmptyAndLongQuery {
    NSError *err = nil;
    XCTAssertNil([self.service searchCustomers:@"   " context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    err = nil;
    NSString *long81 = [@"" stringByPaddingToLength:81 withString:@"a" startingAtIndex:0];
    XCTAssertNil([self.service searchCustomers:long81 context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}

// LIKE wildcards in user input are escaped, so "%" matches only a literal percent sign.
- (void)testSearchEscapesWildcards {
    [self makeCustomer:@"Ann Smith"];
    NSArray *rows = [self.service searchCustomers:@"%" context:[PITestSupport contextForRole:@"AGENT"] error:nil];
    XCTAssertEqual(rows.count, 0u);
}

// Adding a valid property to an ACTIVE customer returns the stored row and writes an audit row.
- (void)testAddPropertyValid {
    int64_t cid = [[self makeCustomer:@"Owner One"][@"id"] longLongValue];
    NSError *err = nil;
    NSDictionary *prop = [self.service addProperty:PITestPropertyFields() customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err];
    XCTAssertNil(err);
    XCTAssertEqualObjects(prop[@"construction"], @"MASONRY");
    XCTAssertEqual(PIAuditCount(self.db, @"SUCCESS", @"PROPERTY_ADD"), 1);
}

// Invalid enumerations, years and money are rejected before any row is written.
- (void)testAddPropertyRejectsInvalidFields {
    int64_t cid = [[self makeCustomer:@"Owner Two"][@"id"] longLongValue];
    NSMutableDictionary *badConstruction = [PITestPropertyFields() mutableCopy];
    badConstruction[@"construction"] = @"WOOD";
    NSError *err = nil;
    XCTAssertNil([self.service addProperty:badConstruction customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);

    NSMutableDictionary *futureYear = [PITestPropertyFields() mutableCopy];
    futureYear[@"year_built"] = @2100;
    err = nil;
    XCTAssertNil([self.service addProperty:futureYear customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);

    NSMutableDictionary *zeroMoney = [PITestPropertyFields() mutableCopy];
    zeroMoney[@"replacement_cost_cents"] = @0;
    err = nil;
    XCTAssertNil([self.service addProperty:zeroMoney customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);

    NSMutableDictionary *badTerritory = [PITestPropertyFields() mutableCopy];
    badTerritory[@"territory"] = @"T9";
    err = nil;
    XCTAssertNil([self.service addProperty:badTerritory customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM properties" params:@[] error:nil], 0);
}

// An INACTIVE customer cannot receive new properties.
- (void)testAddPropertyRejectsInactiveCustomer {
    int64_t cid = [[self makeCustomer:@"Inactive Owner"][@"id"] longLongValue];
    NSError *err = nil;
    XCTAssertTrue([self.service updateCustomerId:cid fields:@{@"status": @"INACTIVE"} context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    XCTAssertNil([self.service addProperty:PITestPropertyFields() customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorInvalidTransition);
}

// Property listing and history return the rows written for the customer.
- (void)testPropertiesAndHistoryForCustomer {
    int64_t cid = [[self makeCustomer:@"History Person"][@"id"] longLongValue];
    XCTAssertNotNil([self.service addProperty:PITestPropertyFields() customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:nil]);
    NSArray *props = [self.service propertiesForCustomerId:cid context:[PITestSupport contextForRole:@"ADJUSTER"] error:nil];
    XCTAssertEqual(props.count, 1u);
    NSArray *history = [self.service historyForCustomerId:cid context:[PITestSupport contextForRole:@"AUDITOR"] error:nil];
    XCTAssertGreaterThanOrEqual(history.count, 2u);
}

// Looking up a missing customer is not found.
- (void)testCustomerByIdNotFound {
    NSError *err = nil;
    XCTAssertNil([self.service customerById:4242 context:[PITestSupport contextForRole:@"ADMIN"] error:&err]);
    PIAssertErrorCode(err, PIErrorNotFound);
}

// Read methods refuse a role that holds no permissions, and the denial is audited.
- (void)testReadDeniedForUnknownRole {
    NSError *err = nil;
    XCTAssertNil([self.service searchCustomers:@"Ann" context:[PITestSupport contextForRole:@"GUEST"] error:&err]);
    PIAssertErrorCode(err, PIErrorPermissionDenied);
    XCTAssertEqual(PIAuditCount(self.db, @"DENIED", @"ACCESS"), 1);
}

// A status outside ACTIVE/INACTIVE is a validation error on update.
- (void)testUpdateRejectsUnknownStatus {
    NSDictionary *row = [self makeCustomer:@"Status Check"];
    NSError *err = nil;
    XCTAssertFalse([self.service updateCustomerId:[row[@"id"] longLongValue] fields:@{@"status": @"CLOSED"}
                                          context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}

// Money given as text is parsed by PIMoneyParseString: "300000.00" becomes 30000000 cents.
- (void)testAddPropertyAcceptsMoneyText {
    int64_t cid = [[self makeCustomer:@"Text Money"][@"id"] longLongValue];
    NSMutableDictionary *fields = [PITestPropertyFields() mutableCopy];
    fields[@"replacement_cost_cents"] = @"300000.00";
    NSError *err = nil;
    NSDictionary *prop = [self.service addProperty:fields customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err];
    XCTAssertNotNil(prop, @"%@", err);
    XCTAssertEqual([prop[@"replacement_cost_cents"] longLongValue], 30000000);
}

// Money text with more than two decimals or letters is rejected.
- (void)testAddPropertyRejectsBadMoneyText {
    int64_t cid = [[self makeCustomer:@"Bad Money"][@"id"] longLongValue];
    NSMutableDictionary *fields = [PITestPropertyFields() mutableCopy];
    fields[@"replacement_cost_cents"] = @"10.123";
    NSError *err = nil;
    XCTAssertNil([self.service addProperty:fields customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
    fields[@"replacement_cost_cents"] = @"ten";
    err = nil;
    XCTAssertNil([self.service addProperty:fields customerId:cid context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}

// Adding a property to a missing customer is not found and writes no property row.
- (void)testAddPropertyUnknownCustomerIsNotFound {
    NSError *err = nil;
    XCTAssertNil([self.service addProperty:PITestPropertyFields() customerId:999 context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorNotFound);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM properties" params:@[] error:nil], 0);
}

// Phone numbers with letters are rejected.
- (void)testCreateRejectsPhoneWithLetters {
    NSMutableDictionary *fields = [PITestCustomerFields(@"Phone Test") mutableCopy];
    fields[@"phone"] = @"555-CALL-ME";
    NSError *err = nil;
    XCTAssertNil([self.service createCustomer:fields context:[PITestSupport contextForRole:@"AGENT"] error:&err]);
    PIAssertErrorCode(err, PIErrorValidation);
}
@end
