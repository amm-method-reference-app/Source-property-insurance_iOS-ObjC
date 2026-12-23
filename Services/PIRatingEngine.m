#import "PIRatingEngine.h"
#import "PIMoney.h"

// Default underwriting ceiling used by needsReferralForBuildingCents:... (PIConfig default).
static const int64_t PIRatingDefaultMaxBuildingCents = 1000000000;

// Construction factor in bps (FRAME 12000, MASONRY 10000, STEEL 9000).
static NSInteger PIRatingConstructionBps(NSString *construction) {
    if ([construction isEqualToString:@"FRAME"]) return 12000;
    if ([construction isEqualToString:@"STEEL"]) return 9000;
    return 10000;
}

// Protection-class surcharge in bps on the building component (classes 1-4 none).
static NSInteger PIRatingProtectionBps(NSInteger pc) {
    if (pc >= 8) return 2500;
    if (pc >= 5) return 1000;
    return 0;
}

// Territory factor in bps on the total (T1 10000 ... T5 13000).
static NSInteger PIRatingTerritoryBps(NSString *territory) {
    if ([territory isEqualToString:@"T2"]) return 10500;
    if ([territory isEqualToString:@"T3"]) return 11000;
    if ([territory isEqualToString:@"T4"]) return 12000;
    if ([territory isEqualToString:@"T5"]) return 13000;
    return 10000;
}

// Flood-zone surcharge in bps on the total (NONE 0, X 500, A 3000, AE 4000).
static NSInteger PIRatingFloodBps(NSString *zone) {
    if ([zone isEqualToString:@"X"]) return 500;
    if ([zone isEqualToString:@"A"]) return 3000;
    if ([zone isEqualToString:@"AE"]) return 4000;
    return 0;
}

// Deductible credit in bps on the total (>= 1,000,000 cents: 1000; >= 500,000: 500).
static NSInteger PIRatingCreditBps(int64_t deductible) {
    if (deductible >= 1000000) return 1000;
    if (deductible >= 500000) return 500;
    return 0;
}

@implementation PIRatingEngine

// Premium arithmetic: each step is PIMoneyApplyBps (half-up), applied in the order documented in the header.
+ (PIRatingResult)rateBuildingCents:(int64_t)buildingCents contentsCents:(int64_t)contentsCents liabilityCents:(int64_t)liabilityCents
                        construction:(NSString *)construction protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year
                           territory:(NSString *)territory floodZone:(NSString *)zone deductibleCents:(int64_t)deductible {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];

    // Building: 25 bps of limit, then the construction factor.
    NSInteger constructionBps = PIRatingConstructionBps(construction);
    int64_t building = PIMoneyApplyBps(PIMoneyApplyBps(buildingCents, 25), constructionBps);
    [parts addObject:[NSString stringWithFormat:@"building 25bps x %@ %ldbps", construction, (long)constructionBps]];

    // Surcharges on the building component (both computed from the same base, not compounded).
    NSInteger protectionBps = PIRatingProtectionBps(pc);
    int64_t protectionSurcharge = protectionBps > 0 ? PIMoneyApplyBps(building, protectionBps) : 0;
    if (protectionBps > 0) {
        [parts addObject:[NSString stringWithFormat:@"protection class %ld surcharge %ldbps", (long)pc, (long)protectionBps]];
    }
    int64_t ageSurcharge = year < 1970 ? PIMoneyApplyBps(building, 1500) : 0;
    if (year < 1970) {
        [parts addObject:@"age surcharge 1500bps (built before 1970)"];
    }
    int64_t buildingTotal = building + protectionSurcharge + ageSurcharge;

    // Contents 40 bps and liability 10 bps of their limits.
    int64_t contents = PIMoneyApplyBps(contentsCents, 40);
    int64_t liability = PIMoneyApplyBps(liabilityCents, 10);
    [parts addObject:@"contents 40bps"];
    [parts addObject:@"liability 10bps"];
    int64_t total = buildingTotal + contents + liability;

    // Territory, flood zone and deductible factors on the total.
    NSInteger territoryBps = PIRatingTerritoryBps(territory);
    total = PIMoneyApplyBps(total, territoryBps);
    [parts addObject:[NSString stringWithFormat:@"territory %@ %ldbps", territory, (long)territoryBps]];

    NSInteger floodBps = PIRatingFloodBps(zone);
    if (floodBps > 0) {
        total += PIMoneyApplyBps(total, floodBps);
        [parts addObject:[NSString stringWithFormat:@"flood zone %@ +%ldbps", zone, (long)floodBps]];
    }

    NSInteger creditBps = PIRatingCreditBps(deductible);
    if (creditBps > 0) {
        total -= PIMoneyApplyBps(total, creditBps);
        [parts addObject:[NSString stringWithFormat:@"deductible credit -%ldbps", (long)creditBps]];
    }

    // Effective rate on the total limits, half-up, for display and reporting.
    int64_t limits = buildingCents + contentsCents + liabilityCents;
    NSInteger effectiveBps = 0;
    if (limits > 0) {
        effectiveBps = (NSInteger)((2 * total * 10000 + limits) / (2 * limits));
    }

    PIRatingResult result;
    result.premiumCents = total;
    result.basisPoints = effectiveBps;
    result.detail = [parts componentsJoinedByString:@"; "];
    return result;
}

// True when the building limit is above the default ceiling or any other referral trigger applies.
+ (BOOL)needsReferralForBuildingCents:(int64_t)buildingCents floodZone:(NSString *)zone protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year currentYear:(NSInteger)currentYear {
    return [self referralReasonForBuildingCents:buildingCents floodZone:zone protectionClass:pc yearBuilt:year maxBuildingCents:PIRatingDefaultMaxBuildingCents] != nil;
}

// Collects every referral trigger that applies; nil when none does.
+ (NSString *)referralReasonForBuildingCents:(int64_t)buildingCents floodZone:(NSString *)zone protectionClass:(NSInteger)pc yearBuilt:(NSInteger)year maxBuildingCents:(int64_t)maxCents {
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];
    if (buildingCents > maxCents) {
        [reasons addObject:@"building limit above underwriting maximum"];
    }
    if ([zone isEqualToString:@"A"] || [zone isEqualToString:@"AE"]) {
        [reasons addObject:[NSString stringWithFormat:@"flood zone %@", zone]];
    }
    if (pc >= 8) {
        [reasons addObject:@"protection class 8 or higher"];
    }
    if (year < 1950) {
        [reasons addObject:@"built before 1950"];
    }
    return reasons.count > 0 ? [reasons componentsJoinedByString:@"; "] : nil;
}

// Pro rata premium: round(annual * remaining / term), half away from zero; remaining clamped to 0...term.
+ (int64_t)pricedPremiumForEndorsementCents:(int64_t)annualPremiumCents remainingDays:(NSInteger)remaining termDays:(NSInteger)termDays {
    if (termDays <= 0) return 0;
    NSInteger days = remaining < 0 ? 0 : (remaining > termDays ? termDays : remaining);
    int64_t magnitude = annualPremiumCents < 0 ? -annualPremiumCents : annualPremiumCents;
    int64_t term = termDays;
    // floor(x + 1/2) computed as (2x + t) / (2t) with x = magnitude * days / term.
    int64_t rounded = (2 * magnitude * days + term) / (2 * term);
    return annualPremiumCents < 0 ? -rounded : rounded;
}

@end
