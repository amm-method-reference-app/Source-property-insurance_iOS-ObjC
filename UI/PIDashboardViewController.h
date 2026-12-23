#import <UIKit/UIKit.h>

@class PIServices;

/// Summary counts and outstanding balance from the reports service, with pull to refresh.
@interface PIDashboardViewController : UITableViewController
/// Designated initializer.
- (instancetype)initWithServices:(PIServices *)services;
@end
