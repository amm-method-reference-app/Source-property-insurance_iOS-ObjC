#import "PIClaimService.h"
#import "PIAuditService.h"
#import "../Security/PIPermissions.h"
#import "../Core/PIError.h"
#import "../Core/PIMoney.h"
#import "../Core/PIDates.h"

#define PI_CLAIM_DESC_MIN 10
#define PI_CLAIM_DESC_MAX 2000
#define PI_CLAIM_NOTE_MAX 2000
#define PI_CLAIM_TEXT_MAX 200
#define PI_CLAIM_PAYEE_MAX 120
#define PI_CLAIM_FRAUD_THRESHOLD 60

#pragma mark - Private helpers

static void PIClaimSetError(NSError **error, PIErrorCode code, NSString *message) {
  if (error) {
    *error = PIMakeError(code, message);
  }
}

static NSString *PIClaimTrim(id value) {
  if (![value isKindOfClass:[NSString class]]) {
    return nil;
  }
  return [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static int64_t PIClaimIntValue(NSDictionary *row, NSString *key) {
  id value = row[key];
  if ([value isKindOfClass:[NSNumber class]]) {
    return [(NSNumber *)value longLongValue];
  }
  return 0;
}

static NSString *PIClaimStringValue(NSDictionary *row, NSString *key) {
  id value = row[key];
  if ([value isKindOfClass:[NSString class]]) {
    return (NSString *)value;
  }
  return nil;
}

static NSString *PIClaimIdText(int64_t value) {
  return [NSString stringWithFormat:@"%lld", (long long)value];
}

static NSArray *PIClaimStatusList(void) {
  return @[@"OPEN", @"FRAUD_REVIEW", @"SETTLED", @"CLOSED", @"DENIED"];
}

// Permission gate: nil context is refused before any database work.
static BOOL PIClaimAllowed(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error) {
  if (ctx == nil) {
    PIClaimSetError(error, PIErrorAuthentication, @"Sign in is required.");
    return NO;
  }
  return PIRequirePermission(db, ctx, permission, error);
}

// Scalar query wrapper that reports failures separately from a zero value.
static BOOL PIClaimScalar(PIDatabase *db, NSString *sql, NSArray *params, int64_t *out, NSError **error) {
  NSError *failure = nil;
  int64_t value = [db scalarInt:sql params:params error:&failure];
  if (failure != nil) {
    if (error) {
      *error = failure;
    }
    return NO;
  }
  *out = value;
  return YES;
}

static BOOL PIClaimAudit(PIDatabase *db, PIContext *ctx, NSString *action, NSString *entityType, NSString *entityId, NSString *detail, NSError **error) {
  return PIAuditWrite(db, ctx.username, action, entityType, entityId, @"SUCCESS", detail, error);
}

// Best-effort DENIED row, written outside any transaction so it survives the rollback.
static void PIClaimDeny(PIDatabase *db, PIContext *ctx, NSString *action, NSString *entityType, NSString *entityId, NSString *reason) {
  NSError *auditError = nil;
  (void)PIAuditWrite(db, ctx.username, action, entityType, entityId, @"DENIED", reason, &auditError);
}

static NSDictionary *PIClaimRowForId(PIDatabase *db, int64_t claimId, NSError **error) {
  NSArray *rows = [db query:@"SELECT * FROM claims WHERE id = ?" params:@[@(claimId)] error:error];
  if (rows == nil) {
    return nil;
  }
  if (rows.count == 0) {
    PIClaimSetError(error, PIErrorNotFound, @"Claim not found.");
    return nil;
  }
  return rows[0];
}

static NSDictionary *PIClaimPolicyRow(PIDatabase *db, int64_t policyId, NSError **error) {
  NSArray *rows = [db query:@"SELECT * FROM policies WHERE id = ?" params:@[@(policyId)] error:error];
  if (rows == nil) {
    return nil;
  }
  if (rows.count == 0) {
    PIClaimSetError(error, PIErrorNotFound, @"Policy not found.");
    return nil;
  }
  return rows[0];
}

static BOOL PIClaimPending(PIDatabase *db, int64_t claimId, int64_t *out, NSError **error) {
  return PIClaimScalar(db, @"SELECT COALESCE(SUM(amount_cents), 0) FROM claim_payments WHERE claim_id = ? AND status = 'PENDING_APPROVAL'", @[@(claimId)], out, error);
}

static BOOL PIClaimActivity(PIDatabase *db, int64_t claimId, NSString *type, NSString *note, NSString *actor, NSError **error) {
  return [db run:@"INSERT INTO claim_activities (claim_id, activity_type, note, actor, created_at) VALUES (?, ?, ?, ?, ?)"
          params:@[@(claimId), type, note, actor, PITimestampNowString()]
           error:error];
}

static BOOL PIClaimReserveHistory(PIDatabase *db, int64_t claimId, int64_t amount, NSString *reason, NSString *actor, NSError **error) {
  return [db run:@"INSERT INTO claim_reserve_history (claim_id, amount_cents, reason, actor, created_at) VALUES (?, ?, ?, ?, ?)"
          params:@[@(claimId), @(amount), reason, actor, PITimestampNowString()]
           error:error];
}

// NONE -> OPEN -> RECOVERED or CLOSED; everything else is an invalid transition.
static BOOL PIClaimSubrogationAllowed(NSString *from, NSString *to) {
  if ([from isEqualToString:@"NONE"]) {
    return [to isEqualToString:@"OPEN"];
  }
  if ([from isEqualToString:@"OPEN"]) {
    return [to isEqualToString:@"RECOVERED"] || [to isEqualToString:@"CLOSED"];
  }
  return NO;
}

#pragma mark - PIClaimService

@interface PIClaimService () {
  PIDatabase *_db;
  PIConfig *_config;
}
@end

@implementation PIClaimService

// Stores the database and config; a nil config falls back to defaults.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config {
  self = [super init];
  if (self) {
    _db = db;
    _config = config ? config : [PIConfig defaultConfig];
  }
  return self;
}

// Files an OPEN claim on an ACTIVE policy; reported date is today and the claim number is CLM-<id>.
- (NSDictionary *)fileClaimForPolicyId:(int64_t)policyId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return nil;
  }
  if (![fields isKindOfClass:[NSDictionary class]]) {
    PIClaimSetError(error, PIErrorValidation, @"Claim details are required.");
    return nil;
  }
  NSString *lossDate = PIClaimStringValue(fields, @"loss_date");
  NSString *cause = PIClaimTrim(fields[@"cause_code"]);
  NSString *text = PIClaimTrim(fields[@"description"]);
  id reserveValue = fields[@"reserve_cents"];
  int64_t reserve = 0;
  if ([reserveValue isKindOfClass:[NSNumber class]]) {
    reserve = [(NSNumber *)reserveValue longLongValue];
  } else if (reserveValue != nil && ![reserveValue isKindOfClass:[NSNull class]]) {
    PIClaimSetError(error, PIErrorValidation, @"Reserve must be an amount in cents.");
    return nil;
  }
  if (lossDate == nil || !PIDateIsValid(lossDate)) {
    PIClaimSetError(error, PIErrorValidation, @"Loss date must be a valid YYYY-MM-DD date.");
    return nil;
  }
  if (cause.length == 0) {
    PIClaimSetError(error, PIErrorValidation, @"Cause of loss is required.");
    return nil;
  }
  if (text.length < PI_CLAIM_DESC_MIN || text.length > PI_CLAIM_DESC_MAX) {
    PIClaimSetError(error, PIErrorValidation, @"Description must be between 10 and 2000 characters.");
    return nil;
  }
  if (reserve < 0) {
    PIClaimSetError(error, PIErrorValidation, @"Reserve cannot be negative.");
    return nil;
  }
  NSString *today = PIDateTodayString();
  if ([lossDate compare:today] == NSOrderedDescending) {
    PIClaimSetError(error, PIErrorValidation, @"Loss date cannot be in the future.");
    return nil;
  }
  PIDatabase *db = _db;
  NSString *actor = ctx.username;
  __block NSDictionary *claim = nil;
  BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *policy = PIClaimPolicyRow(db, policyId, e);
    if (policy == nil) {
      return NO;
    }
    if (![PIClaimStringValue(policy, @"status") isEqualToString:@"ACTIVE"]) {
      PIClaimSetError(e, PIErrorValidation, @"Claims can only be filed on ACTIVE policies.");
      return NO;
    }
    NSString *termStart = PIClaimStringValue(policy, @"term_start");
    NSString *termEnd = PIClaimStringValue(policy, @"term_end");
    if (termStart == nil || termEnd == nil || [lossDate compare:termStart] == NSOrderedAscending || [lossDate compare:termEnd] != NSOrderedAscending) {
      PIClaimSetError(e, PIErrorValidation, @"Loss date must fall inside the policy term (end date exclusive).");
      return NO;
    }
    int64_t causeCount = 0;
    if (!PIClaimScalar(db, @"SELECT COUNT(*) FROM lookups WHERE category = 'CAUSE' AND code = ? AND active = 1", @[cause], &causeCount, e)) {
      return NO;
    }
    if (causeCount == 0) {
      PIClaimSetError(e, PIErrorValidation, @"Cause of loss is not an active cause code.");
      return NO;
    }
    int64_t limit = PIClaimIntValue(policy, @"building_limit_cents") + PIClaimIntValue(policy, @"contents_limit_cents");
    if (reserve > limit) {
      PIClaimSetError(e, PIErrorValidation, @"Reserve exceeds the policy building and contents limits.");
      return NO;
    }
    int64_t nextId = 0;
    if (!PIClaimScalar(db, @"SELECT COALESCE(MAX(id), 0) + 1 FROM claims", @[], &nextId, e)) {
      return NO;
    }
    NSString *claimNo = [NSString stringWithFormat:@"CLM-%06lld", (long long)nextId];
    NSString *now = PITimestampNowString();
    BOOL inserted = [db run:@"INSERT INTO claims (id, claim_no, policy_id, customer_id, loss_date, reported_date, cause_code, description, status, assigned_to, reserve_cents, paid_cents, recovery_cents, fraud_score, subrogation_status, created_by, created_at, updated_at, closed_at, version) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'OPEN', NULL, ?, 0, 0, 0, 'NONE', ?, ?, ?, NULL, 1)"
                      params:@[@(nextId), claimNo, @(policyId), @(PIClaimIntValue(policy, @"customer_id")), lossDate, today, cause, text, @(reserve), actor, now, now]
                       error:e];
    if (!inserted) {
      return NO;
    }
    if (reserve > 0 && !PIClaimReserveHistory(db, nextId, reserve, @"Initial reserve at filing", actor, e)) {
      return NO;
    }
    if (!PIClaimActivity(db, nextId, @"STATUS", @"Claim filed", actor, e)) {
      return NO;
    }
    NSString *detail = [NSString stringWithFormat:@"policy_id=%@ cause=%@", PIClaimIdText(policyId), cause];
    if (!PIClaimAudit(db, ctx, @"CLAIM_FILE", @"CLAIM", PIClaimIdText(nextId), detail, e)) {
      return NO;
    }
    claim = PIClaimRowForId(db, nextId, e);
    return claim != nil;
  } error:error];
  return ok ? claim : nil;
}

