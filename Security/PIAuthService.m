#import "PIAuthService.h"
#import "PISecurity.h"
#import "PIPermissions.h"
#import "../Core/PIClock.h"
#import "../Core/PIDates.h"
#import "../Core/PIError.h"
#import "../Services/PIAuditService.h"

static NSString *const PIAuthGenericFailure = @"Sign-in failed. Check your username and password.";
static NSString *const PIAuthLockedMessage = @"This account is locked after too many failed attempts. Try again later.";
static NSString *const PIAuthSessionEnded = @"Your session has ended. Please sign in again.";
static NSString *const PIAuthUserQuery = @"SELECT id, username, role, password_hash, password_salt, hash_iterations, active, failed_attempts, locked_until FROM users WHERE username = ?";
static const NSUInteger PIAuthMaxActorLength = 32;
static const NSUInteger PIAuthMaxDisplayNameLength = 100;

@interface PIAuthService ()
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, strong) PIConfig *config;
/// Live sessions keyed by token; values hold username, role and expiry NSDate. Guarded by @synchronized(self).
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *sessions;
- (PIContext *)createSessionForUsername:(NSString *)username role:(NSString *)role error:(NSError **)error;
- (void)pruneExpiredSessionsLocked;
- (void)endSessionsForUsername:(NSString *)username exceptToken:(NSString *)keepToken;
- (NSDictionary *)userRowForUsername:(NSString *)username error:(NSError **)error;
- (BOOL)registerFailureForUserId:(int64_t)userId lockedOut:(BOOL *)lockedOut error:(NSError **)error;
- (BOOL)performChangePasswordForUsername:(NSString *)username oldPassword:(NSString *)oldPw newPassword:(NSString *)newPw sessionToken:(NSString *)token error:(NSError **)error;
- (BOOL)performResetForUsername:(NSString *)username newPassword:(NSString *)newPw error:(NSError **)error;
- (NSDictionary *)performCreateUserWithUsername:(NSString *)username displayName:(NSString *)name role:(NSString *)role password:(NSString *)password actor:(NSString *)actor error:(NSError **)error;
- (BOOL)performSetActive:(BOOL)active username:(NSString *)username actor:(NSString *)actor error:(NSError **)error;
@end

// Returns the actor name recorded in the audit log: the name trimmed to 32 characters, or "anonymous".
static NSString *PIAuthSafeActor(NSString *name)
{
  if (![name isKindOfClass:[NSString class]] || name.length == 0) {
    return @"anonymous";
  }
  return (name.length > PIAuthMaxActorLength) ? [name substringToIndex:PIAuthMaxActorLength] : name;
}

// Returns a UTC timestamp string (YYYY-MM-DDTHH:MM:SSZ) for the date.
static NSString *PIAuthTimestampString(NSDate *date)
{
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
  formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
  return [formatter stringFromDate:date];
}

// Returns YES when the username uses 3-32 ASCII letters, digits, dots, dashes or underscores.
static BOOL PIAuthIsValidUsername(NSString *name)
{
  if (name.length < 3 || name.length > 32) {
    return NO;
  }
  NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                             @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
  for (NSUInteger i = 0; i < name.length; i++) {
    if (![allowed characterIsMember:[name characterAtIndex:i]]) {
      return NO;
    }
  }
  return YES;
}

// Writes a LOGIN audit row whose entity is the user; failures are best effort and never change the result.
static void PIAuthAuditLogin(PIDatabase *db, NSString *actor, NSString *outcome, NSString *detail)
{
  NSString *safe = PIAuthSafeActor(actor);
  (void)PIAuditWrite(db, safe, @"LOGIN", @"USER", safe, outcome, detail, NULL);
}

// Writes a FAILURE audit row for a state-changing call that failed after authorization (best effort).
// Permission denials are skipped because PIRequirePermission already wrote a DENIED row.
static void PIAuthRecordFailure(PIDatabase *db, NSString *actor, NSString *action, NSString *entityId, NSError *failure)
{
  if (failure == nil || failure.code == PIErrorPermissionDenied) {
    return;
  }
  NSString *detail = (failure.localizedDescription.length > 0) ? failure.localizedDescription : @"Operation failed.";
  (void)PIAuditWrite(db, PIAuthSafeActor(actor), action, @"USER", entityId ? entityId : @"", @"FAILURE", detail, NULL);
}

@implementation PIAuthService

- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config
{
  self = [super init];
  if (self) {
    _db = db;
    _config = (config != nil) ? config : [PIConfig defaultConfig];
    _sessions = [NSMutableDictionary dictionary];
  }
  return self;
}

- (PIContext *)loginWithUsername:(NSString *)username password:(NSString *)password error:(NSError **)error
{
  NSString *name = [username isKindOfClass:[NSString class]] ? username : @"";
  NSString *secret = [password isKindOfClass:[NSString class]] ? password : @"";
  if (name.length == 0 || secret.length == 0) {
    PIAuthAuditLogin(self.db, name, @"FAILURE", @"Empty credentials.");
    if (error) {
      *error = PIMakeError(PIErrorAuthentication, PIAuthGenericFailure);
    }
    return nil;
  }

  NSError *queryError = nil;
  NSArray *rows = [self.db query:PIAuthUserQuery params:@[name] error:&queryError];
  if (rows == nil) {
    if (error) {
      *error = queryError ? queryError : PIMakeError(PIErrorDatabase, @"The sign-in could not be checked.");
    }
    return nil;
  }
  if (rows.count == 0) {
    // Spend the same key-derivation time as a real check so unknown users are not faster to reject.
    (void)[PISecurity pbkdf2HexForPassword:secret saltHex:[PISecurity newSaltHex]
                                iterations:(NSUInteger)self.config.passwordHashIterations];
    PIAuthAuditLogin(self.db, name, @"FAILURE", @"Unknown user.");
    if (error) {
      *error = PIMakeError(PIErrorAuthentication, PIAuthGenericFailure);
    }
    return nil;
  }

  NSDictionary *row = rows[0];
  NSString *canonical = row[@"username"];
  NSString *role = row[@"role"];
  int64_t userId = [row[@"id"] longLongValue];
  BOOL active = [row[@"active"] integerValue] == 1;
  NSString *lockedUntil = [row[@"locked_until"] isKindOfClass:[NSString class]] ? row[@"locked_until"] : @"";

  // A locked account is refused before any password check, so the lock cannot be probed.
  if (lockedUntil.length > 0 && [lockedUntil compare:PITimestampNowString()] == NSOrderedDescending) {
    PIAuthAuditLogin(self.db, canonical, @"DENIED", @"Account locked.");
    if (error) {
      *error = PIMakeError(PIErrorLocked, PIAuthLockedMessage);
    }
    return nil;
  }

  NSUInteger iterations = (NSUInteger)[row[@"hash_iterations"] integerValue];
  BOOL passwordOK = [PISecurity password:secret matchesHash:row[@"password_hash"]
                                saltHex:row[@"password_salt"] iterations:iterations];
  if (!active) {
    PIAuthAuditLogin(self.db, canonical, @"FAILURE", @"Inactive account.");
    if (error) {
      *error = PIMakeError(PIErrorAuthentication, PIAuthGenericFailure);
    }
    return nil;
  }
  if (!passwordOK) {
    BOOL lockedNow = NO;
    NSError *writeError = nil;
    if (![self registerFailureForUserId:userId lockedOut:&lockedNow error:&writeError]) {
      if (error) {
        *error = writeError;
      }
      return nil;
    }
    if (lockedNow) {
      PIAuthAuditLogin(self.db, canonical, @"FAILURE", @"Wrong password. Account locked.");
      if (error) {
        *error = PIMakeError(PIErrorLocked, PIAuthLockedMessage);
      }
    } else {
      PIAuthAuditLogin(self.db, canonical, @"FAILURE", @"Wrong password.");
      if (error) {
        *error = PIMakeError(PIErrorAuthentication, PIAuthGenericFailure);
      }
    }
    return nil;
  }

  NSError *recordError = nil;
  BOOL recorded = [self.db runInTransaction:^BOOL(NSError **e) {
    if (![self.db run:@"UPDATE users SET failed_attempts = 0, locked_until = NULL WHERE id = ?"
               params:@[@(userId)] error:e]) {
      return NO;
    }
    return PIAuditWrite(self.db, canonical, @"LOGIN", @"USER", canonical, @"SUCCESS", @"Signed in.", e);
  } error:&recordError];
  if (!recorded) {
    if (error) {
      *error = recordError;
    }
    return nil;
  }
  return [self createSessionForUsername:canonical role:role error:error];
}

