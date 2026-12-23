#import "PIBillingService.h"
#import "PIAuditService.h"
#import "../Security/PIPermissions.h"
#import "../Core/PIError.h"
#import "../Core/PIMoney.h"
#import "../Core/PIDates.h"

#define PI_BILLING_REF_MAX 60
#define PI_BILLING_REASON_MAX 500
#define PI_BILLING_MAX_INSTALLMENTS 12
#define PI_BILLING_MIN_INSTALLMENTS 2

#pragma mark - Private helpers

static void PIBillingSetError(NSError **error, PIErrorCode code, NSString *message) {
  if (error) {
    *error = PIMakeError(code, message);
  }
}

static NSString *PIBillingTrim(id value) {
  if (![value isKindOfClass:[NSString class]]) {
    return nil;
  }
  return [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static int64_t PIBillingInt(NSDictionary *row, NSString *key) {
  id value = row[key];
  if ([value isKindOfClass:[NSNumber class]]) {
    return [(NSNumber *)value longLongValue];
  }
  return 0;
}

static NSString *PIBillingString(NSDictionary *row, NSString *key) {
  id value = row[key];
  if ([value isKindOfClass:[NSString class]]) {
    return (NSString *)value;
  }
  return nil;
}

static NSString *PIBillingIdText(int64_t value) {
  return [NSString stringWithFormat:@"%lld", (long long)value];
}

// Permission gate: nil context is refused before any database work.
static BOOL PIBillingAllowed(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error) {
  if (ctx == nil) {
    PIBillingSetError(error, PIErrorAuthentication, @"Sign in is required.");
    return NO;
  }
  return PIRequirePermission(db, ctx, permission, error);
}

static BOOL PIBillingScalar(PIDatabase *db, NSString *sql, NSArray *params, int64_t *out, NSError **error) {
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

static BOOL PIBillingAudit(PIDatabase *db, PIContext *ctx, NSString *action, NSString *entityType, NSString *entityId, NSString *detail, NSError **error) {
  return PIAuditWrite(db, ctx.username, action, entityType, entityId, @"SUCCESS", detail, error);
}

static NSDictionary *PIBillingPolicyRow(PIDatabase *db, int64_t policyId, NSError **error) {
  NSArray *rows = [db query:@"SELECT * FROM policies WHERE id = ?" params:@[@(policyId)] error:error];
  if (rows == nil) {
    return nil;
  }
  if (rows.count == 0) {
    PIBillingSetError(error, PIErrorNotFound, @"Policy not found.");
    return nil;
  }
  return rows[0];
}

static NSDictionary *PIBillingInvoiceRow(PIDatabase *db, int64_t invoiceId, NSError **error) {
  NSArray *rows = [db query:@"SELECT * FROM invoices WHERE id = ?" params:@[@(invoiceId)] error:error];
  if (rows == nil) {
    return nil;
  }
  if (rows.count == 0) {
    PIBillingSetError(error, PIErrorNotFound, @"Invoice not found.");
    return nil;
  }
  return rows[0];
}

// Inserts an invoice with an explicit id so the INV-<id> number is known before the insert.
static BOOL PIBillingInsertInvoice(PIDatabase *db, int64_t invoiceId, int64_t policyId, int64_t cents, NSString *due, NSString *status, NSError **error) {
  NSString *number = [NSString stringWithFormat:@"INV-%06lld", (long long)invoiceId];
  return [db run:@"INSERT INTO invoices (id, invoice_no, policy_id, amount_cents, paid_cents, due_date, status, created_at) VALUES (?, ?, ?, ?, 0, ?, ?, ?)"
          params:@[@(invoiceId), number, @(policyId), @(cents), due, status, PITimestampNowString()]
           error:error];
}

// Splits the premium into n installments: ceil(premium / n) each, remainder on the last one.
// Returns NO when the last installment would not be positive.
static BOOL PIBillingSplit(int64_t premium, NSInteger n, int64_t *perOut, int64_t *lastOut) {
  if (n < PI_BILLING_MIN_INSTALLMENTS || n > PI_BILLING_MAX_INSTALLMENTS) {
    return NO;
  }
  int64_t per = (premium + n - 1) / n;
  int64_t last = premium - per * (n - 1);
  if (per <= 0 || last <= 0) {
    return NO;
  }
  *perOut = per;
  *lastOut = last;
  return YES;
}

#pragma mark - PIBillingService

@interface PIBillingService () {
  PIDatabase *_db;
  PIConfig *_config;
}
@end

@implementation PIBillingService

// Stores the database and config; a nil config falls back to defaults.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config {
  self = [super init];
  if (self) {
    _db = db;
    _config = config ? config : [PIConfig defaultConfig];
  }
  return self;
}

// Creates an OPEN invoice on an ACTIVE policy; the invoice number is INV-<id>.
- (NSDictionary *)createInvoiceForPolicyId:(int64_t)policyId amountCents:(int64_t)cents dueDate:(NSString *)due context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_WRITE, error)) {
    return nil;
  }
  if (cents <= 0 || due == nil || !PIDateIsValid(due)) {
    PIBillingSetError(error, PIErrorValidation, @"Invoice needs a positive amount and a valid due date.");
    return nil;
  }
  PIDatabase *db = _db;
  __block NSDictionary *invoice = nil;
  BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *policy = PIBillingPolicyRow(db, policyId, e);
    if (policy == nil) {
      return NO;
    }
    if (![PIBillingString(policy, @"status") isEqualToString:@"ACTIVE"]) {
      PIBillingSetError(e, PIErrorInvalidTransition, @"Invoices can only be created on ACTIVE policies.");
      return NO;
    }
    int64_t nextId = 0;
    if (!PIBillingScalar(db, @"SELECT COALESCE(MAX(id), 0) + 1 FROM invoices", @[], &nextId, e)) {
      return NO;
    }
    if (!PIBillingInsertInvoice(db, nextId, policyId, cents, due, @"OPEN", e)) {
      return NO;
    }
    if (!PIBillingAudit(db, ctx, @"INVOICE_CREATE", @"INVOICE", PIBillingIdText(nextId), [NSString stringWithFormat:@"policy_id=%@ amount_cents=%lld", PIBillingIdText(policyId), (long long)cents], e)) {
      return NO;
    }
    NSArray *rows = [db query:@"SELECT * FROM invoices WHERE id = ?" params:@[@(nextId)] error:e];
    if (rows == nil || rows.count == 0) {
      return NO;
    }
    invoice = rows[0];
    return YES;
  } error:error];
  return ok ? invoice : nil;
}

