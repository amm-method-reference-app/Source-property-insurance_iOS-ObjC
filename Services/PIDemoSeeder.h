#import <Foundation/Foundation.h>

@class PIDatabase;

// app_config key and value that mark a database as the synthetic demo database.
extern NSString *const PIDemoDatabaseLabelKey;
extern NSString *const PIDemoDatabaseLabelValue;
// Exact phrase required by resetDemoDatabase:confirmationPhrase:error:.
extern NSString *const PIDemoResetPhrase;

// Loads synthetic demo data into an empty, demo-labelled database and resets it on explicit request.
@interface PIDemoSeeder : NSObject

// Inserts the DATABASE_LABEL row (idempotent); called by the app when it creates a brand-new demo database, never for real data.
+ (BOOL)markAsDemoDatabase:(PIDatabase *)db error:(NSError **)error;

// Runs the seed SQL file only when customers, users and policies are all empty and the demo label row is present.
+ (BOOL)seedIfEmptyDatabase:(PIDatabase *)db seedSQLPath:(NSString *)path error:(NSError **)error;

// Deletes all operational data in FK-safe order inside one transaction; needs the exact phrase and the demo label row.
+ (BOOL)resetDemoDatabase:(PIDatabase *)db confirmationPhrase:(NSString *)phrase error:(NSError **)error;

@end
