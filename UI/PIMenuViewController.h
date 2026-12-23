#import <UIKit/UIKit.h>

@class PIServices;

/// Role-filtered home menu grouped by area; the services still enforce every permission.
@interface PIMenuViewController : UITableViewController
/// Designated initializer.
- (instancetype)initWithServices:(PIServices *)services;
@end
