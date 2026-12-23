#import <XCTest/XCTest.h>
#import "PIRatingEngine.h"

// Rates with the given factors; keeps each test body to the inputs and the expected cents.
static PIRatingResult PIRate(int64_t building, int64_t contents, int64_t liability, NSString *construction, NSInteger pc,
                             NSInteger year, NSString *territory, NSString *zone, int64_t deductible) {
    return [PIRatingEngine rateBuildingCents:building contentsCents:contents liabilityCents:liability
                                construction:construction protectionClass:pc yearBuilt:year
                                   territory:territory floodZone:zone deductibleCents:deductible];
}

@interface PIRatingTests : XCTestCase
@end

@implementation PIRatingTests

// Base case: building 1,000,000.00 = 100,000,000 cents.
// Building: 100,000,000 x 25 bps = 250,000; x 10000/10000 (MASONRY) = 250,000. No surcharges (class 1, built 1990).
// Contents 0, liability 0. Total 250,000. T1 x 10000/10000 = 250,000. No flood. Deductible 100,000 < 500,000: no credit.
// Premium = 250,000 cents. Effective rate = 250,000 x 10000 / 100,000,000 = 25 bps.
- (void)testBaseMasonryPremium {
    PIRatingResult r = PIRate(100000000, 0, 0, @"MASONRY", 1, 1990, @"T1", @"NONE", 100000);
    XCTAssertEqual(r.premiumCents, 250000);
    XCTAssertEqual(r.basisPoints, 25);
}

// FRAME factor 12000: 250,000 x 12000 / 10000 = 300,000.
- (void)testFrameConstructionFactor {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"FRAME", 1, 1990, @"T1", @"NONE", 100000).premiumCents, 300000);
}

// STEEL factor 9000: 250,000 x 9000 / 10000 = 225,000.
- (void)testSteelConstructionFactor {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"STEEL", 1, 1990, @"T1", @"NONE", 100000).premiumCents, 225000);
}

// Class 5 surcharge 1000 bps on building: 250,000 + 250,000 x 1000 / 10000 (= 25,000) = 275,000.
- (void)testProtectionClassFiveSurcharge {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"MASONRY", 5, 1990, @"T1", @"NONE", 100000).premiumCents, 275000);
}

// Class 8 surcharge 2500 bps on FRAME building 300,000: 300,000 + 300,000 x 2500 / 10000 (= 75,000) = 375,000.
- (void)testProtectionClassEightSurchargeOnFrame {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"FRAME", 8, 1990, @"T1", @"NONE", 100000).premiumCents, 375000);
}

// Class 10 on STEEL building 225,000: 225,000 + 225,000 x 2500 / 10000 (= 56,250) = 281,250.
- (void)testProtectionClassTenOnSteel {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"STEEL", 10, 1990, @"T1", @"NONE", 100000).premiumCents, 281250);
}

// Built 1960 (< 1970): 250,000 + 250,000 x 1500 / 10000 (= 37,500) = 287,500.
- (void)testAgeSurchargeBeforeNineteenSeventy {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"MASONRY", 1, 1960, @"T1", @"NONE", 100000).premiumCents, 287500);
}

// Built 1970 is not before 1970: no age surcharge, premium stays 250,000.
- (void)testNoAgeSurchargeInNineteenSeventy {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"MASONRY", 1, 1970, @"T1", @"NONE", 100000).premiumCents, 250000);
}

// Contents 50,000,000 x 40 bps = 200,000; liability 20,000,000 x 10 bps = 20,000.
// Total = 250,000 (building) + 200,000 + 20,000 = 470,000. T1, no flood, no credit: 470,000.
- (void)testContentsAndLiabilityComponents {
    PIRatingResult r = PIRate(100000000, 50000000, 20000000, @"MASONRY", 1, 1990, @"T1", @"NONE", 100000);
    XCTAssertEqual(r.premiumCents, 470000);
    XCTAssertTrue([r.detail rangeOfString:@"contents 40bps"].location != NSNotFound);
}

