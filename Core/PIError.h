#import <Foundation/Foundation.h>

/// Error domain for every PI error.
extern NSString *const PIErrorDomain;

/// Error codes used across the application.
typedef NS_ENUM(NSInteger, PIErrorCode) {
  PIErrorValidation = 1,
  PIErrorNotFound,
  PIErrorPermissionDenied,
  PIErrorAuthentication,
  PIErrorLocked,
  PIErrorConflict,
  PIErrorInvalidTransition,
  PIErrorDatabase,
  PIErrorInternal
};

/// Builds an NSError in PIErrorDomain with a safe, user-facing message.
NSError *PIMakeError(PIErrorCode code, NSString *message);
