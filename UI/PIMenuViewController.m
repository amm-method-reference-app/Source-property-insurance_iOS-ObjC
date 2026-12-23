#import "PIMenuViewController.h"
#import "../App/PIServices.h"
#import "../Core/PIContext.h"
#import "../Security/PIPermissions.h"
#import "PIAlert.h"
#import "PIScreens.h"
#import "PIDashboardViewController.h"
#import "PILoginViewController.h"

static NSString *const PIMenuCellIdentifier = @"PIMenuCell";

/// One menu row; visible when any listed permission is granted (an empty list means always visible).
@interface PIMenuItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSArray<NSString *> *permissions;
@property (nonatomic, copy) UIViewController *(^makeScreen)(void);
+ (instancetype)itemWithTitle:(NSString *)title permissions:(NSArray<NSString *> *)permissions screen:(UIViewController *(^)(void))screen;
@end

@implementation PIMenuItem
+ (instancetype)itemWithTitle:(NSString *)title permissions:(NSArray<NSString *> *)permissions screen:(UIViewController *(^)(void))screen {
    PIMenuItem *item = [[PIMenuItem alloc] init];
    item.title = title;
    item.permissions = permissions ?: @[];
    item.makeScreen = screen;
    return item;
}
@end

/// A titled group of menu rows.
@interface PIMenuSection : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSArray<PIMenuItem *> *items;
+ (instancetype)sectionWithTitle:(NSString *)title items:(NSArray<PIMenuItem *> *)items;
@end

@implementation PIMenuSection
+ (instancetype)sectionWithTitle:(NSString *)title items:(NSArray<PIMenuItem *> *)items {
    PIMenuSection *section = [[PIMenuSection alloc] init];
    section.title = title;
    section.items = items;
    return section;
}
@end

@interface PIMenuViewController ()
@property (nonatomic, strong) PIServices *services;
@property (nonatomic, copy) NSArray<PIMenuSection *> *visibleSections;
@end

@implementation PIMenuViewController

- (instancetype)initWithServices:(PIServices *)services {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _services = services;
        _visibleSections = @[];
        self.title = @"Menu";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Sign Out" style:UIBarButtonItemStylePlain
                                                                             target:self action:@selector(signOutTapped)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [PIAlert decorateNavigationItem:self.navigationItem];
    self.visibleSections = [self sectionsForCurrentRole];
    [self.tableView reloadData];
}