// Records a payment; rejects amounts above the outstanding balance and sets PARTIAL or PAID.
- (BOOL)recordPaymentInvoiceId:(int64_t)invoiceId amountCents:(int64_t)cents method:(NSString *)method reference:(NSString *)ref context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_WRITE, error)) {
    return NO;
  }
  NSArray *methods = @[@"CASH", @"CHECK", @"CARD", @"BANK"];
  NSString *reference = PIBillingTrim(ref);
  if (cents <= 0 || ![methods containsObject:method] || reference.length == 0 || reference.length > PI_BILLING_REF_MAX) {
    PIBillingSetError(error, PIErrorValidation, @"Payment needs a positive amount, a known method and a reference.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *invoice = PIBillingInvoiceRow(db, invoiceId, e);
    if (invoice == nil) {
      return NO;
    }
    NSString *status = PIBillingString(invoice, @"status");
    if ([status isEqualToString:@"VOID"] || [status isEqualToString:@"PAID"]) {
      PIBillingSetError(e, PIErrorInvalidTransition, @"Invoice is not open for payment.");
      return NO;
    }
    int64_t amount = PIBillingInt(invoice, @"amount_cents");
    int64_t paid = PIBillingInt(invoice, @"paid_cents");
    int64_t balance = amount - paid;
    if (cents > balance) {
      PIBillingSetError(e, PIErrorValidation, @"Payment exceeds the outstanding balance on the invoice.");
      return NO;
    }
    int64_t newPaid = paid + cents;
    NSString *newStatus = (newPaid == amount) ? @"PAID" : @"PARTIAL";
    if (![db run:@"INSERT INTO payments (invoice_id, amount_cents, method, reference, received_at, actor) VALUES (?, ?, ?, ?, ?, ?)"
          params:@[@(invoiceId), @(cents), method, reference, PITimestampNowString(), ctx.username]
           error:e]) {
      return NO;
    }
    if (![db run:@"UPDATE invoices SET paid_cents = ?, status = ? WHERE id = ?" params:@[@(newPaid), newStatus, @(invoiceId)] error:e]) {
      return NO;
    }
    NSString *detail = [NSString stringWithFormat:@"invoice_id=%@ amount_cents=%lld status=%@", PIBillingIdText(invoiceId), (long long)cents, newStatus];
    return PIBillingAudit(db, ctx, @"PAYMENT_RECORD", @"INVOICE", PIBillingIdText(invoiceId), detail, e);
  } error:error];
}