// Lists claims, optionally by status, newest first, bounded by the search limit.
- (NSArray *)searchClaimsWithStatus:(NSString *)status context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_READ, error)) {
    return nil;
  }
  if (status != nil && ![PIClaimStatusList() containsObject:status]) {
    PIClaimSetError(error, PIErrorValidation, @"Unknown claim status.");
    return nil;
  }
  id statusParam = [NSNull null];
  if (status != nil) {
    statusParam = status;
  }
  return [_db query:@"SELECT * FROM claims WHERE (? IS NULL OR status = ?) ORDER BY id DESC LIMIT ?"
             params:@[statusParam, statusParam, @(_config.searchLimit)]
              error:error];
}

// Returns one claim row by id.
- (NSDictionary *)claimById:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_READ, error)) {
    return nil;
  }
  return PIClaimRowForId(_db, claimId, error);
}

// Assigns an active ADJUSTER or SUPERVISOR to an OPEN or FRAUD_REVIEW claim.
- (BOOL)assignClaimId:(int64_t)claimId toUsername:(NSString *)username context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return NO;
  }
  NSString *assignee = PIClaimTrim(username);
  if (assignee.length == 0) {
    PIClaimSetError(error, PIErrorValidation, @"Assignee is required.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    NSString *status = PIClaimStringValue(claim, @"status");
    if (![status isEqualToString:@"OPEN"] && ![status isEqualToString:@"FRAUD_REVIEW"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Only OPEN or FRAUD_REVIEW claims can be assigned.");
      return NO;
    }
    NSArray *users = [db query:@"SELECT role, active FROM users WHERE username = ?" params:@[assignee] error:e];
    if (users == nil) {
      return NO;
    }
    if (users.count == 0) {
      PIClaimSetError(e, PIErrorNotFound, @"Assignee does not exist.");
      return NO;
    }
    NSString *role = PIClaimStringValue(users[0], @"role");
    BOOL roleAllowed = [role isEqualToString:@"ADJUSTER"] || [role isEqualToString:@"SUPERVISOR"];
    if (!roleAllowed || PIClaimIntValue(users[0], @"active") != 1) {
      PIClaimSetError(e, PIErrorValidation, @"Assignee must be an active adjuster or supervisor.");
      return NO;
    }
    if (![db run:@"UPDATE claims SET assigned_to = ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[assignee, PITimestampNowString(), @(claimId)] error:e]) {
      return NO;
    }
    if (!PIClaimActivity(db, claimId, @"ASSIGNMENT", [NSString stringWithFormat:@"Assigned to %@", assignee], ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_ASSIGN", @"CLAIM", PIClaimIdText(claimId), [NSString stringWithFormat:@"assignee=%@", assignee], e);
  } error:error];
}

// Sets the outstanding reserve; must cover pending payments and stay within building plus contents limits.
- (BOOL)setReserveCents:(int64_t)cents claimId:(int64_t)claimId reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return NO;
  }
  NSString *why = PIClaimTrim(reason);
  if (cents < 0 || why.length == 0 || why.length > PI_CLAIM_TEXT_MAX) {
    PIClaimSetError(error, PIErrorValidation, @"Reserve must be zero or more and the reason is required.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    if (![PIClaimStringValue(claim, @"status") isEqualToString:@"OPEN"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Reserves can only change on OPEN claims.");
      return NO;
    }
    NSDictionary *policy = PIClaimPolicyRow(db, PIClaimIntValue(claim, @"policy_id"), e);
    if (policy == nil) {
      return NO;
    }
    int64_t limit = PIClaimIntValue(policy, @"building_limit_cents") + PIClaimIntValue(policy, @"contents_limit_cents");
    if (cents > limit) {
      PIClaimSetError(e, PIErrorValidation, @"Reserve exceeds the policy building and contents limits.");
      return NO;
    }
    int64_t pending = 0;
    if (!PIClaimPending(db, claimId, &pending, e)) {
      return NO;
    }
    if (cents < pending) {
      PIClaimSetError(e, PIErrorValidation, @"Reserve cannot be below pending payments.");
      return NO;
    }
    if (![db run:@"UPDATE claims SET reserve_cents = ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[@(cents), PITimestampNowString(), @(claimId)] error:e]) {
      return NO;
    }
    if (!PIClaimReserveHistory(db, claimId, cents, why, ctx.username, e)) {
      return NO;
    }
    NSString *note = [NSString stringWithFormat:@"Reserve set to %@: %@", PIMoneyFormatCents(cents), why];
    if (!PIClaimActivity(db, claimId, @"RESERVE", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_RESERVE", @"CLAIM", PIClaimIdText(claimId), [NSString stringWithFormat:@"reserve_cents=%lld", (long long)cents], e);
  } error:error];
}

// Appends a NOTE activity to the claim.
- (BOOL)addNoteClaimId:(int64_t)claimId text:(NSString *)text context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return NO;
  }
  NSString *note = PIClaimTrim(text);
  if (note.length == 0 || note.length > PI_CLAIM_NOTE_MAX) {
    PIClaimSetError(error, PIErrorValidation, @"Note must be between 1 and 2000 characters.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    if (PIClaimRowForId(db, claimId, e) == nil) {
      return NO;
    }
    if (!PIClaimActivity(db, claimId, @"NOTE", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_NOTE", @"CLAIM", PIClaimIdText(claimId), @"note added", e);
  } error:error];
}

// Creates a PENDING_APPROVAL payment when pending plus the new amount fits the reserve; returns the payment id.
- (NSInteger)requestPaymentClaimId:(int64_t)claimId payee:(NSString *)payee cents:(int64_t)cents context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_PAYMENT_REQUEST, error)) {
    return 0;
  }
  NSString *name = PIClaimTrim(payee);
  if (name.length == 0 || name.length > PI_CLAIM_PAYEE_MAX || cents <= 0) {
    PIClaimSetError(error, PIErrorValidation, @"Payee and a positive amount are required.");
    return 0;
  }
  PIDatabase *db = _db;
  __block int64_t paymentId = 0;
  BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    if (![PIClaimStringValue(claim, @"status") isEqualToString:@"OPEN"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Payments can only be requested on OPEN claims.");
      return NO;
    }
    int64_t reserve = PIClaimIntValue(claim, @"reserve_cents");
    if (cents > reserve) {
      PIClaimSetError(e, PIErrorValidation, @"Payment exceeds the claim reserve.");
      return NO;
    }
    int64_t pending = 0;
    if (!PIClaimPending(db, claimId, &pending, e)) {
      return NO;
    }
    if (pending + cents > reserve) {
      PIClaimSetError(e, PIErrorValidation, @"Pending payments plus this request exceed the reserve.");
      return NO;
    }
    NSString *now = PITimestampNowString();
    if (![db run:@"INSERT INTO claim_payments (claim_id, payee, amount_cents, status, requested_by, approved_by, created_at, decided_at, paid_at) VALUES (?, ?, ?, 'PENDING_APPROVAL', ?, NULL, ?, NULL, NULL)"
          params:@[@(claimId), name, @(cents), ctx.username, now]
           error:e]) {
      return NO;
    }
    paymentId = [db lastInsertRowId];
    NSString *note = [NSString stringWithFormat:@"Payment of %@ requested to %@", PIMoneyFormatCents(cents), name];
    if (!PIClaimActivity(db, claimId, @"PAYMENT", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"PAYMENT_REQUEST", @"CLAIM_PAYMENT", PIClaimIdText(paymentId), [NSString stringWithFormat:@"claim_id=%@ amount_cents=%lld", PIClaimIdText(claimId), (long long)cents], e);
  } error:error];
  return ok ? (NSInteger)paymentId : 0;
}