- (PIContext *)contextForToken:(NSString *)token error:(NSError **)error
{
  NSDictionary *session = nil;
  if ([token isKindOfClass:[NSString class]] && token.length > 0) {
    @synchronized (self) {
      session = self.sessions[token];
      if (session != nil) {
        NSDate *expires = session[@"expires"];
        if (![expires isKindOfClass:[NSDate class]] || [expires timeIntervalSinceDate:[PIClock now]] <= 0) {
          [self.sessions removeObjectForKey:token];
          session = nil;
        }
      }
    }
  }
  if (session == nil) {
    if (error) {
      *error = PIMakeError(PIErrorAuthentication, PIAuthSessionEnded);
    }
    return nil;
  }
  return [PIContext contextWithUsername:session[@"username"] role:session[@"role"] sessionToken:token];
}

- (BOOL)logoutToken:(NSString *)token
{
  if (![token isKindOfClass:[NSString class]] || token.length == 0) {
    return NO;
  }
  NSString *username = nil;
  @synchronized (self) {
    NSDictionary *session = self.sessions[token];
    if (session == nil) {
      return NO;
    }
    username = session[@"username"];
    [self.sessions removeObjectForKey:token];
  }
  (void)PIAuditWrite(self.db, PIAuthSafeActor(username), @"LOGOUT", @"USER", PIAuthSafeActor(username),
                     @"SUCCESS", @"Signed out.", NULL);
  return YES;
}

- (BOOL)changePasswordForContext:(PIContext *)ctx oldPassword:(NSString *)oldPw newPassword:(NSString *)newPw error:(NSError **)error
{
  NSString *actor = ctx.username;
  if (actor.length == 0) {
    if (error) {
      *error = PIMakeError(PIErrorAuthentication, PIAuthSessionEnded);
    }
    return NO;
  }
  NSError *failure = nil;
  BOOL ok = [self performChangePasswordForUsername:actor oldPassword:oldPw newPassword:newPw
                                      sessionToken:ctx.sessionToken error:&failure];
  if (!ok) {
    PIAuthRecordFailure(self.db, actor, @"CHANGE_PASSWORD", actor, failure);
    if (error) {
      *error = failure;
    }
  }
  return ok;
}

- (BOOL)resetPasswordForUsername:(NSString *)username newPassword:(NSString *)newPw actor:(PIContext *)ctx error:(NSError **)error
{
  if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) {
    return NO;
  }
  NSString *actor = ctx.username;
  NSError *failure = nil;
  BOOL ok = [self performResetForUsername:username newPassword:newPw error:&failure];
  if (!ok) {
    PIAuthRecordFailure(self.db, actor, @"RESET_PASSWORD", username, failure);
    if (error) {
      *error = failure;
    }
  }
  return ok;
}

- (NSDictionary *)createUserWithUsername:(NSString *)username displayName:(NSString *)name role:(NSString *)role password:(NSString *)password actor:(PIContext *)ctx error:(NSError **)error
{
  if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) {
    return nil;
  }
  NSString *actor = ctx.username;
  NSError *failure = nil;
  NSDictionary *created = [self performCreateUserWithUsername:username displayName:name role:role
                                                     password:password actor:actor error:&failure];
  if (created == nil) {
    PIAuthRecordFailure(self.db, actor, @"CREATE_USER", [username isKindOfClass:[NSString class]] ? username : @"", failure);
    if (error) {
      *error = failure;
    }
  }
  return created;
}

- (NSArray *)listUsersForContext:(PIContext *)ctx error:(NSError **)error
{
  if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) {
    return nil;
  }
  // The column list deliberately omits password_hash and password_salt.
  NSString *sql = @"SELECT id, username, display_name, role, active, must_change_password, "
                  @"failed_attempts, locked_until, created_at FROM users ORDER BY username";
  return [self.db query:sql params:@[] error:error];
}

- (BOOL)setActive:(BOOL)active forUsername:(NSString *)username actor:(PIContext *)ctx error:(NSError **)error
{
  if (!PIRequirePermission(self.db, ctx, PI_PERM_ADMIN, error)) {
    return NO;
  }
  NSString *actor = ctx.username;
  NSError *failure = nil;
  BOOL ok = [self performSetActive:active username:username actor:actor error:&failure];
  if (!ok) {
    PIAuthRecordFailure(self.db, actor, active ? @"ACTIVATE_USER" : @"DEACTIVATE_USER",
                        [username isKindOfClass:[NSString class]] ? username : @"", failure);
    if (error) {
      *error = failure;
    }
  }
  return ok;
}

#pragma mark - Sessions

