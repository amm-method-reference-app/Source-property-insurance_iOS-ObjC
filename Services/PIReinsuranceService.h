#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIContext.h"

// Reinsurance: quota-share treaties and per-policy cessions computed in integer cents.
@interface PIReinsuranceService : NSObject

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db;
// Creates an active treaty; code must be unique, share 1-10000 bps, retention >= 0, year 1990-2100.
- (NSDictionary *)addTreatyCode:(NSString *)code reinsurer:(NSString *)name shareBps:(NSInteger)share retentionCents:(int64_t)retention effectiveYear:(NSInteger)year context:(PIContext *)ctx error:(NSError **)error;
// Lists treaties ordered by effective year and code, bounded.
- (NSArray *)treatiesContext:(PIContext *)ctx error:(NSError **)error;
// Cedes the share of premium and total limit above the retention to an active treaty of the policy's start year.
- (BOOL)cedePolicyId:(int64_t)policyId treatyId:(int64_t)treatyId context:(PIContext *)ctx error:(NSError **)error;
// Lists the cessions of a policy joined with treaty code and reinsurer.
- (NSArray *)cessionsForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
@end