// Approves (PAID, paid and reserve bookkeeping in one transaction) or rejects a pending payment.
- (BOOL)decidePaymentId:(int64_t)paymentId approve:(BOOL)approve context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_PAYMENT_APPROVE, error)) {
    return NO;
  }
  PIDatabase *db = _db;
  PIConfig *config = _config;
  NSString *action = approve ? @"PAYMENT_APPROVE" : @"PAYMENT_REJECT";
  NSString *entityId = PIClaimIdText(paymentId);
  NSString *now = PITimestampNowString();
  __block NSString *denial = nil;
  BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
    NSArray *rows = [db query:@"SELECT * FROM claim_payments WHERE id = ?" params:@[@(paymentId)] error:e];
    if (rows == nil) {
      return NO;
    }
    if (rows.count == 0) {
      PIClaimSetError(e, PIErrorNotFound, @"Payment not found.");
      return NO;
    }
    NSDictionary *payment = rows[0];
    if (![PIClaimStringValue(payment, @"status") isEqualToString:@"PENDING_APPROVAL"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Payment has already been decided.");
      return NO;
    }
    if ([PIClaimStringValue(payment, @"requested_by") isEqualToString:ctx.username]) {
      denial = @"Requester attempted to decide own payment.";
      PIClaimSetError(e, PIErrorPermissionDenied, @"The requester cannot decide their own payment.");
      return NO;
    }
    if (PIClaimIntValue(payment, @"amount_cents") >= config.highValuePaymentCents && ![ctx.role isEqualToString:@"ADMIN"]) {
      denial = @"High-value payment decided without ADMIN role.";
      PIClaimSetError(e, PIErrorPermissionDenied, @"Payments at or above the high-value threshold need an ADMIN approver.");
      return NO;
    }
    if (!approve) {
      if (![db run:@"UPDATE claim_payments SET status = 'REJECTED', approved_by = ?, decided_at = ? WHERE id = ?" params:@[ctx.username, now, @(paymentId)] error:e]) {
        return NO;
      }
      return PIClaimAudit(db, ctx, action, @"CLAIM_PAYMENT", entityId, @"Payment rejected", e);
    }
    int64_t claimId = PIClaimIntValue(payment, @"claim_id");
    int64_t amount = PIClaimIntValue(payment, @"amount_cents");
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    if (![PIClaimStringValue(claim, @"status") isEqualToString:@"OPEN"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Only payments on OPEN claims can be approved.");
      return NO;
    }
    int64_t reserve = PIClaimIntValue(claim, @"reserve_cents");
    if (reserve < amount) {
      PIClaimSetError(e, PIErrorValidation, @"Reserve is below the payment amount.");
      return NO;
    }
    if (![db run:@"UPDATE claim_payments SET status = 'PAID', approved_by = ?, decided_at = ?, paid_at = ? WHERE id = ?" params:@[ctx.username, now, now, @(paymentId)] error:e]) {
      return NO;
    }
    if (![db run:@"UPDATE claims SET paid_cents = paid_cents + ?, reserve_cents = reserve_cents - ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[@(amount), @(amount), now, @(claimId)] error:e]) {
      return NO;
    }
    if (!PIClaimReserveHistory(db, claimId, reserve - amount, [NSString stringWithFormat:@"Payment %@ paid", entityId], ctx.username, e)) {
      return NO;
    }
    NSString *note = [NSString stringWithFormat:@"Paid %@ to %@", PIMoneyFormatCents(amount), PIClaimStringValue(payment, @"payee")];
    if (!PIClaimActivity(db, claimId, @"PAYMENT", note, ctx.username, e)) {
      return NO;
    }
    NSString *detail = [NSString stringWithFormat:@"claim_id=%@ amount_cents=%lld", PIClaimIdText(claimId), (long long)amount];
    return PIClaimAudit(db, ctx, action, @"CLAIM_PAYMENT", entityId, detail, e);
  } error:error];
  if (!ok && denial != nil) {
    PIClaimDeny(db, ctx, action, @"CLAIM_PAYMENT", entityId, denial);
  }
  return ok;
}

