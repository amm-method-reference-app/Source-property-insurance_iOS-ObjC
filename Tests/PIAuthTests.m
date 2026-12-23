#import <XCTest/XCTest.h>
#import "../Security/PIAuthService.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"
#import "PITestSupport.h"

static NSString *const PIAuthTestPassword = @"Correct-Horse-42";
static NSString *const PIAuthTestStart = @"2026-12-21T10:00:00Z";

@interface PIAuthTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, strong) PIConfig *config;
@property (nonatomic, strong) PIAuthService *auth;
@end

@implementation PIAuthTests

- (void)setUp
{
  [super setUp];
  self.db = [PITestSupport newDatabaseWithSchema];
  XCTAssertNotNil(self.db);
  self.config = [PIConfig defaultConfig];
  self.auth = [[PIAuthService alloc] initWithDatabase:self.db config:self.config];
  [PITestSupport setClockToISO:PIAuthTestStart];
  XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"ADMIN" username:@"admin_user" password:PIAuthTestPassword]);
  XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"AGENT" username:@"agent_user" password:PIAuthTestPassword]);
}

- (void)tearDown
{
  [PITestSupport resetClock];
  [PITestSupport removeDatabase:self.db];
  self.db = nil;
  self.auth = nil;
  [super tearDown];
}

// Logs in and asserts success; returns the context.
- (PIContext *)loginAs:(NSString *)user password:(NSString *)password
{
  NSError *error = nil;
  PIContext *ctx = [self.auth loginWithUsername:user password:password error:&error];
  XCTAssertNotNil(ctx, @"login failed: %@", error.localizedDescription);
  return ctx;
}

// Returns the number of audit rows whose outcome matches.
- (int64_t)auditCountForOutcome:(NSString *)outcome
{
  NSError *error = nil;
  return [self.db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE outcome = ?" params:@[outcome] error:&error];
}

#pragma mark - Login

- (void)testLoginSuccessReturnsContextAndAudits
{
  PIContext *ctx = [self loginAs:@"agent_user" password:PIAuthTestPassword];
  XCTAssertEqualObjects(ctx.username, @"agent_user");
  XCTAssertEqualObjects(ctx.role, @"AGENT");
  XCTAssertEqual(ctx.sessionToken.length, 64u);
  XCTAssertGreaterThan([self auditCountForOutcome:@"SUCCESS"], 0LL);
}

- (void)testWrongPasswordAndUnknownUserShareMessage
{
  NSError *wrongError = nil;
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:@"Wrong-Password-99" error:&wrongError]);
  NSError *unknownError = nil;
  XCTAssertNil([self.auth loginWithUsername:@"nobody_here" password:@"Wrong-Password-99" error:&unknownError]);
  XCTAssertEqual(wrongError.code, PIErrorAuthentication);
  XCTAssertEqual(unknownError.code, PIErrorAuthentication);
  XCTAssertEqualObjects(wrongError.localizedDescription, unknownError.localizedDescription);
}

- (void)testInactiveUserCannotLogIn
{
  NSError *error = nil;
  PIContext *admin = [PIContext contextWithUsername:@"admin_user" role:@"ADMIN" sessionToken:@"x"];
  XCTAssertTrue([self.auth setActive:NO forUsername:@"agent_user" actor:admin error:&error], @"%@", error);
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:PIAuthTestPassword error:&error]);
  XCTAssertEqual(error.code, PIErrorAuthentication);
  XCTAssertEqualObjects(error.localizedDescription, [self genericMessageFromUnknownUser]);
}

// Returns the generic message produced for an unknown user, for comparison.
- (NSString *)genericMessageFromUnknownUser
{
  NSError *error = nil;
  (void)[self.auth loginWithUsername:@"no_such_person" password:@"Wrong-Password-99" error:&error];
  return error.localizedDescription;
}

#pragma mark - Lockout

