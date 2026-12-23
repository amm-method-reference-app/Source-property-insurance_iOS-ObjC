#import "PIReinsuranceService.h"
#import "PIAuditService.h"
#import "../Security/PIPermissions.h"
#import "../Core/PIError.h"
#import "../Core/PIMoney.h"
#import "../Core/PIDates.h"

#define PI_REINS_LIST_LIMIT 200
#define PI_REINS_CODE_MAX 32
#define PI_REINS_NAME_MAX 120
#define PI_REINS_MIN_YEAR 1990
#define PI_REINS_MAX_YEAR 2100

#pragma mark - Private helpers

static void PIReinsSetError(NSError **error, PIErrorCode code, NSString *message) {
  if (error) {
    *error = PIMakeError(code, message);
  }
}

static int64_t PIReinsInt(NSDictionary *row, NSString *key) {
  id value = row[key];
  if ([value isKindOfClass:[NSNumber class]]) {
    return [(NSNumber *)value longLongValue];
  }
  return 0;
}

static NSString *PIReinsString(NSDictionary *row, NSString *key) {
  id value = row[key];
  if ([value isKindOfClass:[NSString class]]) {
    return (NSString *)value;
  }
  return nil;
}

static NSString *PIReinsIdText(int64_t value) {
  return [NSString stringWithFormat:@"%lld", (long long)value];
}

// Permission gate: nil context is refused before any database work.
static BOOL PIReinsAllowed(PIDatabase *db, PIContext *ctx, NSError **error) {
  if (ctx == nil) {
    PIReinsSetError(error, PIErrorAuthentication, @"Sign in is required.");
    return NO;
  }
  return PIRequirePermission(db, ctx, PI_PERM_REINSURANCE, error);
}

// Treaty codes are upper-case letters, digits, dash or underscore.
static BOOL PIReinsCodeIsValid(NSString *code) {
  if (code.length == 0 || code.length > PI_REINS_CODE_MAX) {
    return NO;
  }
  NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"];
  return [code rangeOfCharacterFromSet:[allowed invertedSet]].location == NSNotFound;
}

// Share of the amount above the retention, half-up via PIMoneyApplyBps; zero when the amount is within retention.
static int64_t PIReinsCededAmount(int64_t amount, int64_t retention, NSInteger shareBps) {
  int64_t excess = amount - retention;
  if (excess <= 0) {
    return 0;
  }
  return PIMoneyApplyBps(excess, shareBps);
}

#pragma mark - PIReinsuranceService

@interface PIReinsuranceService () {
  PIDatabase *_db;
}
@end

@implementation PIReinsuranceService

// Stores the database handle.
- (instancetype)initWithDatabase:(PIDatabase *)db {
  self = [super init];
  if (self) {
    _db = db;
  }
  return self;
}

// Creates an active treaty after validating every field; a duplicate code is a conflict.
- (NSDictionary *)addTreatyCode:(NSString *)code reinsurer:(NSString *)name shareBps:(NSInteger)share retentionCents:(int64_t)retention effectiveYear:(NSInteger)year context:(PIContext *)ctx error:(NSError **)error {
  if (!PIReinsAllowed(_db, ctx, error)) {
    return nil;
  }
  NSString *treatyCode = [code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSString *reinsurer = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (!PIReinsCodeIsValid(treatyCode)) {
    PIReinsSetError(error, PIErrorValidation, @"Treaty code must be 1-32 characters: capital letters, digits, dash or underscore.");
    return nil;
  }
  if (reinsurer.length == 0 || reinsurer.length > PI_REINS_NAME_MAX) {
    PIReinsSetError(error, PIErrorValidation, @"Reinsurer name is required (up to 120 characters).");
    return nil;
  }
  if (share < 1 || share > 10000) {
    PIReinsSetError(error, PIErrorValidation, @"Share must be between 1 and 10000 basis points.");
    return nil;
  }
  if (retention < 0) {
    PIReinsSetError(error, PIErrorValidation, @"Retention cannot be negative.");
    return nil;
  }
  if (year < PI_REINS_MIN_YEAR || year > PI_REINS_MAX_YEAR) {
    PIReinsSetError(error, PIErrorValidation, @"Effective year must be between 1990 and 2100.");
    return nil;
  }
  PIDatabase *db = _db;
  __block NSDictionary *treaty = nil;
  BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
    NSError *lookup = nil;
    int64_t existing = [db scalarInt:@"SELECT COUNT(*) FROM treaties WHERE treaty_code = ?" params:@[treatyCode] error:&lookup];
    if (lookup != nil) {
      if (e) {
        *e = lookup;
      }
      return NO;
    }
    if (existing > 0) {
      PIReinsSetError(e, PIErrorConflict, @"A treaty with this code already exists.");
      return NO;
    }
    if (![db run:@"INSERT INTO treaties (treaty_code, reinsurer, share_bps, retention_cents, effective_year, active) VALUES (?, ?, ?, ?, ?, 1)"
          params:@[treatyCode, reinsurer, @(share), @(retention), @(year)]
           error:e]) {
      return NO;
    }
    int64_t treatyId = [db lastInsertRowId];
    NSString *detail = [NSString stringWithFormat:@"code=%@ share_bps=%ld retention_cents=%lld year=%ld", treatyCode, (long)share, (long long)retention, (long)year];
    if (!PIAuditWrite(db, ctx.username, @"TREATY_CREATE", @"TREATY", PIReinsIdText(treatyId), @"SUCCESS", detail, e)) {
      return NO;
    }
    NSArray *rows = [db query:@"SELECT * FROM treaties WHERE id = ?" params:@[@(treatyId)] error:e];
    if (rows == nil || rows.count == 0) {
      return NO;
    }
    treaty = rows[0];
    return YES;
  } error:error];
  return ok ? treaty : nil;
}

