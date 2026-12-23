#import "PIWorkflowService.h"
#import "PIDatabase.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIPermissions.h"
#import "PIAuditService.h"
#import "PIDates.h"

static const NSInteger kPIWorkflowListLimit = 200;
static const NSUInteger kPIMaxTaskTitleLength = 120;
static const NSUInteger kPIMaxNotificationLength = 500;
static NSString *const kPITaskColumns = @"id, title, assigned_to, due_date, status, owner_type, owner_id, created_by, created_at";
static NSString *const kPINotificationColumns = @"id, username, message, read_flag, created_at";

// Sets the out parameter when it is provided.
static void PISetError(NSError **error, PIErrorCode code, NSString *message) {
    if (error) { *error = PIMakeError(code, message); }
}

// Trims whitespace and newlines from a user-supplied string.
static NSString *PITrimmed(NSString *text) {
    return [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

// True when the owner type is one of the three owner kinds used by tasks and documents.
static BOOL PIIsKnownOwnerType(NSString *type) {
    return [type isEqualToString:@"CUSTOMER"] || [type isEqualToString:@"POLICY"] || [type isEqualToString:@"CLAIM"];
}

// Table for an owner type; the names are code constants only.
static NSString *PITableForOwnerType(NSString *type) {
    if ([type isEqualToString:@"CUSTOMER"]) { return @"customers"; }
    if ([type isEqualToString:@"POLICY"]) { return @"policies"; }
    return @"claims";
}

// Confirms that a user exists and is active; reports NotFound otherwise.
static BOOL PIWorkflowUserIsActive(PIDatabase *db, NSString *username, NSError **error) {
    NSError *local = nil;
    int64_t count = [db scalarInt:@"SELECT COUNT(*) FROM users WHERE username = ? AND active = 1" params:@[username] error:&local];
    if (local) { if (error) { *error = local; } return NO; }
    if (count < 1) { PISetError(error, PIErrorNotFound, @"Assignee is not an active user"); return NO; }
    return YES;
}

// Confirms that the owner record exists for a task owner type.
static BOOL PIWorkflowOwnerExists(PIDatabase *db, NSString *type, int64_t ownerId, NSError **error) {
    // static-check: allow-sql-format table name comes from the fixed owner-type map, type checked by the caller
    NSString *sql = [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@ WHERE id = ?", PITableForOwnerType(type)];
    NSError *local = nil;
    int64_t count = [db scalarInt:sql params:@[@(ownerId)] error:&local];
    if (local) { if (error) { *error = local; } return NO; }
    if (count < 1) { PISetError(error, PIErrorNotFound, @"Owner record does not exist"); return NO; }
    return YES;
}

@interface PIWorkflowService ()
@property (nonatomic, strong) PIDatabase *db;
@end

@implementation PIWorkflowService

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db {
    self = [super init];
    if (self) { _db = db; }
    return self;
}

// Creates an OPEN task for an active user and returns its id.
- (NSInteger)addTaskTitle:(NSString *)title assignedTo:(NSString *)user dueDate:(NSString *)due ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_CLAIM_WRITE, error)) { return 0; }
    NSString *cleanTitle = PITrimmed(title ?: @"");
    if (cleanTitle.length == 0 || cleanTitle.length > kPIMaxTaskTitleLength) {
        PISetError(error, PIErrorValidation, @"Task title must be 1 to 120 characters");
        return 0;
    }
    if (!due || !PIDateIsValid(due)) { PISetError(error, PIErrorValidation, @"Task due date must be YYYY-MM-DD"); return 0; }
    if (!user || user.length == 0) { PISetError(error, PIErrorValidation, @"Task assignee is required"); return 0; }
    if (!PIWorkflowUserIsActive(self.db, user, error)) { return 0; }
    if (type) {
        if (!PIIsKnownOwnerType(type)) { PISetError(error, PIErrorValidation, @"Unknown task owner type"); return 0; }
        if (!PIWorkflowOwnerExists(self.db, type, ownerId, error)) { return 0; }
    }
    NSString *timestamp = PITimestampNowString();
    __block int64_t newId = 0;
    BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
        NSString *sql = @"INSERT INTO tasks (title, assigned_to, due_date, status, owner_type, owner_id, created_by, created_at) VALUES (?, ?, ?, 'OPEN', ?, ?, ?, ?)";
        id ownerTypeParam = type ? (id)type : (id)[NSNull null];
        id ownerIdParam = type ? (id)@(ownerId) : (id)[NSNull null];
        NSArray *params = @[cleanTitle, user, due, ownerTypeParam, ownerIdParam, ctx.username, timestamp];
        if (![self.db run:sql params:params error:e]) { return NO; }
        newId = [self.db lastInsertRowId];
        NSString *entityId = [NSString stringWithFormat:@"%lld", (long long)newId];
        return PIAuditWrite(self.db, ctx.username, @"TASK_CREATE", @"TASK", entityId, @"SUCCESS", [NSString stringWithFormat:@"assignee=%@", user], e);
    } error:error];
    return ok ? (NSInteger)newId : 0;
}

