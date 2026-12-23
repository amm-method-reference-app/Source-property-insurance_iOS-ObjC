#import "PIDashboardViewController.h"
#import "../App/PIServices.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"
#import "../Core/PIMoney.h"
#import "PIAlert.h"

static NSString *const PIDashboardCellIdentifier = @"PIDashboardCell";

/// Reads an integer count from a service dictionary; NULL or missing values read as zero.
static int64_t PIDashboardCount(NSDictionary *counts, NSString *key) {
    id value = counts[key];
    return [value isKindOfClass:[NSNumber class]] ? [value longLongValue] : 0;
}

@interface PIDashboardViewController ()
@property (nonatomic, strong) PIServices *services;
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *rows;   // each row is @[label, value]
@end

@implementation PIDashboardViewController

- (instancetype)initWithServices:(PIServices *)services {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _services = services;
        _rows = @[];
        self.title = @"Dashboard";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 44.0;
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reloadDashboard) forControlEvents:UIControlEventValueChanged];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [PIAlert decorateNavigationItem:self.navigationItem];
    [self reloadDashboard];
}

/// Loads the counts on the service queue and formats them for display on the main queue.
- (void)reloadDashboard {
    PIServices *services = self.services;
    dispatch_async([PIAlert serviceQueue], ^{
        NSError *error = nil;
        PIContext *ctx = services.context;
        NSDictionary *counts = nil;
        if (ctx != nil) {
            counts = [services.reports dashboardCountsContext:ctx error:&error];
        } else {
            error = PIMakeError(PIErrorAuthentication, @"Your session has ended. Please sign in again.");
        }
        NSArray<NSArray<NSString *> *> *rows = counts ? [self rowsForCounts:counts] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.refreshControl endRefreshing];
            if (rows == nil) {
                [PIAlert showError:[PIAlert errorOrFallback:error] from:self];
                return;
            }
            self.rows = rows;
            [self.tableView reloadData];
        });
    });
}

/// Maps the service keys to display rows; money is formatted from cents.
- (NSArray<NSArray<NSString *> *> *)rowsForCounts:(NSDictionary *)counts {
    return @[
        @[@"Active policies", [NSString stringWithFormat:@"%lld", PIDashboardCount(counts, @"active_policies")]],
        @[@"Open claims", [NSString stringWithFormat:@"%lld", PIDashboardCount(counts, @"open_claims")]],
        @[@"Overdue invoices", [NSString stringWithFormat:@"%lld", PIDashboardCount(counts, @"overdue_invoices")]],
        @[@"Open referrals", [NSString stringWithFormat:@"%lld", PIDashboardCount(counts, @"open_referrals")]],
        @[@"Outstanding balance", PIMoneyFormatCents(PIDashboardCount(counts, @"outstanding_cents"))],
    ];
}

#pragma mark - Table view

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.rows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:PIDashboardCellIdentifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:PIDashboardCellIdentifier];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        [PIAlert applyDynamicTypeToView:cell.textLabel textStyle:UIFontTextStyleBody];
        [PIAlert applyDynamicTypeToView:cell.detailTextLabel textStyle:UIFontTextStyleBody];
    }
    NSArray<NSString *> *row = self.rows[indexPath.row];
    cell.textLabel.text = row[0];
    cell.detailTextLabel.text = row[1];
    return cell;
}

@end
