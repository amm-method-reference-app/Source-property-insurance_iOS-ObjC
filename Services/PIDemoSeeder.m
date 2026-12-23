#import "PIDemoSeeder.h"
#import "PIDatabase.h"
#import "PIError.h"
#import "PIDates.h"

NSString *const PIDemoDatabaseLabelKey = @"DATABASE_LABEL";
NSString *const PIDemoDatabaseLabelValue = @"PROPERTY_INSURANCE_DEMO_SYNTHETIC";
NSString *const PIDemoResetPhrase = @"RESET DEMO DATA";

static const unsigned long long kPIMaxSeedFileBytes = 20ULL * 1024ULL * 1024ULL;

// Sets the out parameter when it is provided.
static void PISetError(NSError **error, PIErrorCode code, NSString *message) {
    if (error) { *error = PIMakeError(code, message); }
}

// Tables cleared by a reset, children before parents so foreign keys never block a delete.
// Reference data (schema_version, app_config, lookups, correspondence_templates) is kept.
static NSArray *PIResetOrder(void) {
    return @[@"claim_fraud_flags", @"claim_activities", @"claim_reserve_history", @"claim_payments", @"claim_recoveries",
             @"claims", @"payments", @"invoices", @"refunds", @"payment_plans", @"commissions", @"cessions", @"treaties",
             @"policy_endorsements", @"underwriting_referrals", @"documents", @"correspondence", @"tasks", @"notifications",
             @"policies", @"properties", @"customers", @"moratoriums", @"job_runs", @"audit_log", @"users"];
}

// True when app_config holds the synthetic demo label row.
static BOOL PIHasDemoLabel(PIDatabase *db, NSError **error) {
    NSError *local = nil;
    int64_t n = [db scalarInt:@"SELECT COUNT(*) FROM app_config WHERE config_key = ? AND config_value = ?"
                       params:@[PIDemoDatabaseLabelKey, PIDemoDatabaseLabelValue] error:&local];
    if (local) { if (error) { *error = local; } return NO; }
    if (n < 1) {
        PISetError(error, PIErrorValidation, @"Database is not labelled as the synthetic demo database");
        return NO;
    }
    return YES;
}

@implementation PIDemoSeeder

// Inserts the DATABASE_LABEL row (idempotent); called by the app when it creates a brand-new demo database, never for real data.
+ (BOOL)markAsDemoDatabase:(PIDatabase *)db error:(NSError **)error {
    if (!db || ![db isOpen]) { PISetError(error, PIErrorDatabase, @"Database is not open"); return NO; }
    NSError *local = nil;
    int64_t existing = [db scalarInt:@"SELECT COUNT(*) FROM app_config WHERE config_key = ?" params:@[PIDemoDatabaseLabelKey] error:&local];
    if (local) { if (error) { *error = local; } return NO; }
    if (existing > 0) { return PIHasDemoLabel(db, error); }
    // A database that already holds customers, users or policies is never relabelled as demo data.
    for (NSString *table in @[@"customers", @"users", @"policies"]) {
        BOOL empty = [db tableIsEmpty:table error:&local];
        if (local) { if (error) { *error = local; } return NO; }
        if (!empty) { PISetError(error, PIErrorConflict, @"Only an empty database can be labelled as the demo database"); return NO; }
    }
    return [db run:@"INSERT INTO app_config (config_key, config_value, updated_at) VALUES (?, ?, ?)"
            params:@[PIDemoDatabaseLabelKey, PIDemoDatabaseLabelValue, PITimestampNowString()] error:error];
}

// Runs the seed SQL file only when customers, users and policies are all empty and the demo label row is present.
+ (BOOL)seedIfEmptyDatabase:(PIDatabase *)db seedSQLPath:(NSString *)path error:(NSError **)error {
    if (!db || ![db isOpen]) { PISetError(error, PIErrorDatabase, @"Database is not open"); return NO; }
    if (!PIHasDemoLabel(db, error)) { return NO; }
    for (NSString *table in @[@"customers", @"users", @"policies"]) {
        NSError *local = nil;
        BOOL empty = [db tableIsEmpty:table error:&local];
        if (local) { if (error) { *error = local; } return NO; }
        if (!empty) {
            PISetError(error, PIErrorConflict, @"Demo data can only be loaded into an empty database");
            return NO;
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (path.length == 0 || ![fm fileExistsAtPath:path isDirectory:&isDir] || isDir) {
        PISetError(error, PIErrorNotFound, @"Seed file not found");
        return NO;
    }
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if ([attrs fileSize] == 0 || [attrs fileSize] > kPIMaxSeedFileBytes) {
        PISetError(error, PIErrorValidation, @"Seed file size is not acceptable");
        return NO;
    }
    NSError *readError = nil;
    NSString *sql = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&readError];
    if (!sql) { PISetError(error, PIErrorValidation, @"Seed file is not UTF-8 text"); return NO; }
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        return [db executeScript:sql error:e];
    } error:error];
    if (ok) { NSLog(@"PIDemoSeeder: demo seed applied"); }
    return ok;
}

// Deletes all operational data in FK-safe order inside one transaction; needs the exact phrase and the demo label row.
+ (BOOL)resetDemoDatabase:(PIDatabase *)db confirmationPhrase:(NSString *)phrase error:(NSError **)error {
    if (!phrase || ![phrase isEqualToString:PIDemoResetPhrase]) {
        PISetError(error, PIErrorValidation, @"Confirmation phrase does not match");
        return NO;
    }
    if (!db || ![db isOpen]) { PISetError(error, PIErrorDatabase, @"Database is not open"); return NO; }
    if (!PIHasDemoLabel(db, error)) { return NO; }
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        for (NSString *table in PIResetOrder()) {
            // static-check: allow-sql-format table names come from the fixed reset-order list
            NSString *sql = [NSString stringWithFormat:@"DELETE FROM %@", table];
            if (![db run:sql params:@[] error:e]) { return NO; }
        }
        return YES;
    } error:error];
    if (ok) { NSLog(@"PIDemoSeeder: demo data reset"); }
    return ok;
}

@end
