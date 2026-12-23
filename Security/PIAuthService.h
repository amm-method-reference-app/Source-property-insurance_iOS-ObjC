#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"

/// Sign-in, sessions (in memory, lost on restart), lockout, password changes and user administration.
/// Every outcome is written to the audit log. Hashes, salts and passwords are never returned or logged.
@interface PIAuthService : NSObject
/// Creates the service over an open database and the loaded configuration.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
/// Verifies credentials and returns a session context; wrong password and unknown user give the same message.
- (PIContext *)loginWithUsername:(NSString *)username password:(NSString *)password error:(NSError **)error;
/// Returns the live context for a session token; expired, unknown or inactive sessions give PIErrorAuthentication.
- (PIContext *)contextForToken:(NSString *)token error:(NSError **)error;
/// Ends the session for the token; returns NO when the token is unknown.
- (BOOL)logoutToken:(NSString *)token;
/// Changes the signed-in user's own password after verifying the current one.
- (BOOL)changePasswordForContext:(PIContext *)ctx oldPassword:(NSString *)oldPw newPassword:(NSString *)newPw error:(NSError **)error;
/// Sets a new password for another user and ends that user's sessions (ADMIN only).
- (BOOL)resetPasswordForUsername:(NSString *)username newPassword:(NSString *)newPw actor:(PIContext *)ctx error:(NSError **)error;
/// Creates a user with a fresh salt and hash (ADMIN only); returns the safe user record.
- (NSDictionary *)createUserWithUsername:(NSString *)username displayName:(NSString *)name role:(NSString *)role password:(NSString *)password actor:(PIContext *)ctx error:(NSError **)error;
/// Lists users without password hash or salt (ADMIN only).
- (NSArray *)listUsersForContext:(PIContext *)ctx error:(NSError **)error;
/// Activates or deactivates a user and ends its sessions when deactivated (ADMIN only).
- (BOOL)setActive:(BOOL)active forUsername:(NSString *)username actor:(PIContext *)ctx error:(NSError **)error;
@end
