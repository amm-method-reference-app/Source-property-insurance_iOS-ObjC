#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"
#import "../Services/PIWorkflowService.h"

// Inserts a notification row directly and returns its id (0 on failure).
static int64_t PTInsertNotification(PIDatabase *db, NSString *username, NSString *message) {
    if (![db run:@"INSERT INTO notifications (username, message, read_flag, created_at) VALUES (?, ?, 0, '2026-06-15T09:00:00Z')"
          params:@[username, message] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Counts audit rows with the given outcome.
static int64_t PTWorkflowAuditCount(PIDatabase *db, NSString *outcome) {
    return [db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE outcome = ?" params:@[outcome] error:nil];
}

@interface PIWorkflowTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, strong) PIWorkflowService *service;
@end

@implementation PIWorkflowTests

// Creates a schema database with three users: an active adjuster, an active supervisor and an inactive agent.
- (void)setUp {
    [super setUp];
    [PITestSupport setClockToISO:@"2026-06-15T12:00:00Z"];
    self.db = [PITestSupport newDatabaseWithSchema];
    XCTAssertNotNil(self.db);
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"ADJUSTER" username:@"test_adjuster" password:@"Password123456"]);
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"SUPERVISOR" username:@"test_supervisor" password:@"Password123456"]);
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"AGENT" username:@"test_agent" password:@"Password123456"]);
    XCTAssertTrue([self.db run:@"UPDATE users SET active = 0 WHERE username = 'test_agent'" params:@[] error:nil]);
    self.service = [[PIWorkflowService alloc] initWithDatabase:self.db];
}

// Closes and removes the database and restores the clock.
- (void)tearDown {
    [PITestSupport removeDatabase:self.db];
    [PITestSupport resetClock];
    self.service = nil;
    self.db = nil;
    [super tearDown];
}

// An adjuster can create a task for an active user and the row is OPEN with the actor as creator.
- (void)testAddTaskCreatesOpenTask {
    PIContext *ctx = [PITestSupport contextForRole:@"ADJUSTER"];
    NSError *error = nil;
    NSInteger taskId = [self.service addTaskTitle:@"  Call insured  " assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:ctx error:&error];
    XCTAssertGreaterThan(taskId, 0, @"%@", error);
    NSDictionary *row = [self.db query:@"SELECT title, status, created_by, owner_type FROM tasks WHERE id = ?" params:@[@(taskId)] error:nil][0];
    XCTAssertEqualObjects(row[@"title"], @"Call insured");
    XCTAssertEqualObjects(row[@"status"], @"OPEN");
    XCTAssertEqualObjects(row[@"created_by"], @"test_adjuster");
    XCTAssertEqualObjects(row[@"owner_type"], [NSNull null]);
}

// A task may point at a real customer owner.
- (void)testAddTaskWithOwnerRecord {
    XCTAssertTrue([self.db run:@"INSERT INTO customers (customer_no, full_name, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES ('C-1', 'Owner', 'x', 'y', 'z', '1', 'ACTIVE', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')" params:@[] error:nil]);
    int64_t customerId = [self.db lastInsertRowId];
    NSError *error = nil;
    NSInteger taskId = [self.service addTaskTitle:@"Review file" assignedTo:@"test_adjuster" dueDate:@"2026-06-30" ownerType:@"CUSTOMER" ownerId:customerId context:[PITestSupport contextForRole:@"ADMIN"] error:&error];
    XCTAssertGreaterThan(taskId, 0, @"%@", error);
}

