#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIContext;

// Tasks and notifications: work queues per user with assignee-only completion.
@interface PIWorkflowService : NSObject

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db;

// Creates an OPEN task for an active user and returns its id.
- (NSInteger)addTaskTitle:(NSString *)title assignedTo:(NSString *)user dueDate:(NSString *)due ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;

// Marks a task DONE; only the assignee or an ADMIN may complete it.
- (BOOL)completeTaskId:(int64_t)taskId context:(PIContext *)ctx error:(NSError **)error;

// Lists tasks for a user (self, or any user for ADMIN), optionally only OPEN ones.
- (NSArray *)tasksForUsername:(NSString *)user openOnly:(BOOL)openOnly context:(PIContext *)ctx error:(NSError **)error;

// Lists notifications for a user (self, or any user for ADMIN), newest first.
- (NSArray *)notificationsForUsername:(NSString *)user context:(PIContext *)ctx error:(NSError **)error;

// Marks one of the caller's own notifications as read; idempotent.
- (BOOL)markNotificationRead:(int64_t)notificationId context:(PIContext *)ctx error:(NSError **)error;

// Writes a notification for a user (ADMIN only).
- (BOOL)notifyUsername:(NSString *)user message:(NSString *)message context:(PIContext *)ctx error:(NSError **)error;

@end
