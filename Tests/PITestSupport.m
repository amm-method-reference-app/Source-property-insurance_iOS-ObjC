#import "PITestSupport.h"
#import "../Core/PIClock.h"
#import "../Core/PIDates.h"
#import "../Security/PISecurity.h"

/// Iteration count used for fixture users; the schema requires at least 10000.
static const NSUInteger PITestFixtureIterations = 10000;

// Temporary file path for each database handed out, keyed by the database pointer.
static NSMutableDictionary *PITestDatabasePaths = nil;

// Most recently created test database, used by +userWithRole:username:password:.
static PIDatabase *PITestCurrentDatabase = nil;

@implementation PITestSupport

+ (NSString *)schemaPath
{
  NSString *fromEnvironment = [[[NSProcessInfo processInfo] environment] objectForKey:@"PI_SCHEMA_PATH"];
  if (fromEnvironment.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:fromEnvironment]) {
    return fromEnvironment;
  }
  NSString *bundled = [[NSBundle bundleForClass:[self class]] pathForResource:@"schema" ofType:@"sql"];
  if (bundled.length > 0) {
    return bundled;
  }
  // Source-tree fallback: Tests/ sits next to Resources/ in the project folder.
  NSString *testsFolder = [[NSString stringWithUTF8String:__FILE__] stringByDeletingLastPathComponent];
  return [testsFolder stringByAppendingPathComponent:@"../Resources/schema.sql"];
}

+ (PIDatabase *)newDatabaseWithSchema
{
  if (PITestDatabasePaths == nil) {
    PITestDatabasePaths = [NSMutableDictionary dictionary];
  }
  NSString *fileName = [NSString stringWithFormat:@"pi-test-%@.sqlite", [[NSUUID UUID] UUIDString]];
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];

  NSString *schema = [NSString stringWithContentsOfFile:[self schemaPath] encoding:NSUTF8StringEncoding error:NULL];
  if (schema.length == 0) {
    NSLog(@"PITestSupport: schema.sql could not be read; set PI_SCHEMA_PATH");
    return nil;
  }
  PIDatabase *db = [[PIDatabase alloc] initWithPath:path];
  // Register the path first so removeDatabase: can delete the file if the steps below fail.
  PITestDatabasePaths[[NSValue valueWithNonretainedObject:db]] = path;
  NSError *error = nil;
  if (![db open:&error]) {
    NSLog(@"PITestSupport: open failed: %@", error.localizedDescription);
    [PITestSupport removeDatabase:db];
    return nil;
  }
  if (![db executeScript:schema error:&error]) {
    NSLog(@"PITestSupport: schema failed: %@", error.localizedDescription);
    [PITestSupport removeDatabase:db];
    return nil;
  }
  PITestCurrentDatabase = db;
  return db;
}

+ (void)removeDatabase:(PIDatabase *)db
{
  if (db == nil) {
    return;
  }
  NSValue *key = [NSValue valueWithNonretainedObject:db];
  NSString *path = PITestDatabasePaths[key];
  [db close];
  if (path.length > 0) {
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    // Remove the SQLite side files if they exist.
    [[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingString:@"-journal"] error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingString:@"-wal"] error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingString:@"-shm"] error:NULL];
  }
  [PITestDatabasePaths removeObjectForKey:key];
  if (PITestCurrentDatabase == db) {
    PITestCurrentDatabase = nil;
  }
}

+ (BOOL)userWithRole:(NSString *)role username:(NSString *)username password:(NSString *)password
{
  if (PITestCurrentDatabase == nil) {
    return NO;
  }
  return [self addUserToDatabase:PITestCurrentDatabase role:role username:username password:password];
}

+ (PIDatabase *)currentDatabase
{
  return PITestCurrentDatabase;
}

+ (BOOL)addUserToDatabase:(PIDatabase *)db role:(NSString *)role username:(NSString *)username password:(NSString *)password
{
  NSString *salt = [PISecurity newSaltHex];
  NSString *hash = [PISecurity pbkdf2HexForPassword:password saltHex:salt iterations:PITestFixtureIterations];
  if (salt == nil || hash == nil) {
    return NO;
  }
  NSString *sql = @"INSERT INTO users (username, display_name, role, password_hash, password_salt, hash_iterations, active, must_change_password, failed_attempts, locked_until, created_at) "
                  @"VALUES (?, ?, ?, ?, ?, ?, 1, 0, 0, NULL, ?)";
  NSArray *params = @[username, [NSString stringWithFormat:@"Test %@", username], role, hash, salt,
                      @(PITestFixtureIterations), PITimestampNowString()];
  return [db run:sql params:params error:NULL];
}

+ (PIContext *)contextForRole:(NSString *)role
{
  NSString *username = [NSString stringWithFormat:@"test_%@", [role lowercaseString]];
  return [PIContext contextWithUsername:username role:role sessionToken:@"test-token"];
}

+ (NSDate *)dateFromISO:(NSString *)iso
{
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
  formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
  return [formatter dateFromString:iso];
}

+ (void)setClockToISO:(NSString *)iso
{
  [PIClock setNowForTesting:[self dateFromISO:iso]];
}

+ (void)resetClock
{
  [PIClock setNowForTesting:nil];
}

@end
