#import <Foundation/Foundation.h>

// Result of rating one property. detail = semicolon-separated factors actually applied.
typedef struct { int64_t premiumCents; NSInteger basisPoints; NSString *detail; } PIRatingResult;

// Pure rating and referral rules (no database access). All money in integer cents.
@interface PIRatingEngine : NSObject
// Annual premium from limits and property factors (CONTRACT_DECISIONS rating basis).
+ (PIRatingResult)rateBuildingCents:(int64_t)buildingCents contentsCents:(int64_t)contentsCents liabilityCents:(int64_t)liabilityCents
                        construction:(NSString *)construction protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year
                           territory:(NSString *)territory floodZone:(NSString *)zone deductibleCents:(int64_t)deductible;
// YES when referral is needed, using the default maxUnderwriteLimitCents (1000000000); currentYear is unused.
+ (BOOL)needsReferralForBuildingCents:(int64_t)buildingCents floodZone:(NSString *)zone protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year currentYear:(NSInteger)currentYear;
// Referral reasons joined by "; " using an explicit building limit (from PIConfig), or nil when no referral is needed.
+ (NSString *)referralReasonForBuildingCents:(int64_t)buildingCents floodZone:(NSString *)zone protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year maxBuildingCents:(int64_t)maxCents;
// Pro rata premium for remainingDays of termDays (half-up, remaining clamped to 0...termDays, sign preserved).
+ (int64_t)pricedPremiumForEndorsementCents:(int64_t)annualPremiumCents remainingDays:(NSInteger)remaining termDays:(NSInteger)termDays;
@end
