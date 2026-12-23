#import "PIJobService.h"
#import "PIDatabase.h"
#import "PIConfig.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIPermissions.h"
#import "PIAuditService.h"
#import "PIDates.h"
#import "PIPolicyService.h"

static const NSInteger kPIRenewalWindowDays = 60;
static const NSInteger kPIFraudEarlyLossDays = 30;
static const NSInteger kPIFraudLateReportDays = 30;
static const NSInteger kPIFraudFrequencyDays = 365;
static const NSInteger kPIFraudFrequencyCount = 3;
static const NSInteger kPIFraudReviewScore = 60;
static const NSInteger kPIReserveMinAgeDays = 3;

// Sets the out parameter when it is provided.
static void PISetError(NSError **error, PIErrorCode code, NSString *message) {
    if (error) { *error = PIMakeError(code, message); }
}

// Builds the stored summary text; it always starts with as_of=YYYY-MM-DD so idempotency can find it.
static NSString *PIJobMessage(NSString *asOf, NSInteger processed, NSString *detail) {
    return [NSString stringWithFormat:@"as_of=%@; processed=%ld; %@", asOf, (long)processed, detail];
}

// Safe text for a FAILED job row: database errors are replaced by a generic phrase so no SQL text is stored.
static NSString *PISafeFailureText(NSError *error) {
    if (!error || error.code == PIErrorDatabase) { return @"database error"; }
    NSString *text = error.localizedDescription ?: @"job failed";
    return text.length > 200 ? [text substringToIndex:200] : text;
}

@interface PIJobService ()
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, strong) PIConfig *config;
@property (nonatomic, strong) PIPolicyService *policies;
- (BOOL)runRenewalAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error;
- (BOOL)runExpirationAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error;
- (BOOL)runFraudAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error;
- (BOOL)runPaymentAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error;
- (BOOL)runReserveAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error;
@end

@implementation PIJobService

// Designated initializer; config is kept for policy rules that depend on settings.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config {
    self = [super init];
    if (self) {
        _db = db;
        _config = config;
        _policies = [[PIPolicyService alloc] initWithDatabase:db config:config];
    }
    return self;
}

// Returns the five job names in run order.
- (NSArray *)jobNames {
    return @[@"RENEWAL", @"EXPIRATION", @"FRAUD", @"PAYMENT", @"RESERVE"];
}