// Invalid input is refused: empty title, bad date, unknown assignee, unknown owner type, missing owner record.
- (void)testAddTaskValidation {
    PIContext *ctx = [PITestSupport contextForRole:@"ADJUSTER"];
    NSError *error = nil;
    XCTAssertEqual([self.service addTaskTitle:@"   " assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:ctx error:&error], 0);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertEqual([self.service addTaskTitle:@"Task" assignedTo:@"test_adjuster" dueDate:@"2026-02-30" ownerType:nil ownerId:0 context:ctx error:&error], 0);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertEqual([self.service addTaskTitle:@"Task" assignedTo:@"nobody" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:ctx error:&error], 0);
    XCTAssertEqual(error.code, PIErrorNotFound);
    error = nil;
    XCTAssertEqual([self.service addTaskTitle:@"Task" assignedTo:@"test_agent" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:ctx error:&error], 0);
    XCTAssertEqual(error.code, PIErrorNotFound, @"inactive user must not receive tasks");
    error = nil;
    XCTAssertEqual([self.service addTaskTitle:@"Task" assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:@"INVOICE" ownerId:1 context:ctx error:&error], 0);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertEqual([self.service addTaskTitle:@"Task" assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:@"CLAIM" ownerId:777 context:ctx error:&error], 0);
    XCTAssertEqual(error.code, PIErrorNotFound);
}

