#import "PIPermissions.h"
#import "../Core/PIError.h"
#import "../Services/PIAuditService.h"

NSString *const PI_PERM_CUSTOMER_READ = @"PI_PERM_CUSTOMER_READ";
NSString *const PI_PERM_CUSTOMER_WRITE = @"PI_PERM_CUSTOMER_WRITE";
NSString *const PI_PERM_POLICY_READ = @"PI_PERM_POLICY_READ";
NSString *const PI_PERM_POLICY_WRITE = @"PI_PERM_POLICY_WRITE";
NSString *const PI_PERM_UNDERWRITE = @"PI_PERM_UNDERWRITE";
NSString *const PI_PERM_CLAIM_READ = @"PI_PERM_CLAIM_READ";
NSString *const PI_PERM_CLAIM_WRITE = @"PI_PERM_CLAIM_WRITE";
NSString *const PI_PERM_CLAIM_FRAUD = @"PI_PERM_CLAIM_FRAUD";
NSString *const PI_PERM_PAYMENT_REQUEST = @"PI_PERM_PAYMENT_REQUEST";
NSString *const PI_PERM_PAYMENT_APPROVE = @"PI_PERM_PAYMENT_APPROVE";
NSString *const PI_PERM_BILLING_READ = @"PI_PERM_BILLING_READ";
NSString *const PI_PERM_BILLING_WRITE = @"PI_PERM_BILLING_WRITE";
NSString *const PI_PERM_REFUND_APPROVE = @"PI_PERM_REFUND_APPROVE";
NSString *const PI_PERM_REINSURANCE = @"PI_PERM_REINSURANCE";
NSString *const PI_PERM_DOCUMENT = @"PI_PERM_DOCUMENT";
NSString *const PI_PERM_REPORT = @"PI_PERM_REPORT";
NSString *const PI_PERM_ADMIN = @"PI_PERM_ADMIN";
NSString *const PI_PERM_AUDIT_READ = @"PI_PERM_AUDIT_READ";
NSString *const PI_PERM_JOB_RUN = @"PI_PERM_JOB_RUN";

// Role name constants used in the matrix below.
static NSString *const PIRoleAdmin = @"ADMIN";
static NSString *const PIRoleUnderwriter = @"UNDERWRITER";
static NSString *const PIRoleAdjuster = @"ADJUSTER";
static NSString *const PIRoleBilling = @"BILLING";
static NSString *const PIRoleSupervisor = @"SUPERVISOR";
static NSString *const PIRoleAuditor = @"AUDITOR";
static NSString *const PIRoleAgent = @"AGENT";

// Returns the permission-to-roles matrix, built once.
static NSDictionary<NSString *, NSArray<NSString *> *> *PIPermissionMatrix(void)
{
  static NSDictionary *matrix = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    matrix = @{
      PI_PERM_CUSTOMER_READ: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleAdjuster, PIRoleBilling, PIRoleSupervisor, PIRoleAuditor, PIRoleAgent],
      PI_PERM_CUSTOMER_WRITE: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleAgent],
      PI_PERM_POLICY_READ: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleAdjuster, PIRoleBilling, PIRoleSupervisor, PIRoleAuditor, PIRoleAgent],
      PI_PERM_POLICY_WRITE: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleAgent],
      PI_PERM_UNDERWRITE: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleSupervisor],
      PI_PERM_CLAIM_READ: @[PIRoleAdmin, PIRoleAdjuster, PIRoleSupervisor, PIRoleAuditor],
      PI_PERM_CLAIM_WRITE: @[PIRoleAdmin, PIRoleAdjuster, PIRoleSupervisor],
      PI_PERM_CLAIM_FRAUD: @[PIRoleAdmin, PIRoleSupervisor, PIRoleAdjuster],
      PI_PERM_PAYMENT_REQUEST: @[PIRoleAdmin, PIRoleAdjuster, PIRoleSupervisor],
      PI_PERM_PAYMENT_APPROVE: @[PIRoleAdmin, PIRoleSupervisor],
      PI_PERM_BILLING_READ: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleBilling, PIRoleSupervisor, PIRoleAuditor, PIRoleAgent],
      PI_PERM_BILLING_WRITE: @[PIRoleAdmin, PIRoleBilling],
      PI_PERM_REFUND_APPROVE: @[PIRoleAdmin, PIRoleSupervisor],
      PI_PERM_REINSURANCE: @[PIRoleAdmin, PIRoleUnderwriter],
      PI_PERM_DOCUMENT: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleAdjuster, PIRoleBilling, PIRoleSupervisor, PIRoleAgent],
      PI_PERM_REPORT: @[PIRoleAdmin, PIRoleUnderwriter, PIRoleAdjuster, PIRoleBilling, PIRoleSupervisor, PIRoleAuditor],
      PI_PERM_ADMIN: @[PIRoleAdmin],
      PI_PERM_AUDIT_READ: @[PIRoleAdmin, PIRoleAuditor, PIRoleSupervisor],
      PI_PERM_JOB_RUN: @[PIRoleAdmin, PIRoleSupervisor]
    };
  });
  return matrix;
}

@implementation PIPermissions

+ (BOOL)role:(NSString *)role grants:(NSString *)permission
{
  if (role.length == 0 || permission.length == 0) {
    return NO;
  }
  NSArray *roles = PIPermissionMatrix()[permission];
  return [roles containsObject:role];
}

+ (NSArray<NSString *> *)allRoles
{
  return @[PIRoleAdmin, PIRoleUnderwriter, PIRoleAdjuster, PIRoleBilling, PIRoleSupervisor, PIRoleAuditor, PIRoleAgent];
}

@end

BOOL PIRequirePermission(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error)
{
  if (ctx != nil && [PIPermissions role:ctx.role grants:permission]) {
    return YES;
  }
  // Best-effort denial audit: a failure here must not change the outcome of the check.
  if (db != nil) {
    NSString *actor = (ctx.username.length > 0) ? ctx.username : @"anonymous";
    NSString *detail = [NSString stringWithFormat:@"Permission %@ denied for role %@.",
                        permission ? permission : @"(none)",
                        (ctx.role.length > 0) ? ctx.role : @"(none)"];
    NSError *auditError = nil;
    (void)PIAuditWrite(db, actor, @"ACCESS", @"PERMISSION", permission ? permission : @"", @"DENIED", detail, &auditError);
  }
  if (error) {
    *error = PIMakeError(PIErrorPermissionDenied, @"You do not have permission to do that.");
  }
  return NO;
}
