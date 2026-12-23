#import <UIKit/UIKit.h>

/// Loads rows for the query on the service queue; return nil and set error on failure.
typedef NSArray *(^PIListLoader)(NSString *query, NSError **error);
/// Formats one record as @{@"title": NSString, @"subtitle": NSString}.
typedef NSDictionary *(^PIListFormatter)(NSDictionary *record);
/// Returns the screen to push for a tapped row, or nil to stay on the list.
typedef UIViewController *(^PIListSelection)(NSDictionary *record);
/// Returns the screen to push from the navigation bar button, or nil.
typedef UIViewController *(^PIListAction)(void);

/// Generic searchable, pull-to-refresh list of service records.
@interface PIListViewController : UITableViewController
/// Text shown when there are no rows (replaced by the error text when loading fails).
@property (nonatomic, copy) NSString *emptyText;
/// Placeholder of the search bar (explains what the query means on that screen).
@property (nonatomic, copy) NSString *searchPlaceholder;
/// Shows the search bar (default YES).
@property (nonatomic, assign) BOOL searchEnabled;
/// When YES the loader result is filtered locally by the query (for services that have no search).
@property (nonatomic, assign) BOOL clientSideFilter;
/// Title of the optional navigation bar button; the button calls onAction.
@property (nonatomic, copy) NSString *actionTitle;
/// Called when a row is tapped.
@property (nonatomic, copy) PIListSelection onSelect;
/// Called when the navigation bar button is tapped.
@property (nonatomic, copy) PIListAction onAction;
/// Designated initializer; the loader and formatter are required.
- (instancetype)initWithTitle:(NSString *)title loader:(PIListLoader)loader formatter:(PIListFormatter)formatter;
/// Reloads the rows using the current search text.
- (void)reloadList;
/// Keeps records whose formatted title or subtitle contains the query (case-insensitive); an empty query keeps all.
+ (NSArray *)filterRecords:(NSArray *)records query:(NSString *)query formatter:(PIListFormatter)formatter;
/// Trims whitespace and caps the query at 80 characters (the service search limit).
+ (NSString *)normalizedQuery:(NSString *)raw;
@end
