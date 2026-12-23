#import "PIDetailViewController.h"
#import "PIAlert.h"

static NSString *const PIDetailRowIdentifier = @"PIDetailRow";
static NSString *const PIDetailActionIdentifier = @"PIDetailAction";

@implementation PIDetailAction

+ (instancetype)actionWithTitle:(NSString *)title destructive:(BOOL)destructive work:(PIDetailActionWork)work {
    PIDetailAction *action = [[PIDetailAction alloc] init];
    action.title = title;
    action.destructive = destructive;
    action.work = work;
    return action;
}

+ (instancetype)actionWithTitle:(NSString *)title navigation:(PIDetailNavigation)navigation {
    PIDetailAction *action = [[PIDetailAction alloc] init];
    action.title = title;
    action.navigation = navigation;
    return action;
}

@end

@interface PIDetailViewController ()
@property (nonatomic, copy) PIDetailLoader loader;
@property (nonatomic, copy) NSArray<PIDetailAction *> *actions;
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *rows;
@property (nonatomic, assign) BOOL busy;
@end

@implementation PIDetailViewController

- (instancetype)initWithTitle:(NSString *)title loader:(PIDetailLoader)loader actions:(NSArray<PIDetailAction *> *)actions {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        self.title = title;
        _loader = [loader copy];
        _actions = [actions copy] ?: @[];
        _rows = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 44.0;
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reloadDetail) forControlEvents:UIControlEventValueChanged];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [PIAlert decorateNavigationItem:self.navigationItem];
    [self reloadDetail];
}

- (void)reloadDetail {
    PIDetailLoader loader = self.loader;
    dispatch_async([PIAlert serviceQueue], ^{
        NSError *error = nil;
        NSArray *rows = loader ? loader(&error) : @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.refreshControl endRefreshing];
            if (rows == nil) {
                self.rows = @[@[@"Error", [PIAlert safeMessageForError:error]]];
            } else {
                self.rows = rows;
            }
            [self.tableView reloadData];
        });
    });
}

/// Confirms, then runs the action's work on the service queue and reloads on success.
- (void)runAction:(PIDetailAction *)action {
    if (action.navigation) {
        // Every destination is pushed; this screen reloads in viewWillAppear when the user returns.
        UIViewController *next = action.navigation();
        if (next) {
            [self.navigationController pushViewController:next animated:YES];
        }
        return;
    }
    if (self.busy || action.work == nil) {
        return;
    }
    NSString *question = [NSString stringWithFormat:@"%@?", action.title];
    [PIAlert confirmTitle:question message:nil confirmTitle:action.title destructive:action.destructive from:self handler:^{
        self.busy = YES;
        [self.tableView reloadData];
        PIDetailActionWork work = action.work;
        dispatch_async([PIAlert serviceQueue], ^{
            NSError *error = work();
            dispatch_async(dispatch_get_main_queue(), ^{
                self.busy = NO;
                if (error) {
                    [self.tableView reloadData];
                    [PIAlert showError:error from:self];
                } else {
                    [self reloadDetail];
                }
            });
        });
    }];
}

#pragma mark - Table view

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.actions.count > 0 ? 2 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"Details" : @"Actions";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)(section == 0 ? self.rows.count : self.actions.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:PIDetailRowIdentifier];
        if (cell == nil) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:PIDetailRowIdentifier];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.textColor = [UIColor darkGrayColor];
            cell.detailTextLabel.numberOfLines = 0;
            [PIAlert applyDynamicTypeToView:cell.textLabel textStyle:UIFontTextStyleCaption1];
            [PIAlert applyDynamicTypeToView:cell.detailTextLabel textStyle:UIFontTextStyleBody];
        }
        NSArray<NSString *> *pair = self.rows[indexPath.row];
        cell.textLabel.text = pair.count > 0 ? pair[0] : @"";
        cell.detailTextLabel.text = pair.count > 1 ? pair[1] : @"";
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:PIDetailActionIdentifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:PIDetailActionIdentifier];
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        [PIAlert applyDynamicTypeToView:cell.textLabel textStyle:UIFontTextStyleBody];
    }
    PIDetailAction *action = self.actions[indexPath.row];
    cell.textLabel.text = action.title;
    cell.textLabel.textColor = action.destructive ? [UIColor redColor] : self.view.tintColor;
    cell.textLabel.enabled = !self.busy;
    cell.userInteractionEnabled = !self.busy;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        [self runAction:self.actions[indexPath.row]];
    }
}

@end
