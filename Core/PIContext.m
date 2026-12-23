#import "PIContext.h"

@implementation PIContext

+ (instancetype)contextWithUsername:(NSString *)username role:(NSString *)role sessionToken:(NSString *)token
{
  PIContext *context = [[PIContext alloc] init];
  context->_username = [username copy];
  context->_role = [role copy];
  context->_sessionToken = [token copy];
  return context;
}

/// Hides the session token from debug descriptions.
- (NSString *)description
{
  return [NSString stringWithFormat:@"<PIContext user=%@ role=%@>", self.username, self.role];
}

@end
