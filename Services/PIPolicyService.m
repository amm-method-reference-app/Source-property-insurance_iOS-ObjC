#import "PIPolicyService.h"
#import "PIDatabase.h"
#import "PIConfig.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIMoney.h"
#import "PIDates.h"
#import "PIPermissions.h"
#import "PIAuditService.h"
#import "PIRatingEngine.h"
#import "PIUnderwritingService.h"

static NSString *const PIPolicyColumns = @"id, policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, referral_reason, cancelled_at, cancel_reason, renewed_from_id, producer_username, created_by, created_at, updated_at, version";
static const NSInteger PIPolicyDefaultLimit = 200;
static const int64_t PIPolicyDefaultMaxBuildingCents = 1000000000;
static const NSInteger PIRenewalWindowDays = 60;
static const NSInteger PIReinstateWindowDays = 30;
static const NSInteger PIInvoiceDueDays = 30;
static const NSInteger PICommissionBps = 1000;

// Sets *error (when non-nil) to a PIError with the given code and safe message.
static void PIFail(NSError **error, PIErrorCode code, NSString *message) {
    if (error) *error = PIMakeError(code, message);
}

// Permission gate used by every public method: nil context is an authentication failure, otherwise PIRequirePermission.
static BOOL PICheck(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error) {
    return PIRequirePermission(db, ctx, permission, error);
}

// Entity id as text for audit rows.
static NSString *PIIdText(int64_t value) {
    return [NSString stringWithFormat:@"%lld", (long long)value];
}

// NSNull stand-in for an optional nil value in a parameter list.
static id PINullable(id value) {
    return value ?: [NSNull null];
}

// Trimmed required text no longer than max characters; nil with a validation error otherwise.
static NSString *PIPolicyText(NSDictionary *fields, NSString *key, NSInteger max, NSError **error) {
    id raw = fields[key];
    NSString *text = [raw isKindOfClass:[NSString class]] ? [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
    if (text.length == 0 || (NSInteger)text.length > max) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ is required (up to %ld characters).", key, (long)max]);
        return nil;
    }
    return text;
}

// Money field in cents from NSNumber (whole cents) or PIMoneyParseString text; zero allowed only when allowZero.
static BOOL PIMoneyField(NSDictionary *fields, NSString *key, BOOL allowZero, int64_t *out, NSError **error) {
    id raw = fields[key];
    BOOL ok = NO;
    int64_t cents = 0;
    if ([raw isKindOfClass:[NSNumber class]]) {
        cents = [(NSNumber *)raw longLongValue];
        ok = (double)cents == [(NSNumber *)raw doubleValue];
    } else if ([raw isKindOfClass:[NSString class]]) {
        cents = PIMoneyParseString((NSString *)raw, &ok);
    }
    BOOL inRange = allowZero ? cents >= 0 : cents > 0;
    if (!ok || !inRange) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ must be a money amount %@.", key, allowZero ? @"of zero or more" : @"greater than zero"]);
        return NO;
    }
    *out = cents;
    return YES;
}

// Loads one policy row without a permission check (callers have already checked).
static NSDictionary *PIPolicyFetch(PIDatabase *db, int64_t policyId, NSError **error) {
    // static-check: allow-sql-format column list is a code constant
    NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM policies WHERE id = ?", PIPolicyColumns];
    NSArray *rows = [db query:sql params:@[@(policyId)] error:error];
    if (rows == nil) return nil;
    if (rows.count == 0) {
        PIFail(error, PIErrorNotFound, @"Policy not found.");
        return nil;
    }
    return rows[0];
}

// Property factors needed for rating, joined with the owning customer's status.
static NSDictionary *PIPropertyForRating(PIDatabase *db, int64_t propertyId, NSError **error) {
    NSArray *rows = [db query:@"SELECT p.id, p.customer_id, p.construction, p.year_built, p.protection_class, p.territory, p.flood_zone, c.status AS customer_status FROM properties p JOIN customers c ON c.id = p.customer_id WHERE p.id = ?"
                       params:@[@(propertyId)] error:error];
    if (rows == nil) return nil;
    if (rows.count == 0) {
        PIFail(error, PIErrorNotFound, @"Property not found.");
        return nil;
    }
    return rows[0];
}