// Runs one named job as of a date once per date; a repeat returns the stored SUCCESS summary. Returns status, processed_count, message, as_of.
- (NSDictionary *)runJobNamed:(NSString *)name asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_JOB_RUN, error)) { return nil; }
    if (!name || ![[self jobNames] containsObject:name]) { PISetError(error, PIErrorValidation, @"Unknown job name"); return nil; }
    if (!date || !PIDateIsValid(date)) { PISetError(error, PIErrorValidation, @"Job date must be YYYY-MM-DD"); return nil; }

    // Idempotency: a SUCCESS row for the same job and as_of means there is nothing left to do.
    NSString *pattern = [NSString stringWithFormat:@"as_of=%@;%%", date];
    NSError *lookupError = nil;
    NSArray *existing = [self.db query:@"SELECT processed_count, message FROM job_runs WHERE job_name = ? AND status = 'SUCCESS' AND message LIKE ? ORDER BY id LIMIT 1"
                                params:@[name, pattern] error:&lookupError];
    if (!existing) { if (error) { *error = lookupError; } return nil; }
    if (existing.count > 0) {
        return @{@"status": @"SUCCESS",
                 @"processed_count": existing[0][@"processed_count"] ?: @0,
                 @"message": existing[0][@"message"] ?: @"",
                 @"as_of": date};
    }

    NSString *startedAt = PITimestampNowString();
    __block NSInteger processed = 0;
    __block NSString *detail = @"";
    __block NSString *summary = @"";
    NSError *workError = nil;
    BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
        BOOL done = NO;
        NSInteger count = 0;
        NSString *text = @"";
        if ([name isEqualToString:@"RENEWAL"]) {
            done = [self runRenewalAsOf:date context:ctx processed:&count detail:&text error:e];
        } else if ([name isEqualToString:@"EXPIRATION"]) {
            done = [self runExpirationAsOf:date context:ctx processed:&count detail:&text error:e];
        } else if ([name isEqualToString:@"FRAUD"]) {
            done = [self runFraudAsOf:date context:ctx processed:&count detail:&text error:e];
        } else if ([name isEqualToString:@"PAYMENT"]) {
            done = [self runPaymentAsOf:date context:ctx processed:&count detail:&text error:e];
        } else {
            done = [self runReserveAsOf:date context:ctx processed:&count detail:&text error:e];
        }
        if (!done) { return NO; }
        processed = count;
        detail = text;
        summary = PIJobMessage(date, processed, detail);
        NSString *insert = @"INSERT INTO job_runs (job_name, started_at, finished_at, status, processed_count, message, triggered_by) VALUES (?, ?, ?, 'SUCCESS', ?, ?, ?)";
        if (![self.db run:insert params:@[name, startedAt, PITimestampNowString(), @((long long)processed), summary, ctx.username] error:e]) { return NO; }
        NSString *entityId = [NSString stringWithFormat:@"%@@%@", name, date];
        return PIAuditWrite(self.db, ctx.username, @"JOB_RUN", @"JOB", entityId, @"SUCCESS", summary, e);
    } error:&workError];

    if (!ok) {
        // The work was rolled back; the FAILED row and its audit entry are written afterwards, outside that transaction.
        NSString *failText = PISafeFailureText(workError);
        NSString *failMessage = PIJobMessage(date, 0, [NSString stringWithFormat:@"error=%@", failText]);
        NSError *recordError = nil;
        [self.db runInTransaction:^BOOL(NSError **e) {
            NSString *insert = @"INSERT INTO job_runs (job_name, started_at, finished_at, status, processed_count, message, triggered_by) VALUES (?, ?, ?, 'FAILED', 0, ?, ?)";
            if (![self.db run:insert params:@[name, startedAt, PITimestampNowString(), failMessage, ctx.username] error:e]) { return NO; }
            NSString *entityId = [NSString stringWithFormat:@"%@@%@", name, date];
            return PIAuditWrite(self.db, ctx.username, @"JOB_RUN", @"JOB", entityId, @"FAILURE", failMessage, e);
        } error:&recordError];
        if (error) { *error = workError ?: PIMakeError(PIErrorInternal, @"Job failed"); }
        return nil;
    }
    return @{@"status": @"SUCCESS",
             @"processed_count": @((long long)processed),
             @"message": summary,
             @"as_of": date};
}

// RENEWAL: creates a renewal quote for each ACTIVE policy ending within 60 days that has no renewal yet.
- (BOOL)runRenewalAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error {
    NSString *limit = PIDateAddDays(asOf, kPIRenewalWindowDays);
    NSString *sql = @"SELECT p.id FROM policies p WHERE p.status = 'ACTIVE' AND p.term_end >= ? AND p.term_end <= ? AND NOT EXISTS (SELECT 1 FROM policies r WHERE r.renewed_from_id = p.id) ORDER BY p.id";
    NSArray *rows = [self.db query:sql params:@[asOf, limit] error:error];
    if (!rows) { return NO; }
    NSInteger created = 0;
    for (NSDictionary *row in rows) {
        NSDictionary *renewal = [self.policies createRenewalForJobPolicyId:[row[@"id"] longLongValue] asOf:asOf context:ctx error:error];
        if (!renewal) { return NO; }
        created++;
    }
    *processed = created;
    *detail = [NSString stringWithFormat:@"renewals created; candidates=%lu", (unsigned long)rows.count];
    return YES;
}