// Records a recovery; total recoveries may not exceed the amount paid on the claim.
- (BOOL)recordRecoveryClaimId:(int64_t)claimId cents:(int64_t)cents source:(NSString *)source context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return NO;
  }
  NSString *from = PIClaimTrim(source);
  if (cents <= 0 || from.length == 0 || from.length > PI_CLAIM_TEXT_MAX) {
    PIClaimSetError(error, PIErrorValidation, @"Recovery needs a positive amount and a source.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    if (PIClaimIntValue(claim, @"recovery_cents") + cents > PIClaimIntValue(claim, @"paid_cents")) {
      PIClaimSetError(e, PIErrorValidation, @"Recoveries cannot exceed the amount paid on the claim.");
      return NO;
    }
    NSString *now = PITimestampNowString();
    if (![db run:@"INSERT INTO claim_recoveries (claim_id, amount_cents, source, received_at, created_by) VALUES (?, ?, ?, ?, ?)"
          params:@[@(claimId), @(cents), from, now, ctx.username]
           error:e]) {
      return NO;
    }
    if (![db run:@"UPDATE claims SET recovery_cents = recovery_cents + ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[@(cents), now, @(claimId)] error:e]) {
      return NO;
    }
    NSString *note = [NSString stringWithFormat:@"Recovery %@ from %@", PIMoneyFormatCents(cents), from];
    if (!PIClaimActivity(db, claimId, @"SUBROGATION", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_RECOVERY", @"CLAIM", PIClaimIdText(claimId), [NSString stringWithFormat:@"amount_cents=%lld", (long long)cents], e);
  } error:error];
}

// Moves subrogation along NONE -> OPEN -> RECOVERED or CLOSED.
- (BOOL)setSubrogationClaimId:(int64_t)claimId status:(NSString *)status context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return NO;
  }
  NSArray *states = @[@"NONE", @"OPEN", @"RECOVERED", @"CLOSED"];
  if (![states containsObject:status]) {
    PIClaimSetError(error, PIErrorValidation, @"Unknown subrogation status.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    NSString *current = PIClaimStringValue(claim, @"subrogation_status");
    if (!PIClaimSubrogationAllowed(current, status)) {
      PIClaimSetError(e, PIErrorInvalidTransition, [NSString stringWithFormat:@"Subrogation cannot move from %@ to %@.", current, status]);
      return NO;
    }
    if (![db run:@"UPDATE claims SET subrogation_status = ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[status, PITimestampNowString(), @(claimId)] error:e]) {
      return NO;
    }
    NSString *note = [NSString stringWithFormat:@"Subrogation %@ -> %@", current, status];
    if (!PIClaimActivity(db, claimId, @"SUBROGATION", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_SUBROGATION", @"CLAIM", PIClaimIdText(claimId), note, e);
  } error:error];
}

// Stores a 0-100 fraud score; an OPEN claim scoring 60 or more moves to FRAUD_REVIEW.
- (BOOL)setFraudScoreClaimId:(int64_t)claimId score:(NSInteger)score context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_FRAUD, error)) {
    return NO;
  }
  if (score < 0 || score > 100) {
    PIClaimSetError(error, PIErrorValidation, @"Fraud score must be between 0 and 100.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    NSString *current = PIClaimStringValue(claim, @"status");
    BOOL isOpen = [current isEqualToString:@"OPEN"];
    if (!isOpen && ![current isEqualToString:@"FRAUD_REVIEW"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Fraud scores apply only to OPEN or FRAUD_REVIEW claims.");
      return NO;
    }
    NSString *next = (isOpen && score >= PI_CLAIM_FRAUD_THRESHOLD) ? @"FRAUD_REVIEW" : current;
    if (![db run:@"UPDATE claims SET fraud_score = ?, status = ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[@(score), next, PITimestampNowString(), @(claimId)] error:e]) {
      return NO;
    }
    NSString *note = [NSString stringWithFormat:@"Fraud score %ld recorded; status %@", (long)score, next];
    if (!PIClaimActivity(db, claimId, @"FRAUD", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_FRAUD_SCORE", @"CLAIM", PIClaimIdText(claimId), note, e);
  } error:error];
}

// Ends fraud review: clear reopens the claim; otherwise it is DENIED, pending payments rejected and reserve released.
- (BOOL)decideFraudClaimId:(int64_t)claimId clear:(BOOL)clear context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_FRAUD, error)) {
    return NO;
  }
  PIDatabase *db = _db;
  NSString *now = PITimestampNowString();
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    if (![PIClaimStringValue(claim, @"status") isEqualToString:@"FRAUD_REVIEW"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Only claims in FRAUD_REVIEW can be decided.");
      return NO;
    }
    NSString *entityId = PIClaimIdText(claimId);
    if (clear) {
      if (![db run:@"UPDATE claims SET status = 'OPEN', updated_at = ?, version = version + 1 WHERE id = ?" params:@[now, @(claimId)] error:e]) {
        return NO;
      }
      if (!PIClaimActivity(db, claimId, @"FRAUD", @"Fraud review cleared; claim reopened", ctx.username, e)) {
        return NO;
      }
      return PIClaimAudit(db, ctx, @"CLAIM_FRAUD_DECIDE", @"CLAIM", entityId, @"cleared", e);
    }
    if (![db run:@"UPDATE claim_payments SET status = 'REJECTED', decided_at = ? WHERE claim_id = ? AND status = 'PENDING_APPROVAL'" params:@[now, @(claimId)] error:e]) {
      return NO;
    }
    if (![db run:@"UPDATE claims SET status = 'DENIED', reserve_cents = 0, closed_at = ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[now, now, @(claimId)] error:e]) {
      return NO;
    }
    if (!PIClaimReserveHistory(db, claimId, 0, @"Claim denied after fraud review", ctx.username, e)) {
      return NO;
    }
    NSString *note = [NSString stringWithFormat:@"Claim denied after fraud review; reserve %@ released", PIMoneyFormatCents(PIClaimIntValue(claim, @"reserve_cents"))];
    if (!PIClaimActivity(db, claimId, @"FRAUD", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_FRAUD_DECIDE", @"CLAIM", entityId, @"denied", e);
  } error:error];
}

// Settles an OPEN claim with no pending payments and releases the reserve.
- (BOOL)settleClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    if (![PIClaimStringValue(claim, @"status") isEqualToString:@"OPEN"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Only OPEN claims can be settled.");
      return NO;
    }
    int64_t pending = 0;
    if (!PIClaimPending(db, claimId, &pending, e)) {
      return NO;
    }
    if (pending > 0) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Payments are still pending approval.");
      return NO;
    }
    int64_t released = PIClaimIntValue(claim, @"reserve_cents");
    if (![db run:@"UPDATE claims SET status = 'SETTLED', reserve_cents = 0, updated_at = ?, version = version + 1 WHERE id = ?" params:@[PITimestampNowString(), @(claimId)] error:e]) {
      return NO;
    }
    if (!PIClaimReserveHistory(db, claimId, 0, @"Reserve released at settlement", ctx.username, e)) {
      return NO;
    }
    NSString *note = [NSString stringWithFormat:@"Claim settled; reserve %@ released", PIMoneyFormatCents(released)];
    if (!PIClaimActivity(db, claimId, @"STATUS", note, ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_SETTLE", @"CLAIM", PIClaimIdText(claimId), note, e);
  } error:error];
}

// Closes a SETTLED claim.
- (BOOL)closeClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_WRITE, error)) {
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *claim = PIClaimRowForId(db, claimId, e);
    if (claim == nil) {
      return NO;
    }
    if (![PIClaimStringValue(claim, @"status") isEqualToString:@"SETTLED"]) {
      PIClaimSetError(e, PIErrorInvalidTransition, @"Only SETTLED claims can be closed.");
      return NO;
    }
    NSString *now = PITimestampNowString();
    if (![db run:@"UPDATE claims SET status = 'CLOSED', closed_at = ?, updated_at = ?, version = version + 1 WHERE id = ?" params:@[now, now, @(claimId)] error:e]) {
      return NO;
    }
    if (!PIClaimActivity(db, claimId, @"STATUS", @"Claim closed", ctx.username, e)) {
      return NO;
    }
    return PIClaimAudit(db, ctx, @"CLAIM_CLOSE", @"CLAIM", PIClaimIdText(claimId), @"closed", e);
  } error:error];
}

// Lists the most recent activity rows for a claim, bounded by the search limit.
- (NSArray *)activitiesForClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIClaimAllowed(_db, ctx, PI_PERM_CLAIM_READ, error)) {
    return nil;
  }
  if (PIClaimRowForId(_db, claimId, error) == nil) {
    return nil;
  }
  return [_db query:@"SELECT * FROM claim_activities WHERE claim_id = ? ORDER BY id DESC LIMIT ?"
             params:@[@(claimId), @(_config.searchLimit)]
              error:error];
}

@end