// Half-up rounding: contents 125 cents x 40 bps = 5,000 / 10000 = 0.5, rounds up to 1 cent.
// Total = 250,000 + 1 = 250,001.
- (void)testHalfUpRoundingOnContents {
    XCTAssertEqual(PIRate(100000000, 125, 0, @"MASONRY", 1, 1990, @"T1", @"NONE", 100000).premiumCents, 250001);
}

// Territory T3 on the 470,000 subtotal from the contents test: 470,000 x 11000 / 10000 = 517,000.
- (void)testTerritoryThreeFactor {
    XCTAssertEqual(PIRate(100000000, 50000000, 20000000, @"MASONRY", 1, 1990, @"T3", @"NONE", 100000).premiumCents, 517000);
}

// Territory T5 on base 250,000: 250,000 x 13000 / 10000 = 325,000.
- (void)testTerritoryFiveFactor {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"MASONRY", 1, 1990, @"T5", @"NONE", 100000).premiumCents, 325000);
}

// Flood AE 4000 bps on base 250,000: 250,000 + 250,000 x 4000 / 10000 (= 100,000) = 350,000.
- (void)testFloodZoneAEAddsSurcharge {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"MASONRY", 1, 1990, @"T1", @"AE", 100000).premiumCents, 350000);
}

// T2 then flood X: 250,000 x 10500 / 10000 = 262,500; flood X 500 bps: 262,500 x 500 / 10000 = 13,125; total 275,625.
- (void)testTerritoryTwoWithFloodX {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"MASONRY", 1, 1990, @"T2", @"X", 100000).premiumCents, 275625);
}

// Deductible 500,000 credit 500 bps: 250,000 - 250,000 x 500 / 10000 (= 12,500) = 237,500.
- (void)testDeductibleCreditFiveHundredBps {
    PIRatingResult r = PIRate(100000000, 0, 0, @"MASONRY", 1, 1990, @"T1", @"NONE", 500000);
    XCTAssertEqual(r.premiumCents, 237500);
    XCTAssertTrue([r.detail rangeOfString:@"deductible credit -500bps"].location != NSNotFound);
}

// Deductible 1,000,000 credit 1000 bps: 250,000 - 25,000 = 225,000.
- (void)testDeductibleCreditThousandBps {
    XCTAssertEqual(PIRate(100000000, 0, 0, @"MASONRY", 1, 1990, @"T1", @"NONE", 1000000).premiumCents, 225000);
}

// Combined case. Building 100,000,000 x 25 bps = 250,000; STEEL x 9000 / 10000 = 225,000.
// Class 9 surcharge 2500 bps: 225,000 x 2500 / 10000 = 56,250. Built 1950 (< 1970) age 1500 bps: 225,000 x 1500 / 10000 = 33,750.
// Building total = 225,000 + 56,250 + 33,750 = 315,000. Contents 50,000,000 x 40 bps = 200,000; liability 20,000,000 x 10 bps = 20,000.
// Subtotal 315,000 + 200,000 + 20,000 = 535,000. T4 x 12000 / 10000 = 642,000.
// Flood A 3000 bps: 642,000 x 3000 / 10000 = 192,600; total 834,600.
// Deductible 1,000,000 credit 1000 bps: 834,600 x 1000 / 10000 = 83,460; total 751,140.
- (void)testCombinedFactorsAllApplied {
    PIRatingResult r = PIRate(100000000, 50000000, 20000000, @"STEEL", 9, 1950, @"T4", @"A", 1000000);
    XCTAssertEqual(r.premiumCents, 751140);
    XCTAssertTrue([r.detail rangeOfString:@"flood zone A"].location != NSNotFound);
}

// Referral triggers: building above 1,000,000,000 cents is referred; equal to the limit is not.
- (void)testReferralWhenBuildingAboveLimit {
    XCTAssertTrue([PIRatingEngine needsReferralForBuildingCents:1000000001 floodZone:@"NONE" protectionClass:5 yearBuilt:1990 currentYear:2026]);
    XCTAssertFalse([PIRatingEngine needsReferralForBuildingCents:1000000000 floodZone:@"NONE" protectionClass:5 yearBuilt:1990 currentYear:2026]);
}

