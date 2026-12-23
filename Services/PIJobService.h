#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIConfig;
@class PIContext;

// Repeatable batch jobs (RENEWAL, EXPIRATION, FRAUD, PAYMENT, RESERVE); each run is recorded in job_runs.
@interface PIJobService : NSObject

// Designated initializer; config is kept for policy rules that depend on settings.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;

// Runs one named job as of a date once per date; a repeat returns the stored SUCCESS summary. Returns status, processed_count, message, as_of.
- (NSDictionary *)runJobNamed:(NSString *)name asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;

// Returns the five job names in run order.
- (NSArray *)jobNames;

@end
