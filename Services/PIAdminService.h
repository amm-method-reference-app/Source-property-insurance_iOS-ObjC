#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIContext;

// Administration: reference lookups, job history and a safe system summary.
@interface PIAdminService : NSObject

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db;

// Lists lookup rows for a known category (CAUSE, PAYMENT_METHOD, CONSTRUCTION); ADMIN only.
- (NSArray *)lookupsForCategory:(NSString *)category context:(PIContext *)ctx error:(NSError **)error;

// Activates or deactivates one lookup code; ADMIN only, audited.
- (BOOL)setLookupActive:(BOOL)active category:(NSString *)category code:(NSString *)code context:(PIContext *)ctx error:(NSError **)error;

// Lists the most recent batch job runs (newest first, bounded).
- (NSArray *)jobRunsContext:(PIContext *)ctx error:(NSError **)error;

// Returns schema_version, row_counts per main table and database_file (basename only).
- (NSDictionary *)systemInfoContext:(PIContext *)ctx error:(NSError **)error;

@end