// Sums invoiced and paid cents for a policy, excluding VOID invoices.
- (NSDictionary *)balanceForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_READ, error)) {
    return nil;
  }
  if (PIBillingPolicyRow(_db, policyId, error) == nil) {
    return nil;
  }
  NSArray *rows = [_db query:@"SELECT COALESCE(SUM(amount_cents), 0) AS invoiced, COALESCE(SUM(paid_cents), 0) AS paid FROM invoices WHERE policy_id = ? AND status <> 'VOID'"
                      params:@[@(policyId)]
                       error:error];
  if (rows == nil || rows.count == 0) {
    return nil;
  }
  int64_t invoiced = PIBillingInt(rows[0], @"invoiced");
  int64_t paid = PIBillingInt(rows[0], @"paid");
  return @{
    @"invoiced_cents": @(invoiced),
    @"paid_cents": @(paid),
    @"outstanding_cents": @(invoiced - paid)
  };
}

// Requests a refund that may not exceed the premium paid less refunds already requested or made.
- (NSInteger)requestRefundPolicyId:(int64_t)policyId cents:(int64_t)cents reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_WRITE, error)) {
    return 0;
  }
  NSString *why = PIBillingTrim(reason);
  if (cents <= 0 || why.length == 0 || why.length > PI_BILLING_REASON_MAX) {
    PIBillingSetError(error, PIErrorValidation, @"Refund needs a positive amount and a reason.");
    return 0;
  }
  PIDatabase *db = _db;
  __block int64_t refundId = 0;
  BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
    if (PIBillingPolicyRow(db, policyId, e) == nil) {
      return NO;
    }
    int64_t paid = 0;
    if (!PIBillingScalar(db, @"SELECT COALESCE(SUM(p.amount_cents), 0) FROM payments p JOIN invoices i ON i.id = p.invoice_id WHERE i.policy_id = ?", @[@(policyId)], &paid, e)) {
      return NO;
    }
    int64_t committed = 0;
    if (!PIBillingScalar(db, @"SELECT COALESCE(SUM(amount_cents), 0) FROM refunds WHERE policy_id = ? AND status IN ('PENDING_APPROVAL','APPROVED','PAID')", @[@(policyId)], &committed, e)) {
      return NO;
    }
    if (committed + cents > paid) {
      PIBillingSetError(e, PIErrorValidation, @"Refund exceeds the premium paid less refunds already requested.");
      return NO;
    }
    if (![db run:@"INSERT INTO refunds (policy_id, amount_cents, reason, status, requested_by, approved_by, created_at, decided_at) VALUES (?, ?, ?, 'PENDING_APPROVAL', ?, NULL, ?, NULL)"
          params:@[@(policyId), @(cents), why, ctx.username, PITimestampNowString()]
           error:e]) {
      return NO;
    }
    refundId = [db lastInsertRowId];
    NSString *detail = [NSString stringWithFormat:@"policy_id=%@ amount_cents=%lld", PIBillingIdText(policyId), (long long)cents];
    return PIBillingAudit(db, ctx, @"REFUND_REQUEST", @"REFUND", PIBillingIdText(refundId), detail, e);
  } error:error];
  return ok ? (NSInteger)refundId : 0;
}