- (void)testLockoutAfterThresholdAndUnlockAfterMinutes
{
  NSError *error = nil;
  for (NSInteger i = 0; i < self.config.lockoutThreshold - 1; i++) {
    XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:@"Wrong-Password-99" error:&error]);
    XCTAssertEqual(error.code, PIErrorAuthentication);
  }
  // The threshold-th failure locks the account.
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:@"Wrong-Password-99" error:&error]);
  XCTAssertEqual(error.code, PIErrorLocked);

  // Even the correct password is refused while locked.
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:PIAuthTestPassword error:&error]);
  XCTAssertEqual(error.code, PIErrorLocked);

  // One second before the lock expires: still locked.
  [PITestSupport setClockToISO:@"2026-12-21T10:14:59Z"];
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:PIAuthTestPassword error:&error]);
  XCTAssertEqual(error.code, PIErrorLocked);

  // After lockoutMinutes the account opens again and the counter resets.
  [PITestSupport setClockToISO:@"2026-12-21T10:16:00Z"];
  PIContext *ctx = [self.auth loginWithUsername:@"agent_user" password:PIAuthTestPassword error:&error];
  XCTAssertNotNil(ctx, @"%@", error);
  XCTAssertEqual([self.db scalarInt:@"SELECT failed_attempts FROM users WHERE username = 'agent_user'" params:@[] error:&error], 0LL);
}

- (void)testSuccessResetsFailureCounter
{
  NSError *error = nil;
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:@"Wrong-Password-99" error:&error]);
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:@"Wrong-Password-99" error:&error]);
  XCTAssertEqual([self.db scalarInt:@"SELECT failed_attempts FROM users WHERE username = 'agent_user'" params:@[] error:&error], 2LL);
  XCTAssertNotNil([self loginAs:@"agent_user" password:PIAuthTestPassword]);
  XCTAssertEqual([self.db scalarInt:@"SELECT failed_attempts FROM users WHERE username = 'agent_user'" params:@[] error:&error], 0LL);
}

#pragma mark - Sessions

- (void)testSessionValidThenExpires
{
  PIContext *ctx = [self loginAs:@"agent_user" password:PIAuthTestPassword];
  NSError *error = nil;

  [PITestSupport setClockToISO:@"2026-12-21T10:29:59Z"];
  PIContext *live = [self.auth contextForToken:ctx.sessionToken error:&error];
  XCTAssertEqualObjects(live.username, @"agent_user");

  [PITestSupport setClockToISO:@"2026-12-21T10:30:01Z"];
  XCTAssertNil([self.auth contextForToken:ctx.sessionToken error:&error]);
  XCTAssertEqual(error.code, PIErrorAuthentication);
}

- (void)testUnknownTokenIsRejected
{
  NSError *error = nil;
  XCTAssertNil([self.auth contextForToken:@"not-a-real-token" error:&error]);
  XCTAssertEqual(error.code, PIErrorAuthentication);
  XCTAssertNil([self.auth contextForToken:nil error:&error]);
}

- (void)testLogoutEndsSession
{
  PIContext *ctx = [self loginAs:@"agent_user" password:PIAuthTestPassword];
  XCTAssertTrue([self.auth logoutToken:ctx.sessionToken]);
  NSError *error = nil;
  XCTAssertNil([self.auth contextForToken:ctx.sessionToken error:&error]);
  XCTAssertEqual(error.code, PIErrorAuthentication);
  XCTAssertFalse([self.auth logoutToken:ctx.sessionToken]);
}

#pragma mark - Password changes

- (void)testChangePasswordThenLoginWithNewPassword
{
  PIContext *ctx = [self loginAs:@"agent_user" password:PIAuthTestPassword];
  NSError *error = nil;
  XCTAssertTrue([self.auth changePasswordForContext:ctx oldPassword:PIAuthTestPassword
                                        newPassword:@"New-Passw0rd-Value" error:&error], @"%@", error);
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:PIAuthTestPassword error:&error]);
  XCTAssertNotNil([self.auth loginWithUsername:@"agent_user" password:@"New-Passw0rd-Value" error:&error]);
}

