#import "PIAuditService.h"
#import "../Core/PIDates.h"
#import "../Core/PIError.h"
#import "../Security/PIPermissions.h"

/// Maximum number of characters stored in one audit detail.
static const NSUInteger PIAuditMaxDetailLength = 500;

BOOL PIAuditWrite(PIDatabase *db, NSString *actor, NSString *action, NSString *entityType, NSString *entityId, NSString *outcome, NSString *detail, NSError **error)
{
  BOOL outcomeValid = [outcome isEqualToString:@"SUCCESS"] || [outcome isEqualToString:@"DENIED"] || [outcome isEqualToString:@"FAILURE"];
  if (db == nil || actor.length == 0 || action.length == 0 || entityType.length == 0 || !outcomeValid) {
    if (error) {
      *error = PIMakeError(PIErrorValidation, @"The audit record is incomplete.");
    }
    return NO;
  }
  NSString *safeEntityId = entityId ? entityId : @"";
  NSString *safeDetail = detail ? detail : @"";
  if (safeDetail.length > PIAuditMaxDetailLength) {
    safeDetail = [safeDetail substringToIndex:PIAuditMaxDetailLength];
  }
  NSString *sql = @"INSERT INTO audit_log (occurred_at, actor, action, entity_type, entity_id, outcome, detail) VALUES (?, ?, ?, ?, ?, ?, ?)";
  NSArray *params = @[PITimestampNowString(), actor, action, entityType, safeEntityId, outcome, safeDetail];
  return [db run:sql params:params error:error];
}

@interface PIAuditService ()
@property (nonatomic, strong) PIDatabase *db;
@end

@implementation PIAuditService

- (instancetype)initWithDatabase:(PIDatabase *)db
{
  self = [super init];
  if (self) {
    _db = db;
  }
  return self;
}

- (NSArray *)searchAuditForContext:(PIContext *)ctx entityType:(NSString *)type actor:(NSString *)actor limit:(NSInteger)limit error:(NSError **)error
{
  if (!PIRequirePermission(self.db, ctx, PI_PERM_AUDIT_READ, error)) {
    return nil;
  }
  NSInteger bounded = limit;
  if (bounded < 1) {
    bounded = 1;
  }
  if (bounded > 500) {
    bounded = 500;
  }
  id typeParam = (type.length > 0) ? (id)type : (id)[NSNull null];
  id actorParam = (actor.length > 0) ? (id)actor : (id)[NSNull null];
  NSString *sql = @"SELECT id, occurred_at, actor, action, entity_type, entity_id, outcome, detail "
                  @"FROM audit_log "
                  @"WHERE (? IS NULL OR entity_type = ?) AND (? IS NULL OR actor = ?) "
                  @"ORDER BY id DESC LIMIT ?";
  NSArray *params = @[typeParam, typeParam, actorParam, actorParam, @(bounded)];
  return [self.db query:sql params:params error:error];
}

@end
