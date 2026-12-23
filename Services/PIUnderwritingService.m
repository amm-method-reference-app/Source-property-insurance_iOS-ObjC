#import "PIUnderwritingService.h"
#import "PIPolicyService.h"
#import "PIDatabase.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIDates.h"
#import "PIPermissions.h"
#import "PIAuditService.h"

static const NSInteger PIUnderwritingListLimit = 200;

// Sets *error (when non-nil) to a PIError with the given code and safe message.
static void PIFail(NSError **error, PIErrorCode code, NSString *message) {
    if (error) *error = PIMakeError(code, message);
}

// Permission gate: nil context is an authentication failure, otherwise PIRequirePermission.
static BOOL PICheck(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error) {
    return PIRequirePermission(db, ctx, permission, error);
}

// Trimmed text from a value; nil unless it is a string of 1...max characters after trimming.
static NSString *PIBoundedText(id raw, NSInteger max) {
    if (![raw isKindOfClass:[NSString class]]) return nil;
    NSString *text = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0 || (NSInteger)text.length > max) return nil;
    return text;
}

// YES when the code is one of the five territory codes from the schema CHECK.
static BOOL PIIsTerritory(NSString *code) {
    return [@[@"T1", @"T2", @"T3", @"T4", @"T5"] containsObject:code];
}

// Shared moratorium check; a SQL error is reported through error and returns NO.
BOOL PIUnderwritingTerritoryBlocked(PIDatabase *db, NSString *territory, NSString *date, BOOL *blocked, NSError **error) {
    NSError *inner = nil;
    int64_t count = [db scalarInt:@"SELECT COUNT(*) FROM moratoriums WHERE territory = ? AND active = 1 AND start_date <= ? AND end_date >= ?"
                           params:@[territory, date, date] error:&inner];
    if (inner != nil) {
        if (error) *error = inner;
        return NO;
    }
    *blocked = count > 0;
    return YES;
}

@implementation PIUnderwritingService {
    PIDatabase *_db;
}

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db {
    self = [super init];
    if (self) {
        _db = db;
    }
    return self;
}

// Lists OPEN referrals with their policy numbers, oldest first.
- (NSArray *)openReferralsContext:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_UNDERWRITE, error)) return nil;
    return [_db query:@"SELECT r.id, r.policy_id, p.policy_no, p.producer_username, r.reason, r.status, r.created_at FROM underwriting_referrals r JOIN policies p ON p.id = r.policy_id WHERE r.status = 'OPEN' ORDER BY r.id LIMIT ?"
               params:@[@(PIUnderwritingListLimit)] error:error];
}

