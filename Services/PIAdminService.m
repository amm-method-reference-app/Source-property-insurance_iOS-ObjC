#import "PIAdminService.h"
#import "PIDatabase.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIPermissions.h"
#import "PIAuditService.h"

static const NSInteger kPIAdminJobRunLimit = 200;

// Sets the out parameter when it is provided.
static void PISetError(NSError **error, PIErrorCode code, NSString *message) {
    if (error) { *error = PIMakeError(code, message); }
}

// True when the category is one of the lookup categories defined by the schema.
static BOOL PIIsLookupCategory(NSString *category) {
    return [category isEqualToString:@"CAUSE"] || [category isEqualToString:@"PAYMENT_METHOD"] || [category isEqualToString:@"CONSTRUCTION"];
}

// Main tables reported by the system summary; names are code constants only.
static NSArray *PISummaryTables(void) {
    return @[@"users", @"customers", @"properties", @"policies", @"claims", @"invoices", @"payments",
             @"documents", @"tasks", @"notifications", @"audit_log", @"job_runs"];
}

@interface PIAdminService ()
@property (nonatomic, strong) PIDatabase *db;
@end

@implementation PIAdminService

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db {
    self = [super init];
    if (self) { _db = db; }
    return self;
}

// Lists lookup rows for a known category (CAUSE, PAYMENT_METHOD, CONSTRUCTION); ADMIN only.
- (NSArray *)lookupsForCategory:(NSString *)category context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) { return nil; }
    if (!PIIsLookupCategory(category)) { PISetError(error, PIErrorValidation, @"Unknown lookup category"); return nil; }
    return [self.db query:@"SELECT category, code, label, active FROM lookups WHERE category = ? ORDER BY code" params:@[category] error:error];
}

// Activates or deactivates one lookup code; ADMIN only, audited.
- (BOOL)setLookupActive:(BOOL)active category:(NSString *)category code:(NSString *)code context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) { return NO; }
    if (!PIIsLookupCategory(category) || code.length == 0 || code.length > 40) {
        PISetError(error, PIErrorValidation, @"Lookup category or code is invalid");
        return NO;
    }
    NSError *local = nil;
    int64_t count = [self.db scalarInt:@"SELECT COUNT(*) FROM lookups WHERE category = ? AND code = ?" params:@[category, code] error:&local];
    if (local) { if (error) { *error = local; } return NO; }
    if (count < 1) { PISetError(error, PIErrorNotFound, @"Lookup code does not exist"); return NO; }
    NSString *entityId = [NSString stringWithFormat:@"%@/%@", category, code];
    NSString *detail = active ? @"active=1" : @"active=0";
    return [self.db runInTransaction:^BOOL(NSError **e) {
        NSArray *params = @[@(active ? 1 : 0), category, code];
        if (![self.db run:@"UPDATE lookups SET active = ? WHERE category = ? AND code = ?" params:params error:e]) { return NO; }
        return PIAuditWrite(self.db, ctx.username, @"LOOKUP_UPDATE", @"LOOKUP", entityId, @"SUCCESS", detail, e);
    } error:error];
}

// Lists the most recent batch job runs (newest first, bounded).
- (NSArray *)jobRunsContext:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_JOB_RUN, error)) { return nil; }
    // static-check: allow-sql-format LIMIT is a numeric code constant
    NSString *sql = [NSString stringWithFormat:@"SELECT id, job_name, started_at, finished_at, status, processed_count, message, triggered_by FROM job_runs ORDER BY id DESC LIMIT %ld", (long)kPIAdminJobRunLimit];
    return [self.db query:sql params:@[] error:error];
}

// Returns schema_version, row_counts per main table and database_file (basename only).
- (NSDictionary *)systemInfoContext:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) { return nil; }
    NSError *local = nil;
    int64_t version = [self.db scalarInt:@"SELECT MAX(version) FROM schema_version" params:@[] error:&local];
    if (local) { if (error) { *error = local; } return nil; }
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    for (NSString *table in PISummaryTables()) {
        // static-check: allow-sql-format table names come from the fixed summary-table list
        NSString *sql = [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@", table];
        int64_t n = [self.db scalarInt:sql params:@[] error:&local];
        if (local) { if (error) { *error = local; } return nil; }
        counts[table] = @(n);
    }
    // PRAGMA database_list returns the attached file path; only its last component is exposed.
    NSArray *dbRows = [self.db query:@"PRAGMA database_list" params:@[] error:&local];
    if (!dbRows) { if (error) { *error = local; } return nil; }
    NSString *file = @"";
    for (NSDictionary *row in dbRows) {
        if ([row[@"name"] isEqualToString:@"main"] && [row[@"file"] isKindOfClass:[NSString class]]) {
            file = [row[@"file"] lastPathComponent];
        }
    }
    return @{@"schema_version": @(version),
             @"row_counts": counts,
             @"database_file": file};
}

@end
