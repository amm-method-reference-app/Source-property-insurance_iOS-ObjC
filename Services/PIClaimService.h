#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"

// Claims: first notice of loss, assignment, reserves, payments, recoveries, subrogation, fraud review and settlement.
@interface PIClaimService : NSObject

// Designated initializer; config supplies the high-value payment threshold and list limit.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
// Files a claim (status OPEN) on an ACTIVE policy; loss date must be inside the term and not in the future.
- (NSDictionary *)fileClaimForPolicyId:(int64_t)policyId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;
// Lists claims, optionally filtered by status (nil for all), bounded by the search limit.
- (NSArray *)searchClaimsWithStatus:(NSString *)status context:(PIContext *)ctx error:(NSError **)error;
// Returns one claim row by id.
- (NSDictionary *)claimById:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;
// Assigns an active ADJUSTER or SUPERVISOR to an OPEN or FRAUD_REVIEW claim.
- (BOOL)assignClaimId:(int64_t)claimId toUsername:(NSString *)username context:(PIContext *)ctx error:(NSError **)error;
// Sets the outstanding reserve (>= pending payments, <= building + contents limits, claim OPEN).
- (BOOL)setReserveCents:(int64_t)cents claimId:(int64_t)claimId reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;
// Adds a free-text note to the claim activity log.
- (BOOL)addNoteClaimId:(int64_t)claimId text:(NSString *)text context:(PIContext *)ctx error:(NSError **)error;
// Creates a PENDING_APPROVAL payment within the reserve; returns the payment id (0 on failure).
- (NSInteger)requestPaymentClaimId:(int64_t)claimId payee:(NSString *)payee cents:(int64_t)cents context:(PIContext *)ctx error:(NSError **)error;
// Approves (PAID, paid and reserve bookkeeping in one transaction) or rejects a pending payment.
- (BOOL)decidePaymentId:(int64_t)paymentId approve:(BOOL)approve context:(PIContext *)ctx error:(NSError **)error;
// Records a recovery against paid amounts (recovery total must not exceed paid total).
- (BOOL)recordRecoveryClaimId:(int64_t)claimId cents:(int64_t)cents source:(NSString *)source context:(PIContext *)ctx error:(NSError **)error;
// Moves subrogation NONE -> OPEN -> RECOVERED or CLOSED.
- (BOOL)setSubrogationClaimId:(int64_t)claimId status:(NSString *)status context:(PIContext *)ctx error:(NSError **)error;
// Stores a 0-100 fraud score; score >= 60 on an OPEN claim moves it to FRAUD_REVIEW.
- (BOOL)setFraudScoreClaimId:(int64_t)claimId score:(NSInteger)score context:(PIContext *)ctx error:(NSError **)error;
// Ends fraud review: clear reopens the claim (OPEN); otherwise the claim is DENIED with reserve released.
- (BOOL)decideFraudClaimId:(int64_t)claimId clear:(BOOL)clear context:(PIContext *)ctx error:(NSError **)error;
// Settles an OPEN claim with no pending payments; reserve is released.
- (BOOL)settleClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;
// Closes a SETTLED claim.
- (BOOL)closeClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;
// Lists the most recent activity rows for a claim, bounded by the search limit.
- (NSArray *)activitiesForClaimId:(int64_t)claimId context:(PIContext *)ctx error:(NSError **)error;
@end
