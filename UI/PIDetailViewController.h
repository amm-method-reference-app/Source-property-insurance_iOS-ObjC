#import <UIKit/UIKit.h>

/// Loads the key/value rows on the service queue: an array of @[label, value] string pairs, or nil with error.
typedef NSArray *(^PIDetailLoader)(NSError **error);
/// Runs an action on the service queue; returns nil on success or the error to show.
typedef NSError *(^PIDetailActionWork)(void);
/// Returns a screen to open instead of running work (for actions that need input), or nil.
typedef UIViewController *(^PIDetailNavigation)(void);

/// One button on a detail screen: either background work, or navigation to another screen.
@interface PIDetailAction : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) BOOL destructive;
@property (nonatomic, copy) PIDetailActionWork work;
@property (nonatomic, copy) PIDetailNavigation navigation;
/// Creates an action that confirms, runs work, then refreshes the screen.
+ (instancetype)actionWithTitle:(NSString *)title destructive:(BOOL)destructive work:(PIDetailActionWork)work;
/// Creates an action that pushes, or presents for a PIFormViewController, the returned screen.
+ (instancetype)actionWithTitle:(NSString *)title navigation:(PIDetailNavigation)navigation;
@end

/// Read-only record screen: key/value rows followed by action buttons; reloads after a successful action.
@interface PIDetailViewController : UITableViewController
/// Designated initializer.
- (instancetype)initWithTitle:(NSString *)title loader:(PIDetailLoader)loader actions:(NSArray<PIDetailAction *> *)actions;
/// Reloads the rows from the loader.
- (void)reloadDetail;
@end