// Approves (APPROVED, not paid) or rejects a pending refund; requires REFUND_APPROVE and a second person.
- (BOOL)decideRefundId:(int64_t)refundId approve:(BOOL)approve context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_REFUND_APPROVE, error)) {
    return NO;
  }
  PIDatabase *db = _db;
  NSString *action = approve ? @"REFUND_APPROVE" : @"REFUND_REJECT";
  NSString *entityId = PIBillingIdText(refundId);
  __block BOOL selfDecision = NO;
  BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
    NSArray *rows = [db query:@"SELECT * FROM refunds WHERE id = ?" params:@[@(refundId)] error:e];
    if (rows == nil) {
      return NO;
    }
    if (rows.count == 0) {
      PIBillingSetError(e, PIErrorNotFound, @"Refund not found.");
      return NO;
    }
    NSDictionary *refund = rows[0];
    if (![PIBillingString(refund, @"status") isEqualToString:@"PENDING_APPROVAL"]) {
      PIBillingSetError(e, PIErrorInvalidTransition, @"Refund has already been decided.");
      return NO;
    }
    if ([PIBillingString(refund, @"requested_by") isEqualToString:ctx.username]) {
      selfDecision = YES;
      PIBillingSetError(e, PIErrorPermissionDenied, @"The requester cannot decide their own refund.");
      return NO;
    }
    NSString *now = PITimestampNowString();
    NSString *newStatus = approve ? @"APPROVED" : @"REJECTED";
    if (![db run:@"UPDATE refunds SET status = ?, approved_by = ?, decided_at = ? WHERE id = ?" params:@[newStatus, ctx.username, now, @(refundId)] error:e]) {
      return NO;
    }
    NSString *detail = [NSString stringWithFormat:@"status=%@ amount_cents=%lld", newStatus, (long long)PIBillingInt(refund, @"amount_cents")];
    return PIBillingAudit(db, ctx, action, @"REFUND", entityId, detail, e);
  } error:error];
  if (!ok && selfDecision) {
    NSError *auditError = nil;
    (void)PIAuditWrite(db, ctx.username, action, @"REFUND", entityId, @"DENIED", @"Requester attempted to decide own refund.", &auditError);
  }
  return ok;
}

