#import "PIReportService.h"
#import "PIDatabase.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIPermissions.h"
#import "PIAuditService.h"
#import "PIDates.h"

static NSString *const kPIReportCRLF = @"\r\n";

// Sets the out parameter when it is provided.
static void PISetError(NSError **error, PIErrorCode code, NSString *message) {
    if (error) { *error = PIMakeError(code, message); }
}

// Escapes one text field for CSV: spreadsheet formula prefix first, then RFC 4180 quoting.
static NSString *PIEscapeCSV(NSString *value) {
    if (!value) { return @""; }
    NSString *v = value;
    if (v.length > 0) {
        unichar first = [v characterAtIndex:0];
        if (first == '=' || first == '+' || first == '-' || first == '@' || first == '\t' || first == '\r') {
            v = [@"'" stringByAppendingString:v];
        }
    }
    NSCharacterSet *quoteTriggers = [NSCharacterSet characterSetWithCharactersInString:@",\"\r\n"];
    if ([v rangeOfCharacterFromSet:quoteTriggers].location == NSNotFound) { return v; }
    NSString *doubled = [v stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""];
    return [NSString stringWithFormat:@"\"%@\"", doubled];
}

// Formats an integer column value as plain text; numbers are never escaped.
static NSString *PICSVNumber(id value) {
    return [NSString stringWithFormat:@"%lld", [value longLongValue]];
}

// Joins fields into one CSV record: NSString fields are escaped, NSNumber fields are written as plain numbers.
static NSString *PICSVRecord(NSArray *fields) {
    NSMutableArray *parts = [NSMutableArray arrayWithCapacity:fields.count];
    for (id field in fields) {
        if ([field isKindOfClass:[NSNumber class]]) {
            [parts addObject:PICSVNumber(field)];
        } else {
            [parts addObject:PIEscapeCSV([field isKindOfClass:[NSString class]] ? field : @"")];
        }
    }
    return [parts componentsJoinedByString:@","];
}

// Builds the full document: generated title record, column header record, then one record per row (CRLF terminated).
static NSString *PIBuildCSV(NSString *titleRecord, NSArray *columns, NSArray *rows) {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"%@%@", titleRecord, kPIReportCRLF];
    [out appendFormat:@"%@%@", [columns componentsJoinedByString:@","], kPIReportCRLF];
    for (NSArray *row in rows) {
        [out appendFormat:@"%@%@", PICSVRecord(row), kPIReportCRLF];
    }
    return out;
}

// True when from and to are valid dates and from is not after to.
static BOOL PIDateRangeIsValid(NSString *from, NSString *to) {
    if (!from || !to || !PIDateIsValid(from) || !PIDateIsValid(to)) { return NO; }
    return [from compare:to options:NSLiteralSearch] != NSOrderedDescending;
}

// Policy statuses accepted as a filter.
static BOOL PIIsPolicyStatus(NSString *status) {
    NSArray *allowed = @[@"QUOTED", @"REFERRED", @"DECLINED", @"ACTIVE", @"CANCELLED", @"EXPIRED", @"RENEWED"];
    return [allowed containsObject:status];
}

@interface PIReportService ()
@property (nonatomic, strong) PIDatabase *db;
// Writes the REPORT_EXPORT audit row for one export.
- (BOOL)audit:(PIContext *)ctx report:(NSString *)name rows:(NSUInteger)rows error:(NSError **)error;
@end

@implementation PIReportService

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db {
    self = [super init];
    if (self) { _db = db; }
    return self;
}

// Escapes one CSV field: quotes fields holding , " CR or LF, doubles quotes, prefixes = + - @ (and tab/CR) with an apostrophe.
- (NSString *)csvEscapeField:(NSString *)value {
    return PIEscapeCSV(value);
}

// One-field CSV record with the title and UTC generation time (no actor; see the actor variant).
- (NSString *)generatedHeaderForReportTitle:(NSString *)title {
    return [self generatedHeaderForReportTitle:title actor:nil];
}