// Stores a new in-memory session and returns its context; expired sessions are pruned first.
- (PIContext *)createSessionForUsername:(NSString *)username role:(NSString *)role error:(NSError **)error
{
  NSString *token = [PISecurity newSessionTokenHex];
  if (token == nil) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"A secure session could not be created.");
    }
    return nil;
  }
  NSDate *expires = [[PIClock now] dateByAddingTimeInterval:(NSTimeInterval)self.config.sessionMinutes * 60.0];
  @synchronized (self) {
    [self pruneExpiredSessionsLocked];
    self.sessions[token] = @{@"username": username, @"role": role, @"expires": expires};
  }
  return [PIContext contextWithUsername:username role:role sessionToken:token];
}

// Removes every session whose expiry is not in the future. Caller must hold the lock.
- (void)pruneExpiredSessionsLocked
{
  NSDate *now = [PIClock now];
  for (NSString *token in [self.sessions allKeys]) {
    NSDate *expires = self.sessions[token][@"expires"];
    if (![expires isKindOfClass:[NSDate class]] || [expires timeIntervalSinceDate:now] <= 0) {
      [self.sessions removeObjectForKey:token];
    }
  }
}

// Ends all sessions of a user, optionally keeping one token (the caller's own session).
- (void)endSessionsForUsername:(NSString *)username exceptToken:(NSString *)keepToken
{
  if (username.length == 0) {
    return;
  }
  @synchronized (self) {
    for (NSString *token in [self.sessions allKeys]) {
      BOOL sameUser = [self.sessions[token][@"username"] isEqualToString:username];
      BOOL kept = (keepToken != nil && [token isEqualToString:keepToken]);
      if (sameUser && !kept) {
        [self.sessions removeObjectForKey:token];
      }
    }
  }
}

#pragma mark - Persistence helpers

// Loads the user row (including hash columns, for internal checks only); NotFound when absent.
- (NSDictionary *)userRowForUsername:(NSString *)username error:(NSError **)error
{
  if (![username isKindOfClass:[NSString class]] || username.length == 0) {
    if (error) {
      *error = PIMakeError(PIErrorNotFound, @"User not found.");
    }
    return nil;
  }
  NSArray *rows = [self.db query:PIAuthUserQuery params:@[username] error:error];
  if (rows == nil) {
    return nil;
  }
  if (rows.count == 0) {
    if (error) {
      *error = PIMakeError(PIErrorNotFound, @"User not found.");
    }
    return nil;
  }
  return rows[0];
}

// Increments failed_attempts in one transaction; at the threshold sets locked_until and resets the counter.
- (BOOL)registerFailureForUserId:(int64_t)userId lockedOut:(BOOL *)lockedOut error:(NSError **)error
{
  __block BOOL locked = NO;
  BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
    NSError *readError = nil;
    int64_t attempts = [self.db scalarInt:@"SELECT failed_attempts FROM users WHERE id = ?"
                                   params:@[@(userId)] error:&readError];
    if (readError != nil) {
      if (e) {
        *e = readError;
      }
      return NO;
    }
    int64_t next = attempts + 1;
    id lockParam = [NSNull null];
    if (next >= (int64_t)self.config.lockoutThreshold) {
      locked = YES;
      next = 0;
      NSDate *until = [[PIClock now] dateByAddingTimeInterval:(NSTimeInterval)self.config.lockoutMinutes * 60.0];
      lockParam = PIAuthTimestampString(until);
    }
    return [self.db run:@"UPDATE users SET failed_attempts = ?, locked_until = ? WHERE id = ?"
                 params:@[@(next), lockParam, @(userId)] error:e];
  } error:error];
  if (lockedOut) {
    *lockedOut = locked;
  }
  return ok;
}

#pragma mark - Password and user administration

