#import <UIKit/UIKit.h>

/// Alert and small UI helpers shared by every screen. All methods may be called from any thread.
@interface PIAlert : NSObject

/// Returns text that is safe to show: the localized description of a PIErrorDomain error, else a generic sentence.
+ (NSString *)safeMessageForError:(NSError *)error;

/// Shows an error alert (safe message only) from the given controller.
+ (void)showError:(NSError *)error from:(UIViewController *)host;

/// Shows an informational alert with one OK button.
+ (void)showTitle:(NSString *)title message:(NSString *)message from:(UIViewController *)host;

/// Shows an informational alert and runs completion on the main queue after OK is tapped.
+ (void)showTitle:(NSString *)title message:(NSString *)message from:(UIViewController *)host completion:(void (^)(void))completion;

/// Asks for confirmation and runs handler on the main queue only when the user confirms.
+ (void)confirmTitle:(NSString *)title message:(NSString *)message confirmTitle:(NSString *)confirmTitle destructive:(BOOL)destructive from:(UIViewController *)host handler:(void (^)(void))handler;

/// Applies a preferred (Dynamic Type) font for the text style and enables automatic font scaling where the OS supports it.
+ (void)applyDynamicTypeToView:(UIView *)view textStyle:(NSString *)textStyle;

/// Shows the signed-in user and role above the navigation title (clears the prompt when signed out).
+ (void)decorateNavigationItem:(UINavigationItem *)item;

/// Returns the front-most presented controller of host (or of the key window when host is nil).
+ (UIViewController *)frontmostControllerFrom:(UIViewController *)host;

/// Serial queue for every service call; PIDatabase holds one SQLite connection, so calls must not overlap.
+ (dispatch_queue_t)serviceQueue;

/// Returns an error that is never nil, for service calls that return NO or nil without filling the error.
+ (NSError *)errorOrFallback:(NSError *)error;

@end
