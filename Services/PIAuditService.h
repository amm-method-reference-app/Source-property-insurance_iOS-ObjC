#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIContext.h"

/// Writes one audit_log row using the current UTC timestamp; outcome must be SUCCESS, DENIED or FAILURE.
/// Callers pass only safe text: never passwords, hashes, salts or session tokens.
BOOL PIAuditWrite(PIDatabase *db, NSString *actor, NSString *action, NSString *entityType, NSString *entityId, NSString *outcome, NSString *detail, NSError **error);

/// Read access to the audit trail (requires PI_PERM_AUDIT_READ).
@interface PIAuditService : NSObject
/// Creates the service over an open database.
- (instancetype)initWithDatabase:(PIDatabase *)db;
/// Returns newest-first audit rows, filtered by optional entity type and actor (nil for no filter); limit is clamped to 1...500.
- (NSArray *)searchAuditForContext:(PIContext *)ctx entityType:(NSString *)type actor:(NSString *)actor limit:(NSInteger)limit error:(NSError **)error;
@end