// Replaces unpaid invoices with n monthly installments: ceil(premium / n) each, remainder on the last.
- (BOOL)createPaymentPlanPolicyId:(int64_t)policyId installments:(NSInteger)n startDate:(NSString *)start context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_WRITE, error)) {
    return NO;
  }
  if (n < PI_BILLING_MIN_INSTALLMENTS || n > PI_BILLING_MAX_INSTALLMENTS || start == nil || !PIDateIsValid(start)) {
    PIBillingSetError(error, PIErrorValidation, @"Installments must be 2 to 12 and the start date valid.");
    return NO;
  }
  PIDatabase *db = _db;
  return [db runInTransaction:^BOOL(NSError **e) {
    NSDictionary *policy = PIBillingPolicyRow(db, policyId, e);
    if (policy == nil) {
      return NO;
    }
    if (![PIBillingString(policy, @"status") isEqualToString:@"ACTIVE"]) {
      PIBillingSetError(e, PIErrorInvalidTransition, @"Payment plans can only be created on ACTIVE policies.");
      return NO;
    }
    int64_t premium = PIBillingInt(policy, @"premium_cents");
    int64_t per = 0;
    int64_t last = 0;
    if (!PIBillingSplit(premium, n, &per, &last)) {
      PIBillingSetError(e, PIErrorValidation, @"Premium is too small to split into that many installments.");
      return NO;
    }
    int64_t existingPlans = 0;
    if (!PIBillingScalar(db, @"SELECT COUNT(*) FROM payment_plans WHERE policy_id = ?", @[@(policyId)], &existingPlans, e)) {
      return NO;
    }
    if (existingPlans > 0) {
      PIBillingSetError(e, PIErrorConflict, @"This policy already has a payment plan.");
      return NO;
    }
    int64_t paidSoFar = 0;
    if (!PIBillingScalar(db, @"SELECT COALESCE(SUM(paid_cents), 0) FROM invoices WHERE policy_id = ? AND status <> 'VOID'", @[@(policyId)], &paidSoFar, e)) {
      return NO;
    }
    if (paidSoFar > 0) {
      PIBillingSetError(e, PIErrorConflict, @"Invoices with payments cannot be replaced by a plan.");
      return NO;
    }
    if (![db run:@"UPDATE invoices SET status = 'VOID' WHERE policy_id = ? AND status IN ('OPEN','OVERDUE')" params:@[@(policyId)] error:e]) {
      return NO;
    }
    int64_t nextId = 0;
    if (!PIBillingScalar(db, @"SELECT COALESCE(MAX(id), 0) + 1 FROM invoices", @[], &nextId, e)) {
      return NO;
    }
    NSString *now = PITimestampNowString();
    for (NSInteger i = 0; i < n; i++) {
      int64_t cents = (i == n - 1) ? last : per;
      NSString *due = PIDateAddMonths(start, i);
      if (!PIBillingInsertInvoice(db, nextId + i, policyId, cents, due, @"OPEN", e)) {
        return NO;
      }
    }
    if (![db run:@"INSERT INTO payment_plans (policy_id, installments, installment_cents, start_date, status, created_at) VALUES (?, ?, ?, ?, 'ACTIVE', ?)"
          params:@[@(policyId), @(n), @(per), start, now]
           error:e]) {
      return NO;
    }
    NSString *detail = [NSString stringWithFormat:@"policy_id=%@ installments=%ld premium_cents=%lld", PIBillingIdText(policyId), (long)n, (long long)premium];
    return PIBillingAudit(db, ctx, @"PAYMENT_PLAN_CREATE", @"POLICY", PIBillingIdText(policyId), detail, e);
  } error:error];
}

// Lists the invoices of a policy, oldest due date first, bounded by the search limit.
- (NSArray *)invoicesForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_READ, error)) {
    return nil;
  }
  if (PIBillingPolicyRow(_db, policyId, error) == nil) {
    return nil;
  }
  return [_db query:@"SELECT * FROM invoices WHERE policy_id = ? ORDER BY due_date, id LIMIT ?"
             params:@[@(policyId), @(_config.searchLimit)]
              error:error];
}

// Lists unpaid invoices (OPEN, PARTIAL or OVERDUE) due before the given date.
- (NSArray *)overdueInvoicesAsOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_READ, error)) {
    return nil;
  }
  if (date == nil || !PIDateIsValid(date)) {
    PIBillingSetError(error, PIErrorValidation, @"As-of date must be a valid YYYY-MM-DD date.");
    return nil;
  }
  return [_db query:@"SELECT * FROM invoices WHERE status IN ('OPEN','PARTIAL','OVERDUE') AND due_date < ? ORDER BY due_date, id LIMIT ?"
             params:@[date, @(_config.searchLimit)]
              error:error];
}

// Lists commission rows, newest first, bounded by the search limit.
- (NSArray *)commissionsContext:(PIContext *)ctx error:(NSError **)error {
  if (!PIBillingAllowed(_db, ctx, PI_PERM_BILLING_READ, error)) {
    return nil;
  }
  return [_db query:@"SELECT * FROM commissions ORDER BY id DESC LIMIT ?" params:@[@(_config.searchLimit)] error:error];
}

@end