// EXPIRATION: ACTIVE policies past term_end become RENEWED when a renewal exists, otherwise EXPIRED.
- (BOOL)runExpirationAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error {
    NSArray *rows = [self.db query:@"SELECT p.id, CASE WHEN EXISTS (SELECT 1 FROM policies r WHERE r.renewed_from_id = p.id) THEN 'RENEWED' ELSE 'EXPIRED' END AS next_status FROM policies p WHERE p.status = 'ACTIVE' AND p.term_end < ? ORDER BY p.id"
                            params:@[asOf] error:error];
    if (!rows) { return NO; }
    NSString *now = PITimestampNowString();
    NSInteger renewed = 0;
    for (NSDictionary *row in rows) {
        NSString *next = row[@"next_status"];
        if ([next isEqualToString:@"RENEWED"]) { renewed++; }
        NSString *sql = @"UPDATE policies SET status = ?, updated_at = ?, version = version + 1 WHERE id = ? AND status = 'ACTIVE'";
        if (![self.db run:sql params:@[next, now, row[@"id"]] error:error]) { return NO; }
    }
    *processed = (NSInteger)rows.count;
    *detail = [NSString stringWithFormat:@"policies closed; renewed=%ld expired=%ld", (long)renewed, (long)(rows.count - renewed)];
    return YES;
}

// FRAUD: scores OPEN claims with three rules and moves claims scoring 60 or more to FRAUD_REVIEW.
- (BOOL)runFraudAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error {
    NSString *sql = @"SELECT c.id, c.customer_id, c.loss_date, c.reported_date, c.fraud_score, p.term_start FROM claims c JOIN policies p ON p.id = c.policy_id WHERE c.status = 'OPEN' ORDER BY c.id";
    NSArray *claims = [self.db query:sql params:@[] error:error];
    if (!claims) { return NO; }
    NSString *now = PITimestampNowString();
    NSString *windowStart = PIDateAddDays(asOf, -kPIFraudFrequencyDays);
    NSInteger flagged = 0;
    for (NSDictionary *claim in claims) {
        NSNumber *claimId = claim[@"id"];
        NSString *loss = claim[@"loss_date"];
        NSString *reported = claim[@"reported_date"];
        NSString *termStart = claim[@"term_start"];
        NSMutableArray *rules = [NSMutableArray array];
        NSInteger score = 0;
        if ([loss compare:PIDateAddDays(termStart, kPIFraudEarlyLossDays) options:NSLiteralSearch] != NSOrderedDescending) {
            score += 40;
            [rules addObject:@[@"EARLY_LOSS", @"Loss within 30 days of term start"]];
        }
        if ([reported compare:PIDateAddDays(loss, kPIFraudLateReportDays) options:NSLiteralSearch] == NSOrderedDescending) {
            score += 30;
            [rules addObject:@[@"LATE_REPORT", @"Reported more than 30 days after the loss"]];
        }
        NSError *countError = nil;
        int64_t recent = [self.db scalarInt:@"SELECT COUNT(*) FROM claims WHERE customer_id = ? AND loss_date > ? AND loss_date <= ?"
                                     params:@[claim[@"customer_id"], windowStart, asOf] error:&countError];
        if (countError) { if (error) { *error = countError; } return NO; }
        if (recent >= kPIFraudFrequencyCount) {
            score += 30;
            [rules addObject:@[@"FREQUENCY", @"Three or more claims by the customer within 365 days"]];
        }
        for (NSArray *rule in rules) {
            NSString *insert = @"INSERT OR IGNORE INTO claim_fraud_flags (claim_id, rule_code, detail, created_at) VALUES (?, ?, ?, ?)";
            if (![self.db run:insert params:@[claimId, rule[0], rule[1], now] error:error]) { return NO; }
        }
        BOOL review = score >= kPIFraudReviewScore;
        if (review) {
            NSString *update = @"UPDATE claims SET fraud_score = ?, status = 'FRAUD_REVIEW', updated_at = ?, version = version + 1 WHERE id = ? AND status = 'OPEN'";
            if (![self.db run:update params:@[@((long long)score), now, claimId] error:error]) { return NO; }
            NSString *note = [NSString stringWithFormat:@"Fraud screening score %ld; claim moved to FRAUD_REVIEW", (long)score];
            NSString *activity = @"INSERT INTO claim_activities (claim_id, activity_type, note, actor, created_at) VALUES (?, 'FRAUD', ?, ?, ?)";
            if (![self.db run:activity params:@[claimId, note, ctx.username, now] error:error]) { return NO; }
            flagged++;
        } else if (score != [claim[@"fraud_score"] integerValue]) {
            if (![self.db run:@"UPDATE claims SET fraud_score = ?, updated_at = ? WHERE id = ?" params:@[@((long long)score), now, claimId] error:error]) { return NO; }
        }
    }
    *processed = flagged;
    *detail = [NSString stringWithFormat:@"claims moved to FRAUD_REVIEW; evaluated=%lu", (unsigned long)claims.count];
    return YES;
}