// Rates a property with the given limits using the binding rating basis.
static PIRatingResult PIRateProperty(NSDictionary *prop, int64_t building, int64_t contents, int64_t liability, int64_t deductible) {
    return [PIRatingEngine rateBuildingCents:building contentsCents:contents liabilityCents:liability
                                construction:prop[@"construction"]
                            protectionClass:[prop[@"protection_class"] integerValue]
                                   yearBuilt:[prop[@"year_built"] integerValue]
                                   territory:prop[@"territory"]
                                   floodZone:prop[@"flood_zone"]
                             deductibleCents:deductible];
}

// Versioned update: writes the changed columns only when version matches, then bumps version and updated_at.
BOOL PIPolicyUpdateVersioned(PIDatabase *db, int64_t policyId, int64_t expectedVersion, NSDictionary *changes, NSError **error) {
    // Callers run inside runInTransaction (BEGIN IMMEDIATE), so this read-then-write is not raced.
    NSError *inner = nil;
    int64_t current = [db scalarInt:@"SELECT version FROM policies WHERE id = ?" params:@[@(policyId)] error:&inner];
    if (inner != nil) {
        if (error) *error = inner;
        return NO;
    }
    if (current != expectedVersion) {
        PIFail(error, PIErrorConflict, @"The policy was changed by another user. Reload and try again.");
        return NO;
    }
    NSMutableArray *assignments = [NSMutableArray array];
    NSMutableArray *params = [NSMutableArray array];
    // Column names are code constants passed by this file, never caller text.
    for (NSString *column in changes) {
        [assignments addObject:[column stringByAppendingString:@" = ?"]];
        [params addObject:changes[column]];
    }
    [assignments addObject:@"version = version + 1"];
    [assignments addObject:@"updated_at = ?"];
    [params addObject:PITimestampNowString()];
    [params addObject:@(policyId)];
    [params addObject:@(expectedVersion)];
    // static-check: allow-sql-format column names are code constants passed by this file, values are bound
    NSString *sql = [NSString stringWithFormat:@"UPDATE policies SET %@ WHERE id = ? AND version = ?", [assignments componentsJoinedByString:@", "]];
    return [db run:sql params:params error:error];
}

@implementation PIPolicyService {
    PIDatabase *_db;
    NSInteger _limit;
    int64_t _maxBuildingCents;
}

// Designated initializer; the underwriting ceiling and list limit come from config, with defaults when absent.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config {
    self = [super init];
    if (self) {
        _db = db;
        _limit = config != nil && config.searchLimit > 0 ? config.searchLimit : PIPolicyDefaultLimit;
        _maxBuildingCents = config != nil && config.maxUnderwriteLimitCents > 0 ? config.maxUnderwriteLimitCents : PIPolicyDefaultMaxBuildingCents;
    }
    return self;
}