// One-field CSV record with the title, UTC generation time and the actor's username.
- (NSString *)generatedHeaderForReportTitle:(NSString *)title actor:(NSString *)actor {
    NSString *timestamp = PITimestampNowString();
    NSMutableString *text = [NSMutableString stringWithFormat:@"%@ Generated %@", title.length ? title : @"Report", timestamp];
    if (actor.length > 0) { [text appendFormat:@" by %@", actor]; }
    return PIEscapeCSV(text);
}

// Policy CSV (header row then one row per policy whose term starts in the range); status nil means all.
- (NSString *)policyReportCSVWithStatus:(NSString *)status fromDate:(NSString *)from toDate:(NSString *)to context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_POLICY_READ, error)) { return nil; }
    if (!PIRequirePermission(self.db, ctx, PI_PERM_REPORT, error)) { return nil; }
    if (!PIDateRangeIsValid(from, to)) { PISetError(error, PIErrorValidation, @"Report range must be valid dates, from not after to"); return nil; }
    BOOL filtered = status.length > 0;
    if (filtered && !PIIsPolicyStatus(status)) { PISetError(error, PIErrorValidation, @"Unknown policy status filter"); return nil; }
    NSString *sql = @"SELECT policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, producer_username FROM policies WHERE term_start >= ? AND term_start <= ?";
    NSMutableArray *params = [NSMutableArray arrayWithObjects:from, to, nil];
    if (filtered) {
        sql = [sql stringByAppendingString:@" AND status = ?"];
        [params addObject:status];
    }
    sql = [sql stringByAppendingString:@" ORDER BY policy_no"];
    NSArray *rows = [self.db query:sql params:params error:error];
    if (!rows) { return nil; }
    NSMutableArray *records = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSDictionary *r in rows) {
        [records addObject:@[r[@"policy_no"], r[@"customer_id"], r[@"property_id"], r[@"status"], r[@"term_start"], r[@"term_end"],
                             r[@"building_limit_cents"], r[@"contents_limit_cents"], r[@"liability_limit_cents"],
                             r[@"deductible_cents"], r[@"premium_cents"], r[@"producer_username"]]];
    }
    NSArray *columns = @[@"policy_no", @"customer_id", @"property_id", @"status", @"term_start", @"term_end",
                         @"building_limit_cents", @"contents_limit_cents", @"liability_limit_cents",
                         @"deductible_cents", @"premium_cents", @"producer_username"];
    NSString *csv = PIBuildCSV([self generatedHeaderForReportTitle:@"Policy report" actor:ctx.username], columns, records);
    if (![self audit:ctx report:@"POLICY_CSV" rows:rows.count error:error]) { return nil; }
    return csv;
}

// Claims CSV (header row then one row per claim reported in the range).
- (NSString *)claimsReportCSVFromDate:(NSString *)from toDate:(NSString *)to context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_CLAIM_READ, error)) { return nil; }
    if (!PIRequirePermission(self.db, ctx, PI_PERM_REPORT, error)) { return nil; }
    if (!PIDateRangeIsValid(from, to)) { PISetError(error, PIErrorValidation, @"Report range must be valid dates, from not after to"); return nil; }
    NSString *sql = @"SELECT claim_no, policy_id, loss_date, reported_date, cause_code, status, reserve_cents, paid_cents, COALESCE(assigned_to, '') AS assigned_to FROM claims WHERE reported_date >= ? AND reported_date <= ? ORDER BY claim_no";
    NSArray *rows = [self.db query:sql params:@[from, to] error:error];
    if (!rows) { return nil; }
    NSMutableArray *records = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSDictionary *r in rows) {
        [records addObject:@[r[@"claim_no"], r[@"policy_id"], r[@"loss_date"], r[@"reported_date"], r[@"cause_code"],
                             r[@"status"], r[@"reserve_cents"], r[@"paid_cents"], r[@"assigned_to"]]];
    }
    NSArray *columns = @[@"claim_no", @"policy_id", @"loss_date", @"reported_date", @"cause_code", @"status",
                         @"reserve_cents", @"paid_cents", @"assigned_to"];
    NSString *csv = PIBuildCSV([self generatedHeaderForReportTitle:@"Claims report" actor:ctx.username], columns, records);
    if (![self audit:ctx report:@"CLAIMS_CSV" rows:rows.count error:error]) { return nil; }
    return csv;
}

