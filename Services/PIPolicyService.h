#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIConfig;
@class PIContext;

// Optimistic-lock update shared with underwriting: sets the given columns (code constants only) when version matches, bumps version and updated_at; else PIErrorConflict.
BOOL PIPolicyUpdateVersioned(PIDatabase *db, int64_t policyId, int64_t expectedVersion, NSDictionary *changes, NSError **error);

// Policy lifecycle: quote, bind, endorse, renew, cancel and reinstate, with invoices, commissions and refunds.
@interface PIPolicyService : NSObject

// Designated initializer; config supplies the underwriting ceiling and the list limit.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
// Quotes a policy on a property: QUOTED, REFERRED (referral row OPEN) or DECLINED (territory under moratorium).
- (NSDictionary *)quoteForPropertyId:(int64_t)propertyId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;
// QUOTED -> ACTIVE; creates the first invoice (due 30 days after term start) and the 10% commission atomically.
- (BOOL)bindPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
// ACTIVE only: appends an endorsement and applies the premium and contents-limit deltas.
- (BOOL)endorsePolicyId:(int64_t)policyId description:(NSString *)text premiumDeltaCents:(int64_t)delta limitDeltaCents:(int64_t)limitDelta context:(PIContext *)ctx error:(NSError **)error;
// Renews an ACTIVE policy whose term ends within 60 days of today (see createRenewalForPolicyId:asOf:).
- (NSDictionary *)renewPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
// Creates the QUOTED renewal linked by renewed_from_id when term_end is within 60 days after asOf (inclusive).
- (NSDictionary *)createRenewalForPolicyId:(int64_t)policyId asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;
// Same renewal for the RENEWAL batch job: checks PI_PERM_JOB_RUN instead of PI_PERM_POLICY_WRITE.
- (NSDictionary *)createRenewalForJobPolicyId:(int64_t)policyId asOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;
// ACTIVE -> CANCELLED with a pro rata refund request (PENDING_APPROVAL) for the unexpired days.
- (BOOL)cancelPolicyId:(int64_t)policyId reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;
// CANCELLED -> ACTIVE when cancelled within the last 30 days; pending refund requests are rejected.
- (BOOL)reinstatePolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
// Returns one policy row by id.
- (NSDictionary *)policyById:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
// Lists policies, optionally filtered by status (nil for all), bounded by the search limit.
- (NSArray *)searchPoliciesWithStatus:(NSString *)status context:(PIContext *)ctx error:(NSError **)error;
// Lists endorsements of a policy in sequence order.
- (NSArray *)endorsementsForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
@end