// Quotes a policy: moratorium -> DECLINED, referral trigger -> REFERRED (+ OPEN referral row), otherwise QUOTED.
- (NSDictionary *)quoteForPropertyId:(int64_t)propertyId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_WRITE, error)) return nil;
    if (![fields isKindOfClass:[NSDictionary class]]) {
        PIFail(error, PIErrorValidation, @"Quote fields are missing.");
        return nil;
    }
    NSString *termStart = PIPolicyText(fields, @"term_start", 10, error);
    if (termStart == nil) return nil;
    if (!PIDateIsValid(termStart)) {
        PIFail(error, PIErrorValidation, @"term_start must be a valid date (YYYY-MM-DD).");
        return nil;
    }
    int64_t building = 0, contents = 0, liability = 0, deductible = 0;
    if (!PIMoneyField(fields, @"building_limit_cents", NO, &building, error)) return nil;
    if (!PIMoneyField(fields, @"contents_limit_cents", YES, &contents, error)) return nil;
    if (!PIMoneyField(fields, @"liability_limit_cents", YES, &liability, error)) return nil;
    if (!PIMoneyField(fields, @"deductible_cents", NO, &deductible, error)) return nil;
    NSString *producer = PIPolicyText(fields, @"producer_username", 32, error);
    if (producer == nil) return nil;

    PIDatabase *db = _db;
    int64_t maxBuilding = _maxBuildingCents;
    __block int64_t newId = 0;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *prop = PIPropertyForRating(db, propertyId, &inner);
        if (prop == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![prop[@"customer_status"] isEqualToString:@"ACTIVE"]) {
            PIFail(e, PIErrorInvalidTransition, @"The customer is not active.");
            return NO;
        }
        int64_t producerCount = [db scalarInt:@"SELECT COUNT(*) FROM users WHERE username = ? AND active = 1" params:@[producer] error:&inner];
        if (inner != nil) {
            if (e) *e = inner;
            return NO;
        }
        if (producerCount == 0) {
            PIFail(e, PIErrorValidation, @"producer_username is not an active user.");
            return NO;
        }
        PIRatingResult rated = PIRateProperty(prop, building, contents, liability, deductible);
        if (rated.premiumCents <= 0) {
            PIFail(e, PIErrorValidation, @"The premium rounds to zero; increase the limits.");
            return NO;
        }
        BOOL blocked = NO;
        if (!PIUnderwritingTerritoryBlocked(db, prop[@"territory"], termStart, &blocked, &inner)) {
            if (e) *e = inner;
            return NO;
        }
        NSString *status = @"QUOTED";
        NSString *referralReason = nil;
        if (blocked) {
            status = @"DECLINED";
            referralReason = @"territory under moratorium";
        } else {
            referralReason = [PIRatingEngine referralReasonForBuildingCents:building floodZone:prop[@"flood_zone"]
                                                             protectionClass:[prop[@"protection_class"] integerValue]
                                                                   yearBuilt:[prop[@"year_built"] integerValue]
                                                            maxBuildingCents:maxBuilding];
            if (referralReason != nil) status = @"REFERRED";
        }
        int64_t next = [db scalarInt:@"SELECT COALESCE(MAX(id), 0) + 1 FROM policies" params:@[] error:&inner];
        if (inner != nil) {
            if (e) *e = inner;
            return NO;
        }
        NSString *policyNo = [NSString stringWithFormat:@"P%08lld", (long long)next];
        NSString *now = PITimestampNowString();
        NSArray *params = @[@(next), policyNo, prop[@"customer_id"], @(propertyId), status, termStart, PIDateAddMonths(termStart, 12),
                            @(building), @(contents), @(liability), @(deductible), @(rated.premiumCents), rated.detail,
                            PINullable(referralReason), producer, ctx.username, now, now];
        if (![db run:@"INSERT INTO policies (id, policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, referral_reason, producer_username, created_by, created_at, updated_at, version) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1)"
              params:params error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        if ([status isEqualToString:@"REFERRED"]) {
            if (![db run:@"INSERT INTO underwriting_referrals (policy_id, reason, status, created_at) VALUES (?, ?, 'OPEN', ?)"
                  params:@[@(next), referralReason, now] error:&inner]) {
                if (e) *e = inner;
                return NO;
            }
        }
        newId = next;
        return PIAuditWrite(db, ctx.username, @"POLICY_QUOTE", @"POLICY", PIIdText(next), @"SUCCESS",
                            [NSString stringWithFormat:@"status=%@ premium_cents=%lld", status, (long long)rated.premiumCents], e);
    } error:error];
    if (!ok) return nil;
    return PIPolicyFetch(db, newId, error);
}