// Verifies the current password (counting failures), rejects reuse, stores a new salted hash, keeps the current session.
- (BOOL)performChangePasswordForUsername:(NSString *)username oldPassword:(NSString *)oldPw newPassword:(NSString *)newPw sessionToken:(NSString *)token error:(NSError **)error
{
  if (![PISecurity validatePasswordPolicy:newPw error:error]) {
    return NO;
  }
  NSDictionary *row = [self userRowForUsername:username error:error];
  if (row == nil) {
    return NO;
  }
  if (![row[@"active"] boolValue]) {
    if (error) {
      *error = PIMakeError(PIErrorAuthentication, PIAuthSessionEnded);
    }
    return NO;
  }
  NSString *lockedUntil = [row[@"locked_until"] isKindOfClass:[NSString class]] ? row[@"locked_until"] : @"";
  if (lockedUntil.length > 0 && [lockedUntil compare:PITimestampNowString()] == NSOrderedDescending) {
    if (error) {
      *error = PIMakeError(PIErrorLocked, PIAuthLockedMessage);
    }
    return NO;
  }

  int64_t userId = [row[@"id"] longLongValue];
  NSUInteger storedIterations = (NSUInteger)[row[@"hash_iterations"] integerValue];
  BOOL oldMatches = [PISecurity password:oldPw matchesHash:row[@"password_hash"]
                                 saltHex:row[@"password_salt"] iterations:storedIterations];
  if (!oldMatches) {
    BOOL lockedNow = NO;
    NSError *writeError = nil;
    if (![self registerFailureForUserId:userId lockedOut:&lockedNow error:&writeError]) {
      if (error) {
        *error = writeError;
      }
      return NO;
    }
    if (error) {
      *error = lockedNow ? PIMakeError(PIErrorLocked, PIAuthLockedMessage)
                         : PIMakeError(PIErrorAuthentication, @"The current password is incorrect.");
    }
    return NO;
  }
  if ([PISecurity password:newPw matchesHash:row[@"password_hash"] saltHex:row[@"password_salt"] iterations:storedIterations]) {
    if (error) {
      *error = PIMakeError(PIErrorValidation, @"The new password must be different from the current password.");
    }
    return NO;
  }

  NSUInteger iterations = (NSUInteger)self.config.passwordHashIterations;
  NSString *salt = [PISecurity newSaltHex];
  NSString *hash = [PISecurity pbkdf2HexForPassword:newPw saltHex:salt iterations:iterations];
  if (salt == nil || hash == nil) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"The password could not be stored.");
    }
    return NO;
  }
  NSString *canonical = row[@"username"];
  BOOL saved = [self.db runInTransaction:^BOOL(NSError **e) {
    if (![self.db run:@"UPDATE users SET password_hash = ?, password_salt = ?, hash_iterations = ?, must_change_password = 0, failed_attempts = 0, locked_until = NULL WHERE id = ?"
               params:@[hash, salt, @(iterations), @(userId)] error:e]) {
      return NO;
    }
    return PIAuditWrite(self.db, canonical, @"CHANGE_PASSWORD", @"USER", canonical, @"SUCCESS", @"Password changed.", e);
  } error:error];
  if (saved) {
    [self endSessionsForUsername:canonical exceptToken:token];
  }
  return saved;
}

// Replaces another user's password, flags a change at next use and ends that user's sessions. Caller checked ADMIN.
- (BOOL)performResetForUsername:(NSString *)username newPassword:(NSString *)newPw error:(NSError **)error
{
  if (![PISecurity validatePasswordPolicy:newPw error:error]) {
    return NO;
  }
  NSDictionary *row = [self userRowForUsername:username error:error];
  if (row == nil) {
    return NO;
  }
  NSUInteger iterations = (NSUInteger)self.config.passwordHashIterations;
  NSString *salt = [PISecurity newSaltHex];
  NSString *hash = [PISecurity pbkdf2HexForPassword:newPw saltHex:salt iterations:iterations];
  if (salt == nil || hash == nil) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"The password could not be stored.");
    }
    return NO;
  }
  int64_t userId = [row[@"id"] longLongValue];
  NSString *canonical = row[@"username"];
  BOOL saved = [self.db runInTransaction:^BOOL(NSError **e) {
    if (![self.db run:@"UPDATE users SET password_hash = ?, password_salt = ?, hash_iterations = ?, must_change_password = 1, failed_attempts = 0, locked_until = NULL WHERE id = ?"
               params:@[hash, salt, @(iterations), @(userId)] error:e]) {
      return NO;
    }
    return PIAuditWrite(self.db, canonical, @"RESET_PASSWORD", @"USER", canonical, @"SUCCESS",
                        @"Password reset by an administrator.", e);
  } error:error];
  if (saved) {
    [self endSessionsForUsername:canonical exceptToken:nil];
  }
  return saved;
}

