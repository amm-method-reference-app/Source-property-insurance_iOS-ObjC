#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIContext.h"

/// Helpers for XCTest: temporary file databases with the schema applied, fixed clocks and fixture users.
@interface PITestSupport : NSObject
/// Returns the schema path: PI_SCHEMA_PATH env var, then the test bundle, then the source Resources folder.
+ (NSString *)schemaPath;
/// Opens a new temporary file database with Resources/schema.sql applied; nil on failure.
+ (PIDatabase *)newDatabaseWithSchema;
/// Closes the database and deletes its temporary file.
+ (void)removeDatabase:(PIDatabase *)db;
/// Inserts a user row directly (PBKDF2 with 10000 iterations, the schema minimum); returns NO on failure.
+ (BOOL)addUserToDatabase:(PIDatabase *)db role:(NSString *)role username:(NSString *)username password:(NSString *)password;
/// Same as addUserToDatabase:... on the database most recently returned by newDatabaseWithSchema.
+ (BOOL)userWithRole:(NSString *)role username:(NSString *)username password:(NSString *)password;
/// Returns the database most recently returned by newDatabaseWithSchema (nil after it was removed).
+ (PIDatabase *)currentDatabase;
/// Returns a context for the role without any login; username is test_<role lowercased>.
+ (PIContext *)contextForRole:(NSString *)role;
/// Parses "YYYY-MM-DDTHH:MM:SSZ" (UTC) into an NSDate.
+ (NSDate *)dateFromISO:(NSString *)iso;
/// Sets PIClock to the given UTC timestamp string.
+ (void)setClockToISO:(NSString *)iso;
/// Restores the real system clock.
+ (void)resetClock;
@end
