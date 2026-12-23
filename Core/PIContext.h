#import <Foundation/Foundation.h>

/// Server-side actor context created by PIAuthService; passed as the first argument to every service call.
@interface PIContext : NSObject
/// Signed-in username (the only actor identity services trust).
@property (nonatomic, readonly) NSString *username;
/// Role name, one of the PIPermissions roles.
@property (nonatomic, readonly) NSString *role;
/// Session token; never logged.
@property (nonatomic, readonly) NSString *sessionToken;
/// Creates a context for the given user, role and session token.
+ (instancetype)contextWithUsername:(NSString *)username role:(NSString *)role sessionToken:(NSString *)token;
@end
