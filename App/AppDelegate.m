#import "AppDelegate.h"
#import "PIServices.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIConfig.h"
#import "../Core/PIError.h"
#import "../Services/PIDemoSeeder.h"
#import "../UI/PILoginViewController.h"

/// Launch argument that runs the demo seed on an empty database. Without it nothing is seeded.
static NSString *const PIAppSeedArgument = @"-seedDemo";

/// Minimal screen shown when the database cannot be opened; displays only the safe error text.
@interface PIAppStartupFailureViewController : UIViewController
@property (nonatomic, copy) NSString *message;
@end

@implementation PIAppStartupFailureViewController

- (void)viewDidLoad
{
  [super viewDidLoad];
  self.view.backgroundColor = [UIColor whiteColor];
  UILabel *label = [[UILabel alloc] initWithFrame:CGRectInset(self.view.bounds, 24.0, 0.0)];
  label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  label.numberOfLines = 0;
  label.textAlignment = NSTextAlignmentCenter;
  label.text = self.message;
  [self.view addSubview:label];
}

@end

@interface AppDelegate ()
/// Returns the Application Support directory, creating it when needed; nil on failure.
- (NSString *)applicationSupportDirectoryCreatingIfNeeded:(NSError **)error;
/// Applies Resources/schema.sql inside one transaction when schema_version is missing.
- (BOOL)ensureSchemaInDatabase:(PIDatabase *)db error:(NSError **)error;
/// Seeds the demo database only when -seedDemo was passed on the command line.
- (void)seedDemoIfRequestedWithDatabase:(PIDatabase *)db;
/// Shows the safe error text in place of the login screen.
- (void)showStartupFailure:(NSError *)error;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
  self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
  NSError *error = nil;
  NSString *supportDirectory = [self applicationSupportDirectoryCreatingIfNeeded:&error];
  if (supportDirectory == nil) {
    [self showStartupFailure:error];
    return YES;
  }

  NSString *databasePath = [supportDirectory stringByAppendingPathComponent:@"pi-demo.sqlite"];
  NSString *documentsDirectory = [supportDirectory stringByAppendingPathComponent:@"pi-documents"];
  [[NSFileManager defaultManager] createDirectoryAtPath:documentsDirectory
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];

  PIDatabase *database = [[PIDatabase alloc] initWithPath:databasePath];
  if (![database open:&error]) {
    NSLog(@"Database could not be opened: %@", error.localizedDescription);
    [self showStartupFailure:error];
    return YES;
  }
  if (![self ensureSchemaInDatabase:database error:&error]) {
    NSLog(@"Schema could not be applied: %@", error.localizedDescription);
    [database close];
    [self showStartupFailure:error];
    return YES;
  }
  [self seedDemoIfRequestedWithDatabase:database];

  NSString *configPath = [[NSBundle mainBundle] pathForResource:@"app.config" ofType:@"plist"];
  PIConfig *config = [PIConfig configFromPlistAtPath:configPath];
  PIServices *services = [[PIServices alloc] initWithDatabase:database
                                                       config:config
                                           documentsDirectory:documentsDirectory];

  PILoginViewController *login = [[PILoginViewController alloc] initWithServices:services];
  UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:login];
  self.window.rootViewController = navigation;
  [self.window makeKeyAndVisible];
  return YES;
}

- (NSString *)applicationSupportDirectoryCreatingIfNeeded:(NSError **)error
{
  NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
  if (paths.count == 0) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"The application support folder is not available.");
    }
    return nil;
  }
  NSString *directory = paths[0];
  NSFileManager *manager = [NSFileManager defaultManager];
  if (![manager fileExistsAtPath:directory]) {
    NSError *createError = nil;
    if (![manager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:&createError]) {
      if (error) {
        *error = PIMakeError(PIErrorInternal, @"The application data folder could not be created.");
      }
      return nil;
    }
  }
  return directory;
}

- (BOOL)ensureSchemaInDatabase:(PIDatabase *)db error:(NSError **)error
{
  NSError *checkError = nil;
  int64_t tables = [db scalarInt:@"SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'schema_version'"
                          params:@[] error:&checkError];
  if (checkError != nil) {
    if (error) {
      *error = checkError;
    }
    return NO;
  }
  if (tables > 0) {
    return YES;
  }

  NSString *schemaPath = [[NSBundle mainBundle] pathForResource:@"schema" ofType:@"sql"];
  NSString *schema = (schemaPath != nil) ? [NSString stringWithContentsOfFile:schemaPath
                                                                    encoding:NSUTF8StringEncoding
                                                                       error:NULL] : nil;
  if (schema.length == 0) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"The database schema is missing from the application bundle.");
    }
    return NO;
  }
  // All-or-nothing: a failure part way through leaves no partial schema behind.
  return [db runInTransaction:^BOOL(NSError **e) {
    return [db executeScript:schema error:e];
  } error:error];
}

- (void)seedDemoIfRequestedWithDatabase:(PIDatabase *)db
{
  if (![[[NSProcessInfo processInfo] arguments] containsObject:PIAppSeedArgument]) {
    return;
  }
  NSString *seedPath = [[NSBundle mainBundle] pathForResource:@"seed" ofType:@"sql"];
  if (seedPath == nil) {
    NSLog(@"Demo seed skipped: Resources/seed.sql is not in the bundle.");
    return;
  }
  NSError *seedError = nil;
  if ([PIDemoSeeder seedIfEmptyDatabase:db seedSQLPath:seedPath error:&seedError]) {
    NSLog(@"Demo seed applied to the empty database.");
  } else {
    NSLog(@"Demo seed not applied: %@", seedError.localizedDescription);
  }
}

// Shows the safe error text in place of the login screen.
- (void)showStartupFailure:(NSError *)error
{
  PIAppStartupFailureViewController *failure = [[PIAppStartupFailureViewController alloc] init];
  NSString *text = error.localizedDescription;
  failure.message = (text.length > 0) ? text : @"The application could not start.";
  self.window.rootViewController = failure;
  [self.window makeKeyAndVisible];
}

@end