/// Every menu row in display order; each screen is built only when its row is tapped.
- (NSArray<PIMenuSection *> *)allSections {
    PIServices *s = self.services;
    return @[
        [PIMenuSection sectionWithTitle:@"Customers" items:@[
            [PIMenuItem itemWithTitle:@"Customers" permissions:@[PI_PERM_CUSTOMER_READ] screen:^{ return [PIScreens customersScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Policies" items:@[
            [PIMenuItem itemWithTitle:@"Policies" permissions:@[PI_PERM_POLICY_READ] screen:^{ return [PIScreens policiesScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Claims" items:@[
            [PIMenuItem itemWithTitle:@"Claims" permissions:@[PI_PERM_CLAIM_READ] screen:^{ return [PIScreens claimsScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Underwriting" items:@[
            [PIMenuItem itemWithTitle:@"Referrals" permissions:@[PI_PERM_UNDERWRITE] screen:^{ return [PIScreens referralsScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Moratoriums" permissions:@[PI_PERM_UNDERWRITE] screen:^{ return [PIScreens moratoriumsScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Rating worksheets" permissions:@[PI_PERM_POLICY_READ] screen:^{ return [PIScreens ratingWorksheetsScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Billing" items:@[
            [PIMenuItem itemWithTitle:@"Overdue invoices" permissions:@[PI_PERM_BILLING_READ] screen:^{ return [PIScreens billingScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Invoices by policy" permissions:@[PI_PERM_BILLING_READ] screen:^{ return [PIScreens billingByPolicyScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Commissions" permissions:@[PI_PERM_BILLING_READ] screen:^{ return [PIScreens commissionsScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Reinsurance" items:@[
            [PIMenuItem itemWithTitle:@"Treaties" permissions:@[PI_PERM_REINSURANCE] screen:^{ return [PIScreens treatiesScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Cessions" permissions:@[PI_PERM_REINSURANCE] screen:^{ return [PIScreens cessionsScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Documents" items:@[
            [PIMenuItem itemWithTitle:@"Documents" permissions:@[PI_PERM_DOCUMENT] screen:^{ return [PIScreens documentsScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Render template" permissions:@[PI_PERM_DOCUMENT] screen:^{ return [PIScreens renderTemplateScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Tasks and Notifications" items:@[
            [PIMenuItem itemWithTitle:@"Tasks" permissions:@[] screen:^{ return [PIScreens tasksScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Notifications" permissions:@[] screen:^{ return [PIScreens notificationsScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Reports" items:@[
            [PIMenuItem itemWithTitle:@"Reports and exports" permissions:@[PI_PERM_REPORT] screen:^{ return [PIScreens reportsScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Administration" items:@[
            [PIMenuItem itemWithTitle:@"Users" permissions:@[PI_PERM_ADMIN] screen:^{ return [PIScreens usersScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Lookups" permissions:@[PI_PERM_ADMIN] screen:^{ return [PIScreens lookupsScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Audit log" permissions:@[PI_PERM_AUDIT_READ] screen:^{ return [PIScreens auditScreenWithServices:s]; }]]],
        [PIMenuSection sectionWithTitle:@"Operations" items:@[
            [PIMenuItem itemWithTitle:@"Dashboard" permissions:@[PI_PERM_REPORT] screen:^{ return (UIViewController *)[[PIDashboardViewController alloc] initWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"System information" permissions:@[PI_PERM_ADMIN] screen:^{ return [PIScreens systemInfoScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Job runs" permissions:@[PI_PERM_JOB_RUN] screen:^{ return [PIScreens jobRunsScreenWithServices:s]; }],
            [PIMenuItem itemWithTitle:@"Run a job" permissions:@[PI_PERM_JOB_RUN] screen:^{ return [PIScreens runJobScreenWithServices:s]; }]]]
    ];
}

/// Keeps only the rows and sections the current role can see; the services still enforce access.
- (NSArray<PIMenuSection *> *)sectionsForCurrentRole {
    NSMutableArray<PIMenuSection *> *sections = [NSMutableArray array];
    for (PIMenuSection *section in [self allSections]) {
        NSMutableArray<PIMenuItem *> *items = [NSMutableArray array];
        for (PIMenuItem *item in section.items) {
            if ([self canSee:item]) {
                [items addObject:item];
            }
        }
        if (items.count > 0) {
            [sections addObject:[PIMenuSection sectionWithTitle:section.title items:items]];
        }
    }
    return sections;
}

/// Convenience filter only: no session means no rows; a row needs one of its permissions.
- (BOOL)canSee:(PIMenuItem *)item {
    PIContext *ctx = self.services.context;
    if (ctx == nil) {
        return NO;
    }
    if (item.permissions.count == 0) {
        return YES;
    }
    for (NSString *permission in item.permissions) {
        if ([PIPermissions role:ctx.role grants:permission]) {
            return YES;
        }
    }
    return NO;
}

/// Confirms, ends the session and returns to the sign-in screen.
- (void)signOutTapped {
    [PIAlert confirmTitle:@"Sign out?" message:nil confirmTitle:@"Sign Out" destructive:YES from:self handler:^{
        [self.services signOut];
        UIWindow *window = [UIApplication sharedApplication].keyWindow;
        window.rootViewController = [[PILoginViewController alloc] initWithServices:self.services];
    }];
}

#pragma mark - Table view

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)self.visibleSections.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.visibleSections[section].title;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.visibleSections[section].items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:PIMenuCellIdentifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:PIMenuCellIdentifier];
        [PIAlert applyDynamicTypeToView:cell.textLabel textStyle:UIFontTextStyleBody];
    }
    cell.textLabel.text = self.visibleSections[indexPath.section].items[indexPath.row].title;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    PIMenuItem *item = self.visibleSections[indexPath.section].items[indexPath.row];
    UIViewController *screen = item.makeScreen ? item.makeScreen() : nil;
    if (screen) {
        [self.navigationController pushViewController:screen animated:YES];
    }
}

@end