// Billing CSV of invoices issued on or before the date, with outstanding cents and days overdue as of that date.
- (NSString *)billingReportCSVAsOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_BILLING_READ, error)) { return nil; }
    if (!PIRequirePermission(self.db, ctx, PI_PERM_REPORT, error)) { return nil; }
    if (!date || !PIDateIsValid(date)) { PISetError(error, PIErrorValidation, @"Report date must be YYYY-MM-DD"); return nil; }
    NSString *sql = @"SELECT invoice_no, policy_id, amount_cents, paid_cents, due_date, status FROM invoices WHERE substr(created_at, 1, 10) <= ? ORDER BY invoice_no";
    NSArray *rows = [self.db query:sql params:@[date] error:error];
    if (!rows) { return nil; }
    NSMutableArray *records = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSDictionary *r in rows) {
        int64_t amount = [r[@"amount_cents"] longLongValue];
        int64_t paid = [r[@"paid_cents"] longLongValue];
        NSString *due = r[@"due_date"];
        NSString *status = r[@"status"];
        BOOL unsettled = ![status isEqualToString:@"PAID"] && ![status isEqualToString:@"VOID"];
        NSInteger daysOverdue = (unsettled && [due compare:date options:NSLiteralSearch] == NSOrderedAscending)
            ? (NSInteger)PIDateDaysBetween(due, date) : 0;
        int64_t outstanding = amount - paid;
        if (outstanding < 0) { outstanding = 0; }
        [records addObject:@[r[@"invoice_no"], r[@"policy_id"], r[@"amount_cents"], r[@"paid_cents"],
                             @(outstanding), due, status, @(daysOverdue)]];
    }
    NSArray *columns = @[@"invoice_no", @"policy_id", @"amount_cents", @"paid_cents", @"outstanding_cents",
                         @"due_date", @"status", @"days_overdue"];
    NSString *csv = PIBuildCSV([self generatedHeaderForReportTitle:@"Billing report" actor:ctx.username], columns, records);
    if (![self audit:ctx report:@"BILLING_CSV" rows:rows.count error:error]) { return nil; }
    return csv;
}

// Dashboard counts: active_policies, open_claims, overdue_invoices, open_referrals, outstanding_cents.
- (NSDictionary *)dashboardCountsContext:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_REPORT, error)) { return nil; }
    NSError *local = nil;
    int64_t active = [self.db scalarInt:@"SELECT COUNT(*) FROM policies WHERE status = 'ACTIVE'" params:@[] error:&local];
    if (local) { if (error) { *error = local; } return nil; }
    int64_t openClaims = [self.db scalarInt:@"SELECT COUNT(*) FROM claims WHERE status = 'OPEN'" params:@[] error:&local];
    if (local) { if (error) { *error = local; } return nil; }
    int64_t overdue = [self.db scalarInt:@"SELECT COUNT(*) FROM invoices WHERE status = 'OVERDUE'" params:@[] error:&local];
    if (local) { if (error) { *error = local; } return nil; }
    int64_t referrals = [self.db scalarInt:@"SELECT COUNT(*) FROM underwriting_referrals WHERE status = 'OPEN'" params:@[] error:&local];
    if (local) { if (error) { *error = local; } return nil; }
    int64_t outstanding = [self.db scalarInt:@"SELECT COALESCE(SUM(amount_cents - paid_cents), 0) FROM invoices WHERE status IN ('OPEN','PARTIAL','OVERDUE')" params:@[] error:&local];
    if (local) { if (error) { *error = local; } return nil; }
    return @{@"active_policies": @(active),
             @"open_claims": @(openClaims),
             @"overdue_invoices": @(overdue),
             @"open_referrals": @(referrals),
             @"outstanding_cents": @(outstanding)};
}

// Writes the REPORT_EXPORT audit row; the detail holds the row count only.
- (BOOL)audit:(PIContext *)ctx report:(NSString *)name rows:(NSUInteger)rows error:(NSError **)error {
    NSString *detail = [NSString stringWithFormat:@"report=%@ rows=%lu", name, (unsigned long)rows];
    return PIAuditWrite(self.db, ctx.username, @"REPORT_EXPORT", @"REPORT", name, @"SUCCESS", detail, error);
}

@end