// QUOTED -> ACTIVE: policy update first, then the invoice and commission; an invoice_no collision rolls all of it back.
- (BOOL)bindPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_WRITE, error)) return NO;
    PIDatabase *db = _db;
    return [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *policy = PIPolicyFetch(db, policyId, &inner);
        if (policy == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![policy[@"status"] isEqualToString:@"QUOTED"]) {
            PIFail(e, PIErrorInvalidTransition, @"Only a quoted policy can be bound.");
            return NO;
        }
        int64_t premium = [policy[@"premium_cents"] longLongValue];
        NSString *now = PITimestampNowString();
        if (!PIPolicyUpdateVersioned(db, policyId, [policy[@"version"] longLongValue], @{@"status": @"ACTIVE"}, e)) return NO;
        NSString *invoiceNo = [NSString stringWithFormat:@"INV-%@", policy[@"policy_no"]];
        NSString *due = PIDateAddDays(policy[@"term_start"], PIInvoiceDueDays);
        if (![db run:@"INSERT INTO invoices (invoice_no, policy_id, amount_cents, paid_cents, due_date, status, created_at) VALUES (?, ?, ?, 0, ?, 'OPEN', ?)"
              params:@[invoiceNo, @(policyId), @(premium), due, now] error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        if (![db run:@"INSERT INTO commissions (policy_id, producer, rate_bps, amount_cents, status, created_at) VALUES (?, ?, ?, ?, 'ACCRUED', ?)"
              params:@[@(policyId), policy[@"producer_username"], @(PICommissionBps), @(PIMoneyApplyBps(premium, PICommissionBps)), now] error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        return PIAuditWrite(db, ctx.username, @"POLICY_BIND", @"POLICY", PIIdText(policyId), @"SUCCESS",
                            [NSString stringWithFormat:@"invoice %@ due %@", invoiceNo, due], e);
    } error:error];
}

// Appends an endorsement (next seq) and applies the premium and contents-limit deltas on an ACTIVE policy.
- (BOOL)endorsePolicyId:(int64_t)policyId description:(NSString *)text premiumDeltaCents:(int64_t)delta limitDeltaCents:(int64_t)limitDelta context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_WRITE, error)) return NO;
    NSString *endorsementText = PIPolicyText(@{@"description": text ?: @""}, @"description", 200, error);
    if (endorsementText == nil) return NO;
    PIDatabase *db = _db;
    return [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *policy = PIPolicyFetch(db, policyId, &inner);
        if (policy == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![policy[@"status"] isEqualToString:@"ACTIVE"]) {
            PIFail(e, PIErrorInvalidTransition, @"Only an active policy can be endorsed.");
            return NO;
        }
        int64_t newPremium = [policy[@"premium_cents"] longLongValue] + delta;
        int64_t newContents = [policy[@"contents_limit_cents"] longLongValue] + limitDelta;
        if (newPremium < 0 || newContents < 0) {
            PIFail(e, PIErrorValidation, @"The endorsement would make the premium or contents limit negative.");
            return NO;
        }
        int64_t seq = [db scalarInt:@"SELECT COALESCE(MAX(seq), 0) + 1 FROM policy_endorsements WHERE policy_id = ?" params:@[@(policyId)] error:&inner];
        if (inner != nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![db run:@"INSERT INTO policy_endorsements (policy_id, seq, description, premium_delta_cents, limit_delta_cents, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)"
              params:@[@(policyId), @(seq), endorsementText, @(delta), @(limitDelta), ctx.username, PITimestampNowString()] error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        if (!PIPolicyUpdateVersioned(db, policyId, [policy[@"version"] longLongValue],
                            @{@"premium_cents": @(newPremium), @"contents_limit_cents": @(newContents)}, e)) return NO;
        return PIAuditWrite(db, ctx.username, @"POLICY_ENDORSE", @"POLICY", PIIdText(policyId), @"SUCCESS",
                            [NSString stringWithFormat:@"endorsement %lld premium_delta_cents=%lld", (long long)seq, (long long)delta], e);
    } error:error];
}

// Renews on today's date; the window and duplicate rules live in createRenewalForPolicyId:asOf:.
- (NSDictionary *)renewPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
    return [self createRenewalForPolicyId:policyId asOf:PIDateTodayString() context:ctx error:error];
}

// Creates the QUOTED renewal (term_start = old term_end, one year, re-rated) when ACTIVE, within 60 days after asOf, not yet renewed.
// User path: requires PI_PERM_POLICY_WRITE.
- (NSDictionary *)createRenewalForPolicyId:(int64_t)policyId asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_WRITE, error)) return nil;
    return [self renewalForPolicyId:policyId asOf:date context:ctx error:error];
}

// Batch path used by PIJobService: requires PI_PERM_JOB_RUN (ADMIN, SUPERVISOR) instead, so a scheduled run by a SUPERVISOR is not refused.
- (NSDictionary *)createRenewalForJobPolicyId:(int64_t)policyId asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_JOB_RUN, error)) return nil;
    return [self renewalForPolicyId:policyId asOf:date context:ctx error:error];
}