- (void)testChangePasswordRejectsWrongOldPasswordAndWeakNewPassword
{
  PIContext *ctx = [self loginAs:@"agent_user" password:PIAuthTestPassword];
  NSError *error = nil;
  XCTAssertFalse([self.auth changePasswordForContext:ctx oldPassword:@"Wrong-Password-99"
                                         newPassword:@"New-Passw0rd-Value" error:&error]);
  XCTAssertEqual(error.code, PIErrorAuthentication);

  error = nil;
  XCTAssertFalse([self.auth changePasswordForContext:ctx oldPassword:PIAuthTestPassword
                                         newPassword:@"weak" error:&error]);
  XCTAssertEqual(error.code, PIErrorValidation);
}

- (void)testResetPasswordIsAdminOnly
{
  NSError *error = nil;
  PIContext *agent = [PIContext contextWithUsername:@"agent_user" role:@"AGENT" sessionToken:@"t"];
  XCTAssertFalse([self.auth resetPasswordForUsername:@"admin_user" newPassword:@"Reset-Passw0rd-1" actor:agent error:&error]);
  XCTAssertEqual(error.code, PIErrorPermissionDenied);

  PIContext *admin = [PIContext contextWithUsername:@"admin_user" role:@"ADMIN" sessionToken:@"t"];
  XCTAssertTrue([self.auth resetPasswordForUsername:@"agent_user" newPassword:@"Reset-Passw0rd-1" actor:admin error:&error], @"%@", error);
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:PIAuthTestPassword error:&error]);
  XCTAssertNotNil([self.auth loginWithUsername:@"agent_user" password:@"Reset-Passw0rd-1" error:&error]);
}

- (void)testResetPasswordEndsExistingSessions
{
  PIContext *agentSession = [self loginAs:@"agent_user" password:PIAuthTestPassword];
  PIContext *admin = [PIContext contextWithUsername:@"admin_user" role:@"ADMIN" sessionToken:@"t"];
  NSError *error = nil;
  XCTAssertTrue([self.auth resetPasswordForUsername:@"agent_user" newPassword:@"Reset-Passw0rd-2" actor:admin error:&error]);
  XCTAssertNil([self.auth contextForToken:agentSession.sessionToken error:&error]);
}

#pragma mark - User administration

- (void)testCreateUserAndDuplicateConflict
{
  PIContext *admin = [PIContext contextWithUsername:@"admin_user" role:@"ADMIN" sessionToken:@"t"];
  NSError *error = nil;
  NSDictionary *created = [self.auth createUserWithUsername:@"new_adjuster" displayName:@"New Adjuster"
                                                       role:@"ADJUSTER" password:@"Initial-Passw0rd"
                                                      actor:admin error:&error];
  XCTAssertNotNil(created, @"%@", error);
  XCTAssertEqualObjects(created[@"username"], @"new_adjuster");
  XCTAssertNil(created[@"password_hash"]);
  XCTAssertNil(created[@"password_salt"]);

  NSDictionary *duplicate = [self.auth createUserWithUsername:@"new_adjuster" displayName:@"Again"
                                                         role:@"ADJUSTER" password:@"Initial-Passw0rd"
                                                        actor:admin error:&error];
  XCTAssertNil(duplicate);
  XCTAssertEqual(error.code, PIErrorConflict);

  XCTAssertNotNil([self loginAs:@"new_adjuster" password:@"Initial-Passw0rd"]);
}

- (void)testCreateUserRejectsBadRoleAndWeakPassword
{
  PIContext *admin = [PIContext contextWithUsername:@"admin_user" role:@"ADMIN" sessionToken:@"t"];
  NSError *error = nil;
  XCTAssertNil([self.auth createUserWithUsername:@"bad_role_user" displayName:@"Bad" role:@"WIZARD"
                                        password:@"Initial-Passw0rd" actor:admin error:&error]);
  XCTAssertEqual(error.code, PIErrorValidation);
  XCTAssertNil([self.auth createUserWithUsername:@"weak_pw_user" displayName:@"Weak" role:@"AGENT"
                                        password:@"short" actor:admin error:&error]);
  XCTAssertEqual(error.code, PIErrorValidation);
}