// Lists treaties ordered by effective year and code, bounded to 200 rows.
- (NSArray *)treatiesContext:(PIContext *)ctx error:(NSError **)error {
  if (!PIReinsAllowed(_db, ctx, error)) {
    return nil;
  }
  return [_db query:@"SELECT * FROM treaties ORDER BY effective_year DESC, treaty_code LIMIT ?" params:@[@(PI_REINS_LIST_LIMIT)] error:error];
}

// Cedes the share of (premium - retention) and (total limits - retention) to an active treaty for the policy's start year.
- (BOOL)cedePolicyId:(int64_t)policyId treatyId:(int64_t)treatyId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIReinsAllowed(_db, ctx, error)) {
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSArray *policies = [db query:@"SELECT * FROM policies WHERE id = ?" params:@[@(policyId)] error:e];
    if (policies == nil) {
      return NO;
    }
    if (policies.count == 0) {
      PIReinsSetError(e, PIErrorNotFound, @"Policy not found.");
      return NO;
    }
    NSArray *treaties = [db query:@"SELECT * FROM treaties WHERE id = ?" params:@[@(treatyId)] error:e];
    if (treaties == nil) {
      return NO;
    }
    if (treaties.count == 0) {
      PIReinsSetError(e, PIErrorNotFound, @"Treaty not found.");
      return NO;
    }
    NSDictionary *policy = policies[0];
    NSDictionary *treaty = treaties[0];
    if (![PIReinsString(policy, @"status") isEqualToString:@"ACTIVE"]) {
      PIReinsSetError(e, PIErrorInvalidTransition, @"Only ACTIVE policies can be ceded.");
      return NO;
    }
    if (PIReinsInt(treaty, @"active") != 1) {
      PIReinsSetError(e, PIErrorValidation, @"The treaty is not active.");
      return NO;
    }
    NSString *termStart = PIReinsString(policy, @"term_start");
    NSInteger startYear = termStart.length >= 4 ? [[termStart substringToIndex:4] integerValue] : 0;
    if (startYear != (NSInteger)PIReinsInt(treaty, @"effective_year")) {
      PIReinsSetError(e, PIErrorValidation, @"The treaty effective year does not match the policy start year.");
      return NO;
    }
    NSError *lookup = nil;
    int64_t existing = [db scalarInt:@"SELECT COUNT(*) FROM cessions WHERE policy_id = ? AND treaty_id = ?" params:@[@(policyId), @(treatyId)] error:&lookup];
    if (lookup != nil) {
      if (e) {
        *e = lookup;
      }
      return NO;
    }
    if (existing > 0) {
      PIReinsSetError(e, PIErrorConflict, @"This policy is already ceded to the treaty.");
      return NO;
    }
    int64_t retention = PIReinsInt(treaty, @"retention_cents");
    NSInteger shareBps = (NSInteger)PIReinsInt(treaty, @"share_bps");
    int64_t premium = PIReinsInt(policy, @"premium_cents");
    int64_t totalLimit = PIReinsInt(policy, @"building_limit_cents") + PIReinsInt(policy, @"contents_limit_cents") + PIReinsInt(policy, @"liability_limit_cents");
    int64_t cededPremium = PIReinsCededAmount(premium, retention, shareBps);
    int64_t cededLimit = PIReinsCededAmount(totalLimit, retention, shareBps);
    if (![db run:@"INSERT INTO cessions (policy_id, treaty_id, ceded_premium_cents, ceded_limit_cents, created_at) VALUES (?, ?, ?, ?, ?)"
          params:@[@(policyId), @(treatyId), @(cededPremium), @(cededLimit), PITimestampNowString()]
           error:e]) {
      return NO;
    }
    NSString *detail = [NSString stringWithFormat:@"policy_id=%@ treaty_id=%@ ceded_premium_cents=%lld ceded_limit_cents=%lld", PIReinsIdText(policyId), PIReinsIdText(treatyId), (long long)cededPremium, (long long)cededLimit];
    return PIAuditWrite(db, ctx.username, @"REINSURANCE_CEDE", @"POLICY", PIReinsIdText(policyId), @"SUCCESS", detail, e);
  } error:error];
}

// Lists the cessions of a policy with treaty code and reinsurer name.
- (NSArray *)cessionsForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIReinsAllowed(_db, ctx, error)) {
    return nil;
  }
  return [_db query:@"SELECT c.id AS id, c.policy_id AS policy_id, c.treaty_id AS treaty_id, c.ceded_premium_cents AS ceded_premium_cents, c.ceded_limit_cents AS ceded_limit_cents, c.created_at AS created_at, t.treaty_code AS treaty_code, t.reinsurer AS reinsurer FROM cessions c JOIN treaties t ON t.id = c.treaty_id WHERE c.policy_id = ? ORDER BY c.id LIMIT ?"
             params:@[@(policyId), @(PI_REINS_LIST_LIMIT)]
              error:error];
}

@end