// Validates input, rejects duplicate usernames inside the transaction, inserts the user with a fresh salt.
- (NSDictionary *)performCreateUserWithUsername:(NSString *)username displayName:(NSString *)name role:(NSString *)role password:(NSString *)password actor:(NSString *)actor error:(NSError **)error
{
  NSCharacterSet *trim = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  NSString *login = [username isKindOfClass:[NSString class]] ? [username stringByTrimmingCharactersInSet:trim] : @"";
  NSString *display = [name isKindOfClass:[NSString class]] ? [name stringByTrimmingCharactersInSet:trim] : @"";
  NSString *roleName = [role isKindOfClass:[NSString class]] ? role : @"";
  if (!PIAuthIsValidUsername(login)) {
    if (error) {
      *error = PIMakeError(PIErrorValidation, @"Username must be 3 to 32 letters, digits, dots, dashes or underscores.");
    }
    return nil;
  }
  if (display.length == 0 || display.length > PIAuthMaxDisplayNameLength) {
    if (error) {
      *error = PIMakeError(PIErrorValidation, @"A display name of 1 to 100 characters is required.");
    }
    return nil;
  }
  if (![[PIPermissions allRoles] containsObject:roleName]) {
    if (error) {
      *error = PIMakeError(PIErrorValidation, @"Unknown role.");
    }
    return nil;
  }
  if (![PISecurity validatePasswordPolicy:password error:error]) {
    return nil;
  }
  NSUInteger iterations = (NSUInteger)self.config.passwordHashIterations;
  NSString *salt = [PISecurity newSaltHex];
  NSString *hash = [PISecurity pbkdf2HexForPassword:password saltHex:salt iterations:iterations];
  if (salt == nil || hash == nil) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"The password could not be stored.");
    }
    return nil;
  }
  NSString *now = PITimestampNowString();
  __block NSDictionary *created = nil;
  BOOL saved = [self.db runInTransaction:^BOOL(NSError **e) {
    NSError *countError = nil;
    int64_t existing = [self.db scalarInt:@"SELECT COUNT(*) FROM users WHERE username = ?"
                                   params:@[login] error:&countError];
    if (countError != nil) {
      if (e) {
        *e = countError;
      }
      return NO;
    }
    if (existing > 0) {
      if (e) {
        *e = PIMakeError(PIErrorConflict, @"A user with that username already exists.");
      }
      return NO;
    }
    NSString *sql = @"INSERT INTO users (username, display_name, role, password_hash, password_salt, hash_iterations, active, must_change_password, failed_attempts, locked_until, created_at) VALUES (?, ?, ?, ?, ?, ?, 1, 1, 0, NULL, ?)";
    if (![self.db run:sql params:@[login, display, roleName, hash, salt, @(iterations), now] error:e]) {
      return NO;
    }
    int64_t newId = [self.db lastInsertRowId];
    created = @{@"id": @(newId),
                @"username": login,
                @"display_name": display,
                @"role": roleName,
                @"active": @1,
                @"must_change_password": @1,
                @"created_at": now};
    NSString *detail = [NSString stringWithFormat:@"Created user with role %@.", roleName];
    return PIAuditWrite(self.db, actor, @"CREATE_USER", @"USER", login, @"SUCCESS", detail, e);
  } error:error];
  return saved ? created : nil;
}

// Activates or deactivates a user; deactivation ends sessions. An administrator cannot deactivate themselves.
- (BOOL)performSetActive:(BOOL)active username:(NSString *)username actor:(NSString *)actor error:(NSError **)error
{
  if (!active && [username isEqualToString:actor]) {
    if (error) {
      *error = PIMakeError(PIErrorInvalidTransition, @"You cannot deactivate your own account.");
    }
    return NO;
  }
  NSDictionary *row = [self userRowForUsername:username error:error];
  if (row == nil) {
    return NO;
  }
  int64_t userId = [row[@"id"] longLongValue];
  NSString *canonical = row[@"username"];
  NSString *sql = active ? @"UPDATE users SET active = 1, failed_attempts = 0, locked_until = NULL WHERE id = ?"
                         : @"UPDATE users SET active = 0 WHERE id = ?";
  NSString *detail = active ? @"Account activated." : @"Account deactivated.";
  BOOL saved = [self.db runInTransaction:^BOOL(NSError **e) {
    if (![self.db run:sql params:@[@(userId)] error:e]) {
      return NO;
    }
    return PIAuditWrite(self.db, actor, active ? @"ACTIVATE_USER" : @"DEACTIVATE_USER", @"USER", canonical,
                        @"SUCCESS", detail, e);
  } error:error];
  if (saved && !active) {
    [self endSessionsForUsername:canonical exceptToken:nil];
  }
  return saved;
}

@end