// Titles longer than 120 characters are refused.
- (void)testAddTaskRejectsLongTitle {
    NSString *long121 = [@"" stringByPaddingToLength:121 withString:@"x" startingAtIndex:0];
    NSError *error = nil;
    XCTAssertEqual([self.service addTaskTitle:long121 assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:[PITestSupport contextForRole:@"ADMIN"] error:&error], 0);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// AUDITOR has no CLAIM_WRITE: task creation is denied and a DENIED audit row is kept.
- (void)testAddTaskDeniedForAuditor {
    NSError *error = nil;
    XCTAssertEqual([self.service addTaskTitle:@"Task" assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:[PITestSupport contextForRole:@"AUDITOR"] error:&error], 0);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    XCTAssertGreaterThanOrEqual(PTWorkflowAuditCount(self.db, @"DENIED"), 1);
}

// The assignee can complete their own task; the row becomes DONE.
- (void)testAssigneeCompletesTask {
    NSError *error = nil;
    NSInteger taskId = [self.service addTaskTitle:@"Task" assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error];
    PIContext *assignee = [PIContext contextWithUsername:@"test_adjuster" role:@"ADJUSTER" sessionToken:@"t"];
    XCTAssertTrue([self.service completeTaskId:taskId context:assignee error:&error], @"%@", error);
    NSArray *rows = [self.db query:@"SELECT status FROM tasks WHERE id = ?" params:@[@(taskId)] error:nil];
    XCTAssertEqualObjects(rows[0][@"status"], @"DONE");
}

// A supervisor who is not the assignee is denied; an admin may complete any task.
- (void)testOnlyAssigneeOrAdminCompletes {
    NSError *error = nil;
    NSInteger taskId = [self.service addTaskTitle:@"Task" assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:[PITestSupport contextForRole:@"ADJUSTER"] error:&error];
    XCTAssertFalse([self.service completeTaskId:taskId context:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    error = nil;
    XCTAssertTrue([self.service completeTaskId:taskId context:[PITestSupport contextForRole:@"ADMIN"] error:&error], @"%@", error);
}

// Completing twice is an invalid transition; a missing task is NotFound.
- (void)testCompleteTwiceAndMissingTask {
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSInteger taskId = [self.service addTaskTitle:@"Task" assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:admin error:&error];
    XCTAssertTrue([self.service completeTaskId:taskId context:admin error:&error]);
    error = nil;
    XCTAssertFalse([self.service completeTaskId:taskId context:admin error:&error]);
    XCTAssertEqual(error.code, PIErrorInvalidTransition);
    error = nil;
    XCTAssertFalse([self.service completeTaskId:9999 context:admin error:&error]);
    XCTAssertEqual(error.code, PIErrorNotFound);
}

// Open-only filter hides DONE tasks; the full list keeps them.
- (void)testTasksForUsernameOpenFilter {
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSInteger first = [self.service addTaskTitle:@"One" assignedTo:@"test_adjuster" dueDate:@"2026-06-20" ownerType:nil ownerId:0 context:admin error:&error];
    [self.service addTaskTitle:@"Two" assignedTo:@"test_adjuster" dueDate:@"2026-06-21" ownerType:nil ownerId:0 context:admin error:&error];
    [self.service completeTaskId:first context:admin error:&error];
    PIContext *adjuster = [PITestSupport contextForRole:@"ADJUSTER"];
    XCTAssertEqual([self.service tasksForUsername:@"test_adjuster" openOnly:YES context:adjuster error:&error].count, 1u);
    XCTAssertEqual([self.service tasksForUsername:@"test_adjuster" openOnly:NO context:adjuster error:&error].count, 2u);
}

// A user may not list another user's tasks unless they are ADMIN.
- (void)testTaskListingIsSelfOrAdmin {
    NSError *error = nil;
    XCTAssertNil([self.service tasksForUsername:@"test_supervisor" openOnly:NO context:[PITestSupport contextForRole:@"ADJUSTER"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    error = nil;
    XCTAssertNotNil([self.service tasksForUsername:@"test_supervisor" openOnly:NO context:[PITestSupport contextForRole:@"ADMIN"] error:&error]);
}

// ADMIN writes a notification; the recipient reads it and marks it read; a second mark is harmless.
- (void)testNotifyListAndMarkRead {
    NSError *error = nil;
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    XCTAssertTrue([self.service notifyUsername:@"test_adjuster" message:@"File reviewed" context:admin error:&error], @"%@", error);
    PIContext *adjuster = [PITestSupport contextForRole:@"ADJUSTER"];
    NSArray *list = [self.service notificationsForUsername:@"test_adjuster" context:adjuster error:&error];
    XCTAssertEqual(list.count, 1u);
    XCTAssertEqualObjects(list[0][@"message"], @"File reviewed");
    int64_t notificationId = [list[0][@"id"] longLongValue];
    XCTAssertTrue([self.service markNotificationRead:notificationId context:adjuster error:&error], @"%@", error);
    XCTAssertTrue([self.service markNotificationRead:notificationId context:adjuster error:&error]);
    XCTAssertEqual([self.db scalarInt:@"SELECT read_flag FROM notifications WHERE id = ?" params:@[@(notificationId)] error:nil], 1);
}

// Only ADMIN may write notifications; SUPERVISOR is denied.
- (void)testOnlyAdminNotifies {
    NSError *error = nil;
    XCTAssertFalse([self.service notifyUsername:@"test_adjuster" message:@"Hi" context:[PITestSupport contextForRole:@"SUPERVISOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// Empty or oversize notification text is refused.
- (void)testNotificationTextValidation {
    NSError *error = nil;
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    XCTAssertFalse([self.service notifyUsername:@"test_adjuster" message:@"  " context:admin error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    NSString *tooLong = [@"" stringByPaddingToLength:501 withString:@"y" startingAtIndex:0];
    XCTAssertFalse([self.service notifyUsername:@"test_adjuster" message:tooLong context:admin error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// A user cannot mark another user's notification as read.
- (void)testCannotReadSomeoneElsesNotification {
    int64_t notificationId = PTInsertNotification(self.db, @"test_supervisor", @"Private");
    NSError *error = nil;
    XCTAssertFalse([self.service markNotificationRead:notificationId context:[PITestSupport contextForRole:@"ADJUSTER"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    XCTAssertEqual([self.db scalarInt:@"SELECT read_flag FROM notifications WHERE id = ?" params:@[@(notificationId)] error:nil], 0);
}

// A notification that does not exist is NotFound.
- (void)testMarkMissingNotificationIsNotFound {
    NSError *error = nil;
    XCTAssertFalse([self.service markNotificationRead:12345 context:[PITestSupport contextForRole:@"ADJUSTER"] error:&error]);
    XCTAssertEqual(error.code, PIErrorNotFound);
}

// AGENT holds no ADMIN or CLAIM_WRITE: a notification write from an agent is denied.
- (void)testAgentDeniedNotificationWrite {
    NSError *error = nil;
    XCTAssertFalse([self.service notifyUsername:@"test_adjuster" message:@"Hi" context:[PITestSupport contextForRole:@"AGENT"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

@end