// Shared renewal body. Callers must check permission first.
- (NSDictionary *)renewalForPolicyId:(int64_t)policyId asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error {
    if (!PIDateIsValid(date)) {
        PIFail(error, PIErrorValidation, @"asOf must be a valid date (YYYY-MM-DD).");
        return nil;
    }
    PIDatabase *db = _db;
    __block int64_t newId = 0;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *old = PIPolicyFetch(db, policyId, &inner);
        if (old == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![old[@"status"] isEqualToString:@"ACTIVE"]) {
            PIFail(e, PIErrorInvalidTransition, @"Only an active policy can be renewed.");
            return NO;
        }
        NSInteger daysLeft = PIDateDaysBetween(date, old[@"term_end"]);
        if (daysLeft < 0 || daysLeft > PIRenewalWindowDays) {
            PIFail(e, PIErrorInvalidTransition, @"Renewal is allowed only when the term ends within 60 days.");
            return NO;
        }
        int64_t existing = [db scalarInt:@"SELECT COUNT(*) FROM policies WHERE renewed_from_id = ?" params:@[@(policyId)] error:&inner];
        if (inner != nil) {
            if (e) *e = inner;
            return NO;
        }
        if (existing > 0) {
            PIFail(e, PIErrorConflict, @"This policy has already been renewed.");
            return NO;
        }
        NSDictionary *prop = PIPropertyForRating(db, [old[@"property_id"] longLongValue], &inner);
        if (prop == nil) {
            if (e) *e = inner;
            return NO;
        }
        int64_t building = [old[@"building_limit_cents"] longLongValue];
        int64_t contents = [old[@"contents_limit_cents"] longLongValue];
        int64_t liability = [old[@"liability_limit_cents"] longLongValue];
        int64_t deductible = [old[@"deductible_cents"] longLongValue];
        PIRatingResult rated = PIRateProperty(prop, building, contents, liability, deductible);
        if (rated.premiumCents <= 0) {
            PIFail(e, PIErrorValidation, @"The renewal premium rounds to zero.");
            return NO;
        }
        int64_t next = [db scalarInt:@"SELECT COALESCE(MAX(id), 0) + 1 FROM policies" params:@[] error:&inner];
        if (inner != nil) {
            if (e) *e = inner;
            return NO;
        }
        NSString *termStart = old[@"term_end"];
        NSString *now = PITimestampNowString();
        NSArray *params = @[@(next), [NSString stringWithFormat:@"P%08lld", (long long)next], old[@"customer_id"], old[@"property_id"],
                            @"QUOTED", termStart, PIDateAddMonths(termStart, 12), @(building), @(contents), @(liability), @(deductible),
                            @(rated.premiumCents), rated.detail, @(policyId), old[@"producer_username"], ctx.username, now, now];
        if (![db run:@"INSERT INTO policies (id, policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, renewed_from_id, producer_username, created_by, created_at, updated_at, version) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1)"
              params:params error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        newId = next;
        return PIAuditWrite(db, ctx.username, @"POLICY_RENEW", @"POLICY", PIIdText(next), @"SUCCESS",
                            [NSString stringWithFormat:@"renewal of %@ premium_cents=%lld", old[@"policy_no"], (long long)rated.premiumCents], e);
    } error:error];
    if (!ok) return nil;
    return PIPolicyFetch(db, newId, error);
}

// ACTIVE -> CANCELLED with a pro rata refund request for the unexpired days (PENDING_APPROVAL, not paid automatically).
- (BOOL)cancelPolicyId:(int64_t)policyId reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_WRITE, error)) return NO;
    NSString *cancelReason = PIPolicyText(@{@"reason": reason ?: @""}, @"reason", 200, error);
    if (cancelReason == nil) return NO;
    PIDatabase *db = _db;
    return [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *policy = PIPolicyFetch(db, policyId, &inner);
        if (policy == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![policy[@"status"] isEqualToString:@"ACTIVE"]) {
            PIFail(e, PIErrorInvalidTransition, @"Only an active policy can be cancelled.");
            return NO;
        }
        NSString *today = PIDateTodayString();
        NSString *now = PITimestampNowString();
        NSString *termEnd = policy[@"term_end"];
        NSInteger termDays = PIDateDaysBetween(policy[@"term_start"], termEnd);
        NSInteger remaining = PIDateDaysBetween(today, termEnd);
        int64_t premium = [policy[@"premium_cents"] longLongValue];
        int64_t refund = [PIRatingEngine pricedPremiumForEndorsementCents:premium remainingDays:remaining termDays:termDays];
        if (!PIPolicyUpdateVersioned(db, policyId, [policy[@"version"] longLongValue],
                            @{@"status": @"CANCELLED", @"cancelled_at": now, @"cancel_reason": cancelReason}, e)) return NO;
        if (refund > 0) {
            if (![db run:@"INSERT INTO refunds (policy_id, amount_cents, reason, status, requested_by, created_at) VALUES (?, ?, ?, 'PENDING_APPROVAL', ?, ?)"
                  params:@[@(policyId), @(refund), @"pro rata refund on cancellation", ctx.username, now] error:&inner]) {
                if (e) *e = inner;
                return NO;
            }
        }
        return PIAuditWrite(db, ctx.username, @"POLICY_CANCEL", @"POLICY", PIIdText(policyId), @"SUCCESS",
                            [NSString stringWithFormat:@"refund_cents=%lld", (long long)refund], e);
    } error:error];
}

