#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"
#import "../Services/PIReportService.h"
#import "../Services/PIAdminService.h"

// Inserts customer and property rows and returns the property id (0 on failure).
static int64_t PRInsertProperty(PIDatabase *db) {
    if (![db run:@"INSERT INTO customers (customer_no, full_name, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES ('C-R1', 'Report Customer', '1 Oak', 'Springfield', 'IL', '62701', 'ACTIVE', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')" params:@[] error:nil]) { return 0; }
    int64_t customerId = [db lastInsertRowId];
    NSString *sql = @"INSERT INTO properties (customer_id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory, created_at) VALUES (?, '1 Oak', 'Springfield', 'IL', '62701', 'MASONRY', 2000, 3, 'OWNER_OCCUPIED', 50000000, 'X', 'T2', '2026-01-01T00:00:00Z')";
    if (![db run:sql params:@[@(customerId)] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Inserts a policy on the property with the given number, status and term start; returns its id.
static int64_t PRInsertPolicy(PIDatabase *db, int64_t propertyId, NSString *policyNo, NSString *status, NSString *termStart) {
    NSString *sql = @"INSERT INTO policies (policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, producer_username, created_by, created_at, updated_at) VALUES (?, (SELECT customer_id FROM properties WHERE id = ?), ?, ?, ?, '2027-01-01', 20000000, 5000000, 1000000, 100000, 123450, 'test', 'test_agent', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')";
    if (![db run:sql params:@[policyNo, @(propertyId), @(propertyId), status, termStart] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Inserts a claim row on a policy; reported date is the given date.
static BOOL PRInsertClaim(PIDatabase *db, int64_t policyId, NSString *claimNo, NSString *reported, NSString *status) {
    NSString *sql = @"INSERT INTO claims (claim_no, policy_id, customer_id, loss_date, reported_date, cause_code, description, status, reserve_cents, paid_cents, created_by, created_at, updated_at) VALUES (?, ?, (SELECT customer_id FROM policies WHERE id = ?), '2025-01-01', ?, 'FIRE', 'Kitchen fire', ?, 0, 0, 'seed', ?, ?)";
    return [db run:sql params:@[claimNo, @(policyId), @(policyId), reported, status, [reported stringByAppendingString:@"T08:00:00Z"], [reported stringByAppendingString:@"T08:00:00Z"]] error:nil];
}

// Inserts an invoice for a policy.
static BOOL PRInsertInvoice(PIDatabase *db, int64_t policyId, NSString *invoiceNo, int64_t amount, int64_t paid, NSString *due, NSString *status, NSString *createdDate) {
    NSString *sql = @"INSERT INTO invoices (invoice_no, policy_id, amount_cents, paid_cents, due_date, status, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)";
    return [db run:sql params:@[invoiceNo, @(policyId), @(amount), @(paid), due, status, [createdDate stringByAppendingString:@"T08:00:00Z"]] error:nil];
}

// Splits a CSV document into CRLF-terminated records.
static NSArray *PRRecords(NSString *csv) {
    NSMutableArray *lines = [[csv componentsSeparatedByString:@"\r\n"] mutableCopy];
    if ([lines.lastObject length] == 0) { [lines removeLastObject]; }
    return lines;
}

@interface PIReportTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, strong) PIReportService *service;
@end

@implementation PIReportTests

// Creates a schema database with a single property ready for policies and claims.
- (void)setUp {
    [super setUp];
    [PITestSupport setClockToISO:@"2026-06-15T12:00:00Z"];
    self.db = [PITestSupport newDatabaseWithSchema];
    XCTAssertNotNil(self.db);
    self.service = [[PIReportService alloc] initWithDatabase:self.db];
}

// Closes the database and restores the clock.
- (void)tearDown {
    [PITestSupport removeDatabase:self.db];
    [PITestSupport resetClock];
    self.service = nil;
    self.db = nil;
    [super tearDown];
}

// Comma, quote and newline fields are quoted; quotes are doubled.
- (void)testEscapesCommaQuoteAndNewline {
    XCTAssertEqualObjects([self.service csvEscapeField:@"Smith, John"], @"\"Smith, John\"");
    XCTAssertEqualObjects([self.service csvEscapeField:@"say \"hi\""], @"\"say \"\"hi\"\"\"");
    XCTAssertEqualObjects([self.service csvEscapeField:@"line1\nline2"], @"\"line1\nline2\"");
    XCTAssertEqualObjects([self.service csvEscapeField:@"line1\rline2"], @"\"line1\rline2\"");
    XCTAssertEqualObjects([self.service csvEscapeField:@"plain"], @"plain");
}

// Leading = + - @ get an apostrophe so spreadsheets do not run them as formulas.
- (void)testPrefixesFormulaInjectionCharacters {
    XCTAssertEqualObjects([self.service csvEscapeField:@"=SUM(A1)"], @"'=SUM(A1)");
    XCTAssertEqualObjects([self.service csvEscapeField:@"+cmd"], @"'+cmd");
    XCTAssertEqualObjects([self.service csvEscapeField:@"-2+3"], @"'-2+3");
    XCTAssertEqualObjects([self.service csvEscapeField:@"@HYPERLINK"], @"'@HYPERLINK");
    XCTAssertEqualObjects([self.service csvEscapeField:@"a=b"], @"a=b");
}

// A prefixed value that also needs quoting gets both treatments in the right order.
- (void)testPrefixAndQuotingCombine {
    XCTAssertEqualObjects([self.service csvEscapeField:@"=\"x\",y"], @"\"'=\"\"x\"\",y\"");
    XCTAssertEqualObjects([self.service csvEscapeField:@""], @"");
    XCTAssertEqualObjects([self.service csvEscapeField:nil], @"");
}

// The generated header names the title, the UTC timestamp and the actor.
- (void)testGeneratedHeaderHasTimestampAndActor {
    NSString *header = [self.service generatedHeaderForReportTitle:@"Policy report" actor:@"test_admin"];
    XCTAssertEqualObjects(header, @"Policy report Generated 2026-06-15T12:00:00Z by test_admin");
    XCTAssertEqualObjects([self.service generatedHeaderForReportTitle:@"Claims"], @"Claims Generated 2026-06-15T12:00:00Z");
}

// An empty policy report is the title row and the column header row only.
- (void)testEmptyPolicyReportHasHeaderOnly {
    NSError *error = nil;
    NSString *csv = [self.service policyReportCSVWithStatus:nil fromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertNotNil(csv, @"%@", error);
    NSArray *lines = PRRecords(csv);
    XCTAssertEqual(lines.count, 2u);
    XCTAssertTrue([lines[0] hasPrefix:@"Policy report Generated 2026-06-15T12:00:00Z by test_admin"]);
    XCTAssertTrue([lines[1] hasPrefix:@"policy_no,customer_id,property_id,status"]);
}

// Policies in range appear with the status filter applied; out of range ones are excluded.
- (void)testPolicyReportFiltersByStatusAndDate {
    int64_t propertyId = PRInsertProperty(self.db);
    PRInsertPolicy(self.db, propertyId, @"P-100", @"ACTIVE", @"2026-03-01");
    PRInsertPolicy(self.db, propertyId, @"P-101", @"QUOTED", @"2026-04-01");
    PRInsertPolicy(self.db, propertyId, @"P-102", @"ACTIVE", @"2025-01-01");
    NSError *error = nil;
    PIContext *ctx = [PITestSupport contextForRole:@"ADJUSTER"];
    NSString *active = [self.service policyReportCSVWithStatus:@"ACTIVE" fromDate:@"2026-01-01" toDate:@"2026-12-31" context:ctx error:&error];
    NSArray *lines = PRRecords(active);
    XCTAssertEqual(lines.count, 3u, @"%@", error);
    XCTAssertTrue([lines[2] hasPrefix:@"P-100,"]);
    NSString *all = [self.service policyReportCSVWithStatus:nil fromDate:@"2026-01-01" toDate:@"2026-12-31" context:ctx error:&error];
    XCTAssertEqual(PRRecords(all).count, 4u);
}

// A policy number that starts with a formula character is escaped in the CSV body.
- (void)testPolicyReportEscapesFormulaValues {
    int64_t propertyId = PRInsertProperty(self.db);
    PRInsertPolicy(self.db, propertyId, @"=HYPERLINK", @"ACTIVE", @"2026-03-01");
    NSError *error = nil;
    NSString *csv = [self.service policyReportCSVWithStatus:nil fromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertTrue([csv containsString:@"\r\n'=HYPERLINK,"]);
}

// Reversed or invalid date ranges and unknown status filters are refused.
- (void)testPolicyReportRejectsBadInput {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    XCTAssertNil([self.service policyReportCSVWithStatus:nil fromDate:@"2026-12-31" toDate:@"2026-01-01" context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertNil([self.service policyReportCSVWithStatus:nil fromDate:@"2026-13-01" toDate:@"2026-12-31" context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertNil([self.service policyReportCSVWithStatus:@"BOGUS" fromDate:@"2026-01-01" toDate:@"2026-12-31" context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// AGENT can read policies but has no REPORT permission, so the export is denied.
- (void)testPolicyReportDeniedWithoutReportPermission {
    NSError *error = nil;
    XCTAssertNil([self.service policyReportCSVWithStatus:nil fromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"AGENT"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// Claims are filtered by reported date and carry the claim number in the first column.
- (void)testClaimsReportRowsAndEmptyState {
    int64_t propertyId = PRInsertProperty(self.db);
    int64_t policyId = PRInsertPolicy(self.db, propertyId, @"P-200", @"ACTIVE", @"2026-01-01");
    PRInsertClaim(self.db, policyId, @"CLM-1", @"2026-03-05", @"OPEN");
    PRInsertClaim(self.db, policyId, @"CLM-2", @"2025-03-05", @"OPEN");
    NSError *error = nil;
    PIContext *ctx = [PITestSupport contextForRole:@"ADJUSTER"];
    NSString *csv = [self.service claimsReportCSVFromDate:@"2026-01-01" toDate:@"2026-12-31" context:ctx error:&error];
    NSArray *lines = PRRecords(csv);
    XCTAssertEqual(lines.count, 3u, @"%@", error);
    XCTAssertTrue([lines[2] hasPrefix:@"CLM-1,"]);
    NSString *empty = [self.service claimsReportCSVFromDate:@"2030-01-01" toDate:@"2030-12-31" context:ctx error:&error];
    XCTAssertEqual(PRRecords(empty).count, 2u);
}

// AUDITOR has CLAIM_READ and REPORT, so claims export succeeds; AGENT is denied at claim level.
- (void)testClaimsReportPermissions {
    NSError *error = nil;
    XCTAssertNotNil([self.service claimsReportCSVFromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"AUDITOR"] error:&error]);
    error = nil;
    XCTAssertNil([self.service claimsReportCSVFromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"AGENT"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// Billing rows show outstanding cents and days overdue as of the report date.
- (void)testBillingReportComputesOutstandingAndDaysOverdue {
    int64_t propertyId = PRInsertProperty(self.db);
    int64_t policyId = PRInsertPolicy(self.db, propertyId, @"P-300", @"ACTIVE", @"2026-01-01");
    PRInsertInvoice(self.db, policyId, @"INV-1", 100000, 40000, @"2026-05-01", @"OVERDUE", @"2026-04-01");
    PRInsertInvoice(self.db, policyId, @"INV-2", 50000, 50000, @"2026-05-01", @"PAID", @"2026-04-01");
    PRInsertInvoice(self.db, policyId, @"INV-3", 20000, 0, @"2026-09-01", @"OPEN", @"2026-06-01");
    NSError *error = nil;
    NSString *csv = [self.service billingReportCSVAsOf:@"2026-06-15" context:[PITestSupport contextForRole:@"BILLING"] error:&error];
    XCTAssertNotNil(csv, @"%@", error);
    NSArray *lines = PRRecords(csv);
    XCTAssertEqual(lines.count, 5u);
    XCTAssertTrue([lines[2] isEqualToString:@"INV-1,1,100000,40000,60000,2026-05-01,OVERDUE,45"]);
    XCTAssertTrue([lines[3] isEqualToString:@"INV-2,1,50000,50000,0,2026-05-01,PAID,0"]);
}

// Invoices issued after the report date are excluded.
- (void)testBillingReportExcludesLaterInvoices {
    int64_t propertyId = PRInsertProperty(self.db);
    int64_t policyId = PRInsertPolicy(self.db, propertyId, @"P-301", @"ACTIVE", @"2026-01-01");
    PRInsertInvoice(self.db, policyId, @"INV-LATE", 1000, 0, @"2026-09-01", @"OPEN", @"2026-07-01");
    NSError *error = nil;
    NSString *csv = [self.service billingReportCSVAsOf:@"2026-06-15" context:[PITestSupport contextForRole:@"BILLING"] error:&error];
    XCTAssertEqual(PRRecords(csv).count, 2u);
}

// An invalid report date is refused; SUPERVISOR has BILLING_READ and REPORT and succeeds; AGENT has BILLING_READ but no REPORT, so it is denied.
- (void)testBillingReportValidationAndPermission {
    NSError *error = nil;
    XCTAssertNil([self.service billingReportCSVAsOf:@"not-a-date" context:[PITestSupport contextForRole:@"BILLING"] error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertNotNil([self.service billingReportCSVAsOf:@"2026-06-15" context:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error]);
    error = nil;
    XCTAssertNil([self.service billingReportCSVAsOf:@"2026-06-15" context:[PITestSupport contextForRole:@"AGENT"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// Dashboard counts an empty database as zeros.
- (void)testDashboardCountsOnEmptyDatabase {
    NSError *error = nil;
    NSDictionary *counts = [self.service dashboardCountsContext:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertNotNil(counts, @"%@", error);
    XCTAssertEqualObjects(counts[@"active_policies"], @0);
    XCTAssertEqualObjects(counts[@"open_claims"], @0);
    XCTAssertEqualObjects(counts[@"overdue_invoices"], @0);
    XCTAssertEqualObjects(counts[@"open_referrals"], @0);
    XCTAssertEqualObjects(counts[@"outstanding_cents"], @0);
}

// Dashboard counts reflect policies, claims, overdue invoices and outstanding balances.
- (void)testDashboardCountsWithData {
    int64_t propertyId = PRInsertProperty(self.db);
    int64_t policyId = PRInsertPolicy(self.db, propertyId, @"P-400", @"ACTIVE", @"2026-01-01");
    PRInsertClaim(self.db, policyId, @"CLM-D1", @"2026-03-05", @"OPEN");
    PRInsertInvoice(self.db, policyId, @"INV-D1", 100000, 25000, @"2026-05-01", @"OVERDUE", @"2026-04-01");
    NSError *error = nil;
    NSDictionary *counts = [self.service dashboardCountsContext:[PITestSupport contextForRole:@"AUDITOR"] error:&error];
    XCTAssertEqualObjects(counts[@"active_policies"], @1);
    XCTAssertEqualObjects(counts[@"open_claims"], @1);
    XCTAssertEqualObjects(counts[@"overdue_invoices"], @1);
    XCTAssertEqualObjects(counts[@"outstanding_cents"], @75000);
}

// UNDERWRITER has REPORT and sees the dashboard; AGENT does not.
- (void)testDashboardPermission {
    NSError *error = nil;
    XCTAssertNotNil([self.service dashboardCountsContext:[PITestSupport contextForRole:@"UNDERWRITER"] error:&error]);
    error = nil;
    XCTAssertNil([self.service dashboardCountsContext:[PITestSupport contextForRole:@"AGENT"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// Every successful export writes a REPORT_EXPORT audit row; a denied export writes a DENIED row.
- (void)testExportsAreAudited {
    NSError *error = nil;
    [self.service policyReportCSVWithStatus:nil fromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertGreaterThanOrEqual([self.db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE action = 'REPORT_EXPORT' AND actor = 'test_admin'" params:@[] error:nil], 1);
    [self.service policyReportCSVWithStatus:nil fromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"AGENT"] error:&error];
    XCTAssertGreaterThanOrEqual([self.db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE outcome = 'DENIED'" params:@[] error:nil], 1);
}

// A full policy row: integer cents and ids are written as plain digits in column order.
- (void)testNumericFieldsAreNotPrefixed {
    int64_t propertyId = PRInsertProperty(self.db);
    PRInsertPolicy(self.db, propertyId, @"P-NUM", @"ACTIVE", @"2026-03-01");
    NSError *error = nil;
    NSString *csv = [self.service policyReportCSVWithStatus:nil fromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    NSArray *lines = PRRecords(csv);
    XCTAssertEqualObjects(lines[2], @"P-NUM,1,1,ACTIVE,2026-03-01,2027-01-01,20000000,5000000,1000000,100000,123450,test_agent", @"%@", error);
}

// Every record, including the header-only claims report, is CRLF terminated.
- (void)testCSVIsCRLFTerminated {
    NSError *error = nil;
    NSString *csv = [self.service claimsReportCSVFromDate:@"2026-01-01" toDate:@"2026-12-31" context:[PITestSupport contextForRole:@"ADJUSTER"] error:&error];
    XCTAssertNotNil(csv, @"%@", error);
    XCTAssertTrue([csv hasSuffix:@"\r\n"]);
    XCTAssertFalse([csv hasSuffix:@"\r\n\r\n"]);
    XCTAssertTrue([csv containsString:@"claim_no,policy_id,loss_date,reported_date,cause_code,status,reserve_cents,paid_cents,assigned_to\r\n"]);
}

// The dashboard counts OPEN referrals from the underwriting table.
- (void)testDashboardCountsOpenReferrals {
    int64_t propertyId = PRInsertProperty(self.db);
    int64_t policyId = PRInsertPolicy(self.db, propertyId, @"P-REF", @"REFERRED", @"2026-03-01");
    XCTAssertTrue([self.db run:@"INSERT INTO underwriting_referrals (policy_id, reason, status, created_at) VALUES (?, 'Flood zone A', 'OPEN', '2026-03-01T08:00:00Z')" params:@[@(policyId)] error:nil]);
    NSError *error = nil;
    NSDictionary *counts = [self.service dashboardCountsContext:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertEqualObjects(counts[@"open_referrals"], @1, @"%@", error);
    XCTAssertEqualObjects(counts[@"active_policies"], @0);
}

// Lookups are readable by ADMIN only; UNDERWRITER and AUDITOR are denied.
- (void)testLookupsAdminOnly {
    PIAdminService *admin = [[PIAdminService alloc] initWithDatabase:self.db];
    NSError *error = nil;
    NSArray *rows = [admin lookupsForCategory:@"CAUSE" context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertEqual(rows.count, 7u, @"%@", error);
    XCTAssertEqualObjects(rows[0][@"category"], @"CAUSE");
    XCTAssertNil([admin lookupsForCategory:@"CAUSE" context:[PITestSupport contextForRole:@"UNDERWRITER"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    error = nil;
    XCTAssertNil([admin lookupsForCategory:@"CAUSE" context:[PITestSupport contextForRole:@"AUDITOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// An unknown lookup category is a validation error, not an empty list.
- (void)testLookupsRejectUnknownCategory {
    PIAdminService *admin = [[PIAdminService alloc] initWithDatabase:self.db];
    NSError *error = nil;
    XCTAssertNil([admin lookupsForCategory:@"DROP TABLE" context:[PITestSupport contextForRole:@"ADMIN"] error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// ADMIN deactivates a lookup code; the change is audited and visible in the list.
- (void)testSetLookupActiveUpdatesAndAudits {
    PIAdminService *admin = [[PIAdminService alloc] initWithDatabase:self.db];
    NSError *error = nil;
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    XCTAssertTrue([admin setLookupActive:NO category:@"CAUSE" code:@"HAIL" context:ctx error:&error], @"%@", error);
    NSArray *rows = [admin lookupsForCategory:@"CAUSE" context:ctx error:&error];
    NSDictionary *hail = nil;
    for (NSDictionary *row in rows) {
        if ([row[@"code"] isEqualToString:@"HAIL"]) { hail = row; }
    }
    XCTAssertEqualObjects(hail[@"active"], @0);
    XCTAssertGreaterThanOrEqual([self.db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE action = 'LOOKUP_UPDATE' AND entity_id = 'CAUSE/HAIL'" params:@[] error:nil], 1);
}

// SUPERVISOR cannot change lookups; a missing code is NotFound.
- (void)testSetLookupActivePermissionAndNotFound {
    PIAdminService *admin = [[PIAdminService alloc] initWithDatabase:self.db];
    NSError *error = nil;
    XCTAssertFalse([admin setLookupActive:NO category:@"CAUSE" code:@"HAIL" context:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    error = nil;
    XCTAssertFalse([admin setLookupActive:NO category:@"CAUSE" code:@"NOPE" context:[PITestSupport contextForRole:@"ADMIN"] error:&error]);
    XCTAssertEqual(error.code, PIErrorNotFound);
}

// Job history is visible to SUPERVISOR (JOB_RUN) and denied to ADJUSTER; an empty history is an empty array.
- (void)testJobRunsPermissionAndEmptyState {
    PIAdminService *admin = [[PIAdminService alloc] initWithDatabase:self.db];
    NSError *error = nil;
    NSArray *runs = [admin jobRunsContext:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error];
    XCTAssertEqualObjects(runs, @[], @"%@", error);
    XCTAssertNil([admin jobRunsContext:[PITestSupport contextForRole:@"ADJUSTER"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// System info reports the schema version, main table counts and only the database file name.
- (void)testSystemInfoShowsBasenameOnly {
    PIAdminService *admin = [[PIAdminService alloc] initWithDatabase:self.db];
    NSError *error = nil;
    NSDictionary *info = [admin systemInfoContext:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertNotNil(info, @"%@", error);
    XCTAssertEqualObjects(info[@"schema_version"], @1);
    XCTAssertEqualObjects(info[@"row_counts"][@"customers"], @0);
    NSString *file = info[@"database_file"];
    XCTAssertGreaterThan(file.length, 0u);
    XCTAssertEqual([file rangeOfString:@"/"].location, NSNotFound);
    XCTAssertNil([admin systemInfoContext:[PITestSupport contextForRole:@"AUDITOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

@end