// Decides an OPEN referral on a REFERRED policy; the producer is refused (and a DENIED audit row written after rollback).
- (BOOL)decideReferralId:(int64_t)referralId approve:(BOOL)approve note:(NSString *)note context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_UNDERWRITE, error)) return NO;
    NSString *decisionNote = nil;
    if (note != nil) {
        decisionNote = PIBoundedText(note, 500);
        if (decisionNote == nil) {
            PIFail(error, PIErrorValidation, @"The decision note must be 1 to 500 characters, or omitted.");
            return NO;
        }
    }
    PIDatabase *db = _db;
    __block BOOL producerConflict = NO;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSArray *referrals = [db query:@"SELECT id, policy_id, status FROM underwriting_referrals WHERE id = ?" params:@[@(referralId)] error:&inner];
        if (referrals == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (referrals.count == 0) {
            PIFail(e, PIErrorNotFound, @"Referral not found.");
            return NO;
        }
        NSDictionary *referral = referrals[0];
        if (![referral[@"status"] isEqualToString:@"OPEN"]) {
            PIFail(e, PIErrorInvalidTransition, @"This referral has already been decided.");
            return NO;
        }
        NSArray *policies = [db query:@"SELECT id, status, producer_username, version FROM policies WHERE id = ?"
                               params:@[referral[@"policy_id"]] error:&inner];
        if (policies == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (policies.count == 0) {
            PIFail(e, PIErrorNotFound, @"Policy not found.");
            return NO;
        }
        NSDictionary *policy = policies[0];
        if (![policy[@"status"] isEqualToString:@"REFERRED"]) {
            PIFail(e, PIErrorInvalidTransition, @"The policy is not awaiting underwriting.");
            return NO;
        }
        if ([policy[@"producer_username"] isEqualToString:ctx.username]) {
            producerConflict = YES;
            PIFail(e, PIErrorPermissionDenied, @"The producer of a policy cannot decide its referral.");
            return NO;
        }
        NSString *now = PITimestampNowString();
        NSString *referralStatus = approve ? @"APPROVED" : @"DECLINED";
        NSString *policyStatus = approve ? @"QUOTED" : @"DECLINED";
        if (![db run:@"UPDATE underwriting_referrals SET status = ?, decided_by = ?, decided_at = ?, decision_note = ? WHERE id = ? AND status = 'OPEN'"
              params:@[referralStatus, ctx.username, now, decisionNote ?: [NSNull null], @(referralId)] error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        if (!PIPolicyUpdateVersioned(db, [referral[@"policy_id"] longLongValue], [policy[@"version"] longLongValue],
                                     @{@"status": policyStatus}, e)) {
            return NO;
        }
        return PIAuditWrite(db, ctx.username, approve ? @"REFERRAL_APPROVE" : @"REFERRAL_DECLINE", @"POLICY",
                            [NSString stringWithFormat:@"%@", policy[@"id"]], @"SUCCESS",
                            [NSString stringWithFormat:@"referral %lld %@", (long long)referralId, referralStatus], e);
    } error:error];
    if (!ok && producerConflict) {
        // Best-effort denial record, written after the rollback so it survives.
        PIAuditWrite(db, ctx.username, @"REFERRAL_DECIDE", @"REFERRAL", [NSString stringWithFormat:@"%lld", (long long)referralId],
                     @"DENIED", @"producer attempted to decide own referral", nil);
    }
    return ok;
}

// Adds an active moratorium after validating the territory code, date range and reason.
- (NSDictionary *)addMoratoriumTerritory:(NSString *)territory start:(NSString *)start end:(NSString *)end reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_UNDERWRITE, error)) return nil;
    NSString *code = [territory isKindOfClass:[NSString class]] ? territory : @"";
    if (!PIIsTerritory(code)) {
        PIFail(error, PIErrorValidation, @"Territory must be T1 to T5.");
        return nil;
    }
    if (!PIDateIsValid(start) || !PIDateIsValid(end)) {
        PIFail(error, PIErrorValidation, @"Start and end must be valid dates (YYYY-MM-DD).");
        return nil;
    }
    if ([end compare:start] == NSOrderedAscending) {
        PIFail(error, PIErrorValidation, @"The end date cannot be before the start date.");
        return nil;
    }
    NSString *text = PIBoundedText(reason, 200);
    if (text == nil) {
        PIFail(error, PIErrorValidation, @"Reason is required (up to 200 characters).");
        return nil;
    }
    PIDatabase *db = _db;
    __block int64_t newId = 0;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        if (![db run:@"INSERT INTO moratoriums (territory, start_date, end_date, reason, active) VALUES (?, ?, ?, ?, 1)"
              params:@[code, start, end, text] error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        newId = [db lastInsertRowId];
        return PIAuditWrite(db, ctx.username, @"MORATORIUM_ADD", @"MORATORIUM", [NSString stringWithFormat:@"%lld", (long long)newId], @"SUCCESS",
                            [NSString stringWithFormat:@"%@ %@ to %@", code, start, end], e);
    } error:error];
    if (!ok) return nil;
    NSArray *rows = [db query:@"SELECT id, territory, start_date, end_date, reason, active FROM moratoriums WHERE id = ?" params:@[@(newId)] error:error];
    return rows.count > 0 ? rows[0] : nil;
}

// Lists all moratoriums, newest first.
- (NSArray *)moratoriumsContext:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_UNDERWRITE, error)) return nil;
    return [_db query:@"SELECT id, territory, start_date, end_date, reason, active FROM moratoriums ORDER BY id DESC LIMIT ?"
               params:@[@(PIUnderwritingListLimit)] error:error];
}

// Moratorium lookup for one territory and date.
- (BOOL)territoryIsUnderMoratorium:(NSString *)territory onDate:(NSString *)date context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_UNDERWRITE, error)) return NO;
    if (!PIIsTerritory(territory) || !PIDateIsValid(date)) {
        PIFail(error, PIErrorValidation, @"Territory must be T1 to T5 and the date valid (YYYY-MM-DD).");
        return NO;
    }
    BOOL blocked = NO;
    if (!PIUnderwritingTerritoryBlocked(_db, territory, date, &blocked, error)) return NO;
    return blocked;
}

@end