// PAYMENT: OPEN or PARTIAL invoices past due become OVERDUE and every active BILLING user is notified.
- (BOOL)runPaymentAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error {
    NSString *where = @"status IN ('OPEN','PARTIAL') AND due_date < ?";
    NSError *countError = nil;
    // static-check: allow-sql-format WHERE text is a code constant, the date is bound
    int64_t count = [self.db scalarInt:[@"SELECT COUNT(*) FROM invoices WHERE " stringByAppendingString:where] params:@[asOf] error:&countError];
    if (countError) { if (error) { *error = countError; } return NO; }
    if (count > 0) {
        // static-check: allow-sql-format WHERE text is a code constant, the date is bound
        if (![self.db run:[@"UPDATE invoices SET status = 'OVERDUE' WHERE " stringByAppendingString:where] params:@[asOf] error:error]) { return NO; }
        NSArray *users = [self.db query:@"SELECT username FROM users WHERE role = 'BILLING' AND active = 1 ORDER BY username" params:@[] error:error];
        if (!users) { return NO; }
        NSString *message = [NSString stringWithFormat:@"%lld invoice(s) became overdue as of %@", (long long)count, asOf];
        NSString *now = PITimestampNowString();
        for (NSDictionary *user in users) {
            NSString *insert = @"INSERT INTO notifications (username, message, read_flag, created_at) VALUES (?, ?, 0, ?)";
            if (![self.db run:insert params:@[user[@"username"], message, now] error:error]) { return NO; }
        }
    }
    *processed = (NSInteger)count;
    *detail = @"invoices marked OVERDUE";
    return YES;
}

// RESERVE: creates one OPEN task per OPEN claim with no reserve that is at least 3 days old.
- (BOOL)runReserveAsOf:(NSString *)asOf context:(PIContext *)ctx processed:(NSInteger *)processed detail:(NSString **)detail error:(NSError **)error {
    NSString *cutoff = PIDateAddDays(asOf, -kPIReserveMinAgeDays);
    NSArray *claims = [self.db query:@"SELECT id, claim_no, assigned_to FROM claims WHERE status = 'OPEN' AND reserve_cents = 0 AND substr(created_at, 1, 10) <= ? ORDER BY id"
                              params:@[cutoff] error:error];
    if (!claims) { return NO; }
    NSArray *supervisors = [self.db query:@"SELECT username FROM users WHERE role = 'SUPERVISOR' AND active = 1 ORDER BY username LIMIT 1" params:@[] error:error];
    if (!supervisors) { return NO; }
    NSString *fallback = supervisors.count > 0 ? supervisors[0][@"username"] : nil;
    NSString *now = PITimestampNowString();
    NSInteger created = 0;
    for (NSDictionary *claim in claims) {
        NSString *assignee = [claim[@"assigned_to"] isKindOfClass:[NSString class]] ? claim[@"assigned_to"] : fallback;
        if (assignee.length == 0) { continue; }
        NSString *title = [NSString stringWithFormat:@"Set reserve on %@", claim[@"claim_no"]];
        NSError *dupError = nil;
        int64_t dup = [self.db scalarInt:@"SELECT COUNT(*) FROM tasks WHERE title = ? AND owner_type = 'CLAIM' AND owner_id = ? AND status = 'OPEN'"
                                  params:@[title, claim[@"id"]] error:&dupError];
        if (dupError) { if (error) { *error = dupError; } return NO; }
        if (dup > 0) { continue; }
        NSString *insert = @"INSERT INTO tasks (title, assigned_to, due_date, status, owner_type, owner_id, created_by, created_at) VALUES (?, ?, ?, 'OPEN', 'CLAIM', ?, ?, ?)";
        if (![self.db run:insert params:@[title, assignee, asOf, claim[@"id"], ctx.username, now] error:error]) { return NO; }
        created++;
    }
    *processed = created;
    *detail = @"reserve tasks created";
    return YES;
}

@end
