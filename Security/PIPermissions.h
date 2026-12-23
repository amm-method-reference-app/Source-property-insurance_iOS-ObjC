#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIContext.h"

extern NSString *const PI_PERM_CUSTOMER_READ, *const PI_PERM_CUSTOMER_WRITE;
extern NSString *const PI_PERM_POLICY_READ, *const PI_PERM_POLICY_WRITE;
extern NSString *const PI_PERM_UNDERWRITE;          // referral decisions, moratoriums
extern NSString *const PI_PERM_CLAIM_READ, *const PI_PERM_CLAIM_WRITE;
extern NSString *const PI_PERM_CLAIM_FRAUD;         // fraud review decisions
extern NSString *const PI_PERM_PAYMENT_REQUEST, *const PI_PERM_PAYMENT_APPROVE;
extern NSString *const PI_PERM_BILLING_READ, *const PI_PERM_BILLING_WRITE;
extern NSString *const PI_PERM_REFUND_APPROVE;
extern NSString *const PI_PERM_REINSURANCE;
extern NSString *const PI_PERM_DOCUMENT;
extern NSString *const PI_PERM_REPORT;
extern NSString *const PI_PERM_ADMIN;               // users, roles, lookups, config
extern NSString *const PI_PERM_AUDIT_READ;
extern NSString *const PI_PERM_JOB_RUN;

/// Static role-to-permission matrix (CONTRACT_DECISIONS).
@interface PIPermissions : NSObject
/// Returns YES when the role grants the permission; unknown roles or permissions grant nothing.
+ (BOOL)role:(NSString *)role grants:(NSString *)permission;
/// Returns every role name in the system.
+ (NSArray<NSString *> *)allRoles;
@end

/// Returns YES when ctx may use the permission. On denial writes a DENIED audit row (best effort),
/// sets PIErrorPermissionDenied and returns NO. Call it before opening a transaction so the denial row
/// survives a later rollback of the caller's work.
BOOL PIRequirePermission(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error);