// CANCELLED -> ACTIVE when cancelled within 30 days and the term has not ended; pending refund requests are rejected.
- (BOOL)reinstatePolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_WRITE, error)) return NO;
    PIDatabase *db = _db;
    return [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *policy = PIPolicyFetch(db, policyId, &inner);
        if (policy == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![policy[@"status"] isEqualToString:@"CANCELLED"] || ![policy[@"cancelled_at"] isKindOfClass:[NSString class]]) {
            PIFail(e, PIErrorInvalidTransition, @"Only a cancelled policy can be reinstated.");
            return NO;
        }
        NSString *today = PIDateTodayString();
        NSString *cancelledAt = policy[@"cancelled_at"];
        NSString *cancelDate = cancelledAt.length >= 10 ? [cancelledAt substringToIndex:10] : cancelledAt;
        if ([cancelDate compare:PIDateAddDays(today, -PIReinstateWindowDays)] == NSOrderedAscending) {
            PIFail(e, PIErrorInvalidTransition, @"The 30 day reinstatement window has passed.");
            return NO;
        }
        if ([policy[@"term_end"] compare:today] != NSOrderedDescending) {
            PIFail(e, PIErrorInvalidTransition, @"The policy term has already ended.");
            return NO;
        }
        if (!PIPolicyUpdateVersioned(db, policyId, [policy[@"version"] longLongValue],
                            @{@"status": @"ACTIVE", @"cancelled_at": [NSNull null], @"cancel_reason": [NSNull null]}, e)) return NO;
        if (![db run:@"UPDATE refunds SET status = 'REJECTED', decided_at = ? WHERE policy_id = ? AND status = 'PENDING_APPROVAL'"
              params:@[PITimestampNowString(), @(policyId)] error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        return PIAuditWrite(db, ctx.username, @"POLICY_REINSTATE", @"POLICY", PIIdText(policyId), @"SUCCESS", @"reinstated", e);
    } error:error];
}

// Returns one policy row.
- (NSDictionary *)policyById:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_READ, error)) return nil;
    return PIPolicyFetch(_db, policyId, error);
}

// Lists policies newest first, optionally filtered by a validated status, bounded by the search limit.
- (NSArray *)searchPoliciesWithStatus:(NSString *)status context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_READ, error)) return nil;
    if (status != nil && ![@[@"QUOTED", @"REFERRED", @"DECLINED", @"ACTIVE", @"CANCELLED", @"EXPIRED", @"RENEWED"] containsObject:status]) {
        PIFail(error, PIErrorValidation, @"Unsupported policy status.");
        return nil;
    }
    if (status == nil) {
        // static-check: allow-sql-format column list is a code constant, limit is bound
        NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM policies ORDER BY id DESC LIMIT ?", PIPolicyColumns];
        return [_db query:sql params:@[@(_limit)] error:error];
    }
    // static-check: allow-sql-format column list is a code constant, status and limit are bound
    NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM policies WHERE status = ? ORDER BY id DESC LIMIT ?", PIPolicyColumns];
    return [_db query:sql params:@[status, @(_limit)] error:error];
}

// Lists endorsements of a policy in sequence order, bounded by the search limit.
- (NSArray *)endorsementsForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_READ, error)) return nil;
    return [_db query:@"SELECT id, policy_id, seq, description, premium_delta_cents, limit_delta_cents, created_by, created_at FROM policy_endorsements WHERE policy_id = ? ORDER BY seq LIMIT ?"
               params:@[@(policyId), @(_limit)] error:error];
}

@end
