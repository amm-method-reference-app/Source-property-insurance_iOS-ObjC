#import "PIListViewController.h"
#import "PIAlert.h"

static NSString *const PIListCellIdentifier = @"PIListCell";
static const NSUInteger PIListMaxQueryLength = 80;

@interface PIListViewController () <UISearchBarDelegate>
@property (nonatomic, copy) PIListLoader loader;
@property (nonatomic, copy) PIListFormatter formatter;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, copy) NSArray *records;
@property (nonatomic, copy) NSArray<NSDictionary *> *formattedRows;
@property (nonatomic, assign) NSInteger generation;
@property (nonatomic, copy) NSString *errorText;
@end

@implementation PIListViewController

- (instancetype)initWithTitle:(NSString *)title loader:(PIListLoader)loader formatter:(PIListFormatter)formatter {
    self = [super initWithStyle:UITableViewStylePlain];
    if (self) {
        self.title = title;
        _loader = [loader copy];
        _formatter = [formatter copy];
        _records = @[];
        _formattedRows = @[];
        _searchEnabled = YES;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    self.searchBar.placeholder = self.searchPlaceholder ?: @"Search";
    self.searchBar.delegate = self;
    self.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60.0;
    self.tableView.tableHeaderView = self.searchEnabled ? self.searchBar : nil;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    // UITableViewController.refreshControl is available since iOS 6.
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reloadList) forControlEvents:UIControlEventValueChanged];

    UIView *background = [[UIView alloc] initWithFrame:self.tableView.bounds];
    background.backgroundColor = [UIColor whiteColor];
    self.emptyLabel = [[UILabel alloc] initWithFrame:CGRectInset(background.bounds, 16, 80)];
    self.emptyLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.textColor = [UIColor darkGrayColor];
    [PIAlert applyDynamicTypeToView:self.emptyLabel textStyle:UIFontTextStyleBody];
    [background addSubview:self.emptyLabel];
    self.tableView.backgroundView = background;

    if (self.actionTitle.length > 0) {
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:self.actionTitle
                                                                                  style:UIBarButtonItemStylePlain
                                                                                 target:self
                                                                                 action:@selector(actionTapped)];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [PIAlert decorateNavigationItem:self.navigationItem];
    [self reloadList];
}

+ (NSString *)normalizedQuery:(NSString *)raw {
    NSString *trimmed = [(raw ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > PIListMaxQueryLength) {
        trimmed = [trimmed substringToIndex:PIListMaxQueryLength];
    }
    return trimmed;
}

+ (NSArray *)filterRecords:(NSArray *)records query:(NSString *)query formatter:(PIListFormatter)formatter {
    NSString *needle = [self normalizedQuery:query];
    if (needle.length == 0 || formatter == nil) {
        return records;
    }
    NSMutableArray *kept = [NSMutableArray array];
    for (NSDictionary *record in records) {
        NSDictionary *row = formatter(record);
        NSString *haystack = [NSString stringWithFormat:@"%@ %@", row[@"title"] ?: @"", row[@"subtitle"] ?: @""];
        if ([haystack rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [kept addObject:record];
        }
    }
    return kept;
}

/// Runs the loader on the service queue; results older than the latest request are discarded.
- (void)reloadList {
    NSInteger generation = ++self.generation;
    NSString *query = [PIListViewController normalizedQuery:self.searchBar.text];
    PIListLoader loader = self.loader;
    PIListFormatter formatter = self.formatter;
    BOOL clientFilter = self.clientSideFilter;
    dispatch_async([PIAlert serviceQueue], ^{
        NSError *error = nil;
        NSArray *rows = loader ? loader(query, &error) : nil;
        if (rows != nil && clientFilter) {
            rows = [PIListViewController filterRecords:rows query:query formatter:formatter];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) {
                return;
            }
            [self.refreshControl endRefreshing];
            [self applyRows:rows error:error];
        });
    });
}

/// Stores rows and their formatted text, then shows the empty or error text when there is nothing to display.
- (void)applyRows:(NSArray *)rows error:(NSError *)error {
    if (rows == nil && error != nil) {
        self.records = @[];
        self.formattedRows = @[];
        self.errorText = [PIAlert safeMessageForError:error];
    } else {
        self.errorText = nil;
        PIListFormatter formatter = self.formatter;
        NSMutableArray<NSDictionary *> *formatted = [NSMutableArray arrayWithCapacity:rows.count];
        for (NSDictionary *record in rows) {
            [formatted addObject:formatter ? formatter(record) : @{}];
        }
        self.records = rows ?: @[];
        self.formattedRows = formatted;
    }
    [self.tableView reloadData];
    BOOL empty = self.formattedRows.count == 0;
    self.emptyLabel.text = empty ? (self.errorText ?: self.emptyText ?: @"No records found.") : nil;
}

- (void)actionTapped {
    PIListAction action = self.onAction;
    UIViewController *next = action ? action() : nil;
    if (next) {
        [self.navigationController pushViewController:next animated:YES];
    }
}

#pragma mark - Table view

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.formattedRows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:PIListCellIdentifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:PIListCellIdentifier];
    }
    NSDictionary *row = self.formattedRows[indexPath.row];
    cell.textLabel.text = row[@"title"];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = row[@"subtitle"];
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryType = self.onSelect ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    PIListSelection select = self.onSelect;
    UIViewController *next = select ? select(self.records[indexPath.row]) : nil;
    if (next) {
        [self.navigationController pushViewController:next animated:YES];
    }
}

#pragma mark - Search

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
    [self reloadList];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [searchBar resignFirstResponder];
    [self reloadList];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    if (searchText.length == 0) {
        [self reloadList];
    }
}

@end