- (void)testCreateUserIsAdminOnly
{
  PIContext *agent = [PIContext contextWithUsername:@"agent_user" role:@"AGENT" sessionToken:@"t"];
  NSError *error = nil;
  XCTAssertNil([self.auth createUserWithUsername:@"sneaky_user" displayName:@"Sneaky" role:@"ADMIN"
                                        password:@"Initial-Passw0rd" actor:agent error:&error]);
  XCTAssertEqual(error.code, PIErrorPermissionDenied);
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM users WHERE username = 'sneaky_user'" params:@[] error:&error], 0LL);
}

- (void)testListUsersHasNoHashOrSaltKeys
{
  PIContext *admin = [PIContext contextWithUsername:@"admin_user" role:@"ADMIN" sessionToken:@"t"];
  NSError *error = nil;
  NSArray *users = [self.auth listUsersForContext:admin error:&error];
  XCTAssertEqual(users.count, 2u);
  for (NSDictionary *row in users) {
    XCTAssertNil(row[@"password_hash"]);
    XCTAssertNil(row[@"password_salt"]);
    XCTAssertNotNil(row[@"username"]);
  }
  XCTAssertNil([self.auth listUsersForContext:[PIContext contextWithUsername:@"agent_user" role:@"AGENT" sessionToken:@"t"]
                                        error:&error]);
  XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

- (void)testAdminCannotDeactivateOwnAccount
{
  PIContext *admin = [PIContext contextWithUsername:@"admin_user" role:@"ADMIN" sessionToken:@"t"];
  NSError *error = nil;
  XCTAssertFalse([self.auth setActive:NO forUsername:@"admin_user" actor:admin error:&error]);
  XCTAssertEqual(error.code, PIErrorInvalidTransition);
}

#pragma mark - Audit

- (void)testAuditRowsExistAndContainNoPasswordText
{
  NSError *error = nil;
  PIContext *ctx = [self loginAs:@"agent_user" password:PIAuthTestPassword];
  XCTAssertNil([self.auth loginWithUsername:@"agent_user" password:@"Wrong-Password-99" error:&error]);
  XCTAssertTrue([self.auth logoutToken:ctx.sessionToken]);

  NSArray *rows = [self.db query:@"SELECT actor, action, entity_type, entity_id, outcome, detail FROM audit_log" params:@[] error:&error];
  XCTAssertGreaterThanOrEqual(rows.count, 3u);
  for (NSDictionary *row in rows) {
    for (NSString *column in row) {
      NSString *value = [row[column] isKindOfClass:[NSString class]] ? row[column] : @"";
      XCTAssertTrue([value rangeOfString:PIAuthTestPassword].location == NSNotFound, @"password leaked into %@", column);
      XCTAssertTrue([value rangeOfString:@"Wrong-Password-99"].location == NSNotFound, @"password leaked into %@", column);
    }
  }
}

- (void)testHashAndSaltNeverAppearInAuditOrQueries
{
  NSError *error = nil;
  NSString *hash = [self.db query:@"SELECT password_hash FROM users WHERE username = 'agent_user'" params:@[] error:&error][0][@"password_hash"];
  XCTAssertNotNil(hash);
  NSArray *audit = [self.db query:@"SELECT detail, entity_id FROM audit_log" params:@[] error:&error];
  for (NSDictionary *row in audit) {
    XCTAssertTrue([[row[@"detail"] description] rangeOfString:hash].location == NSNotFound);
  }
}

- (void)testDeniedCreateUserWritesDeniedAuditRow
{
  PIContext *agent = [PIContext contextWithUsername:@"agent_user" role:@"AGENT" sessionToken:@"t"];
  NSError *error = nil;
  XCTAssertNil([self.auth createUserWithUsername:@"denied_user" displayName:@"Denied" role:@"AGENT"
                                        password:@"Initial-Passw0rd" actor:agent error:&error]);
  XCTAssertGreaterThan([self auditCountForOutcome:@"DENIED"], 0LL);
}

@end
