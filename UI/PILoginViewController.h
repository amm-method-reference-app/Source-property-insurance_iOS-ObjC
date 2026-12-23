#import <UIKit/UIKit.h>

@class PIServices;

/// Sign-in screen; replaces the window root with the menu on success.
@interface PILoginViewController : UIViewController

/// Designated initializer; services supply the auth service, database and session container.
- (instancetype)initWithServices:(PIServices *)services;

@end
