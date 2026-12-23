#import "PIError.h"

NSString *const PIErrorDomain = @"PIErrorDomain";

NSError *PIMakeError(PIErrorCode code, NSString *message)
{
  NSString *text = message.length > 0 ? message : @"An unexpected error occurred.";
  return [NSError errorWithDomain:PIErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey: text}];
}