// Marks a task DONE; only the assignee or an ADMIN may complete it.
- (BOOL)completeTaskId:(int64_t)taskId context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_CUSTOMER_READ, error)) { return NO; }
    NSError *local = nil;
    NSArray *rows = [self.db query:@"SELECT assigned_to, status FROM tasks WHERE id = ?" params:@[@(taskId)] error:&local];
    if (!rows) { if (error) { *error = local; } return NO; }
    if (rows.count == 0) { PISetError(error, PIErrorNotFound, @"Task not found"); return NO; }
    NSDictionary *row = rows[0];
    NSString *entityId = [NSString stringWithFormat:@"%lld", (long long)taskId];
    BOOL isAssignee = [row[@"assigned_to"] isEqualToString:ctx.username];
    BOOL isAdmin = [ctx.role isEqualToString:@"ADMIN"];
    if (!isAssignee && !isAdmin) {
        NSError *auditError = nil;
        PIAuditWrite(self.db, ctx.username, @"TASK_COMPLETE", @"TASK", entityId, @"DENIED", @"not the assignee", &auditError);
        PISetError(error, PIErrorPermissionDenied, @"Only the assignee or an administrator can complete this task");
        return NO;
    }
    if (![row[@"status"] isEqualToString:@"OPEN"]) {
        PISetError(error, PIErrorInvalidTransition, @"Task is already complete");
        return NO;
    }
    return [self.db runInTransaction:^BOOL(NSError **e) {
        if (![self.db run:@"UPDATE tasks SET status = 'DONE' WHERE id = ? AND status = 'OPEN'" params:@[@(taskId)] error:e]) { return NO; }
        return PIAuditWrite(self.db, ctx.username, @"TASK_COMPLETE", @"TASK", entityId, @"SUCCESS", @"completed", e);
    } error:error];
}

// Lists tasks for a user (self, or any user for ADMIN), optionally only OPEN ones.
- (NSArray *)tasksForUsername:(NSString *)user openOnly:(BOOL)openOnly context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_CUSTOMER_READ, error)) { return nil; }
    if (!user || user.length == 0) { PISetError(error, PIErrorValidation, @"Username is required"); return nil; }
    if (![user isEqualToString:ctx.username] && ![ctx.role isEqualToString:@"ADMIN"]) {
        PISetError(error, PIErrorPermissionDenied, @"Tasks can only be listed for the signed-in user");
        return nil;
    }
    NSString *statusClause = openOnly ? @" AND status = 'OPEN'" : @"";
    // static-check: allow-sql-format column list and LIMIT are code constants, clause is fixed text, user is bound
    NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM tasks WHERE assigned_to = ?%@ ORDER BY due_date, id LIMIT %ld",
                     kPITaskColumns, statusClause, (long)kPIWorkflowListLimit];
    return [self.db query:sql params:@[user] error:error];
}

// Lists notifications for a user (self, or any user for ADMIN), newest first.
- (NSArray *)notificationsForUsername:(NSString *)user context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_CUSTOMER_READ, error)) { return nil; }
    if (!user || user.length == 0) { PISetError(error, PIErrorValidation, @"Username is required"); return nil; }
    if (![user isEqualToString:ctx.username] && ![ctx.role isEqualToString:@"ADMIN"]) {
        PISetError(error, PIErrorPermissionDenied, @"Notifications can only be listed for the signed-in user");
        return nil;
    }
    // static-check: allow-sql-format column list and LIMIT are code constants, user is bound
    NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM notifications WHERE username = ? ORDER BY id DESC LIMIT %ld",
                     kPINotificationColumns, (long)kPIWorkflowListLimit];
    return [self.db query:sql params:@[user] error:error];
}

// Marks one of the caller's own notifications as read; idempotent.
- (BOOL)markNotificationRead:(int64_t)notificationId context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_CUSTOMER_READ, error)) { return NO; }
    NSError *local = nil;
    NSArray *rows = [self.db query:@"SELECT username, read_flag FROM notifications WHERE id = ?" params:@[@(notificationId)] error:&local];
    if (!rows) { if (error) { *error = local; } return NO; }
    if (rows.count == 0) { PISetError(error, PIErrorNotFound, @"Notification not found"); return NO; }
    if (![rows[0][@"username"] isEqualToString:ctx.username]) {
        PISetError(error, PIErrorPermissionDenied, @"Only the recipient can mark a notification as read");
        return NO;
    }
    if ([rows[0][@"read_flag"] longLongValue] == 1) { return YES; }
    NSString *entityId = [NSString stringWithFormat:@"%lld", (long long)notificationId];
    return [self.db runInTransaction:^BOOL(NSError **e) {
        if (![self.db run:@"UPDATE notifications SET read_flag = 1 WHERE id = ?" params:@[@(notificationId)] error:e]) { return NO; }
        return PIAuditWrite(self.db, ctx.username, @"NOTIFICATION_READ", @"NOTIFICATION", entityId, @"SUCCESS", @"read", e);
    } error:error];
}

// Writes a notification for a user (ADMIN only).
- (BOOL)notifyUsername:(NSString *)user message:(NSString *)message context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) { return NO; }
    NSString *text = PITrimmed(message ?: @"");
    if (text.length == 0 || text.length > kPIMaxNotificationLength) {
        PISetError(error, PIErrorValidation, @"Notification must be 1 to 500 characters");
        return NO;
    }
    if (!user || user.length == 0) { PISetError(error, PIErrorValidation, @"Notification recipient is required"); return NO; }
    if (!PIWorkflowUserIsActive(self.db, user, error)) { return NO; }
    NSString *timestamp = PITimestampNowString();
    return [self.db runInTransaction:^BOOL(NSError **e) {
        NSString *sql = @"INSERT INTO notifications (username, message, read_flag, created_at) VALUES (?, ?, 0, ?)";
        if (![self.db run:sql params:@[user, text, timestamp] error:e]) { return NO; }
        NSString *entityId = [NSString stringWithFormat:@"%lld", (long long)[self.db lastInsertRowId]];
        return PIAuditWrite(self.db, ctx.username, @"NOTIFICATION_CREATE", @"NOTIFICATION", entityId, @"SUCCESS", [NSString stringWithFormat:@"recipient=%@", user], e);
    } error:error];
}

@end