// Referral triggers: flood A and AE refer; X does not.
- (void)testReferralForFloodAAndAE {
    XCTAssertTrue([PIRatingEngine needsReferralForBuildingCents:100000000 floodZone:@"AE" protectionClass:5 yearBuilt:1990 currentYear:2026]);
    XCTAssertTrue([PIRatingEngine needsReferralForBuildingCents:100000000 floodZone:@"A" protectionClass:5 yearBuilt:1990 currentYear:2026]);
    XCTAssertFalse([PIRatingEngine needsReferralForBuildingCents:100000000 floodZone:@"X" protectionClass:5 yearBuilt:1990 currentYear:2026]);
}

// Referral triggers: protection class 8 refers; 7 does not. Year 1949 refers; 1950 does not.
- (void)testReferralForProtectionAndAge {
    XCTAssertTrue([PIRatingEngine needsReferralForBuildingCents:100000000 floodZone:@"NONE" protectionClass:8 yearBuilt:1990 currentYear:2026]);
    XCTAssertFalse([PIRatingEngine needsReferralForBuildingCents:100000000 floodZone:@"NONE" protectionClass:7 yearBuilt:1990 currentYear:2026]);
    XCTAssertTrue([PIRatingEngine needsReferralForBuildingCents:100000000 floodZone:@"NONE" protectionClass:5 yearBuilt:1949 currentYear:2026]);
    XCTAssertFalse([PIRatingEngine needsReferralForBuildingCents:100000000 floodZone:@"NONE" protectionClass:5 yearBuilt:1950 currentYear:2026]);
}

// Referral reasons list every trigger in order, separated by "; ".
- (void)testReferralReasonListsAllTriggers {
    NSString *reason = [PIRatingEngine referralReasonForBuildingCents:1000000001 floodZone:@"AE" protectionClass:9 yearBuilt:1940 maxBuildingCents:1000000000];
    XCTAssertEqualObjects(reason, @"building limit above underwriting maximum; flood zone AE; protection class 8 or higher; built before 1950");
}

// No trigger present gives nil, so the policy is not referred.
- (void)testReferralReasonNilWhenNoTrigger {
    XCTAssertNil([PIRatingEngine referralReasonForBuildingCents:100000000 floodZone:@"X" protectionClass:3 yearBuilt:1990 maxBuildingCents:1000000000]);
}

// Pro rata, full term: 365,000 x 365 / 365 = 365,000.
- (void)testProRataFullTermReturnsPremium {
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:365000 remainingDays:365 termDays:365], 365000);
}

// Pro rata, no days left: 0.
- (void)testProRataNoRemainingDaysIsZero {
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:365000 remainingDays:0 termDays:365], 0);
}

// Pro rata 250,000 x 182 / 365 = 124,657.53 -> 124,658 (half-up; .53 rounds up).
- (void)testProRataRoundsHalfUp {
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:250000 remainingDays:182 termDays:365], 124658);
}

// Pro rata 1000 x 1 / 3 = 333.33 -> 333; 1000 x 2 / 3 = 666.67 -> 667.
- (void)testProRataThirdsRounding {
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:1000 remainingDays:1 termDays:3], 333);
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:1000 remainingDays:2 termDays:3], 667);
}

// Pro rata exact half: 5 x 1 / 2 = 2.5 -> 3 (half away from zero for positive values).
- (void)testProRataExactHalfRoundsUp {
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:5 remainingDays:1 termDays:2], 3);
}

// Negative premium: -1000 x 1 / 3 = -333.33 -> -333 (sign preserved).
- (void)testProRataNegativeKeepsSign {
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:-1000 remainingDays:1 termDays:3], -333);
}

// Remaining days above the term are clamped to the term: 365,000 x 365 / 365 = 365,000.
- (void)testProRataClampsRemainingToTerm {
    XCTAssertEqual([PIRatingEngine pricedPremiumForEndorsementCents:365000 remainingDays:400 termDays:365], 365000);
}

@end
