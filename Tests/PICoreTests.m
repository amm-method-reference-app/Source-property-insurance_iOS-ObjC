#import <XCTest/XCTest.h>
#import <math.h>
#import "../Core/PIError.h"
#import "../Core/PIMoney.h"
#import "../Core/PIDates.h"
#import "../Core/PIClock.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"
#import "PITestSupport.h"

@interface PICoreTests : XCTestCase
@end

@implementation PICoreTests

- (void)tearDown
{
  [PITestSupport resetClock];
  [super tearDown];
}

#pragma mark - Money

- (void)testMoneyParseAcceptsValidAmounts
{
  BOOL ok = NO;
  XCTAssertEqual(PIMoneyParseString(@"1234.5", &ok), 123450LL);
  XCTAssertTrue(ok);
  XCTAssertEqual(PIMoneyParseString(@"0", &ok), 0LL);
  XCTAssertTrue(ok);
  XCTAssertEqual(PIMoneyParseString(@"  12.34 ", &ok), 1234LL);
  XCTAssertTrue(ok);
  XCTAssertEqual(PIMoneyParseString(@"1,234.50", &ok), 123450LL);
  XCTAssertTrue(ok);
  XCTAssertEqual(PIMoneyParseString(@".5", &ok), 50LL);
  XCTAssertTrue(ok);
  XCTAssertEqual(PIMoneyParseString(@"7.", &ok), 700LL);
  XCTAssertTrue(ok);
}

- (void)testMoneyParseRejectsInvalidAmounts
{
  NSArray *bad = @[@"", @"   ", @"-5", @"+5", @"1.234", @"abc", @"12a", @"1.2.3", @".", @"1e5", @"$5", @"99999999999999999"];
  for (NSString *text in bad) {
    BOOL ok = YES;
    (void)PIMoneyParseString(text, &ok);
    XCTAssertFalse(ok, @"should reject '%@'", text);
  }
  BOOL ok = YES;
  (void)PIMoneyParseString(nil, &ok);
  XCTAssertFalse(ok);
  // A NULL ok pointer must not crash.
  XCTAssertEqual(PIMoneyParseString(@"abc", NULL), 0LL);
}

- (void)testMoneyFormat
{
  XCTAssertEqualObjects(PIMoneyFormatCents(123450), @"1,234.50");
  XCTAssertEqualObjects(PIMoneyFormatCents(0), @"0.00");
  XCTAssertEqualObjects(PIMoneyFormatCents(5), @"0.05");
  XCTAssertEqualObjects(PIMoneyFormatCents(100), @"1.00");
  XCTAssertEqualObjects(PIMoneyFormatCents(100000000), @"1,000,000.00");
  XCTAssertEqualObjects(PIMoneyFormatCents(-123450), @"-1,234.50");
}

- (void)testMoneyRoundTrip
{
  int64_t samples[] = {0, 1, 99, 100, 101, 99999, 123456789};
  for (size_t i = 0; i < sizeof(samples) / sizeof(samples[0]); i++) {
    BOOL ok = NO;
    int64_t parsed = PIMoneyParseString(PIMoneyFormatCents(samples[i]), &ok);
    XCTAssertTrue(ok);
    XCTAssertEqual(parsed, samples[i]);
  }
}

- (void)testMoneyApplyBpsRoundsHalfUp
{
  XCTAssertEqual(PIMoneyApplyBps(10000, 25), 25LL);
  XCTAssertEqual(PIMoneyApplyBps(1, 5000), 1LL);       // 0.5 rounds up
  XCTAssertEqual(PIMoneyApplyBps(1, 4999), 0LL);       // 0.4999 rounds down
  XCTAssertEqual(PIMoneyApplyBps(3, 5000), 2LL);       // 1.5 rounds up
  XCTAssertEqual(PIMoneyApplyBps(0, 1000), 0LL);
  XCTAssertEqual(PIMoneyApplyBps(100000, 0), 0LL);
  XCTAssertEqual(PIMoneyApplyBps(5000000, 12000), 6000000LL);
  XCTAssertEqual(PIMoneyApplyBps(-3, 5000), -2LL);     // symmetric for negative deltas
}

- (void)testMoneyApplyPercent
{
  XCTAssertEqual(PIMoneyApplyPercent(1000, 10), 100LL);
  XCTAssertEqual(PIMoneyApplyPercent(1050, 10), 105LL);
  XCTAssertEqual(PIMoneyApplyPercent(5, 10), 1LL);     // 0.5 rounds up
  XCTAssertEqual(PIMoneyApplyPercent(4, 10), 0LL);
}

#pragma mark - Dates

- (void)testDateValidation
{
  XCTAssertTrue(PIDateIsValid(@"2024-02-29"));
  XCTAssertFalse(PIDateIsValid(@"2023-02-29"));
  XCTAssertFalse(PIDateIsValid(@"1900-02-29"));
  XCTAssertTrue(PIDateIsValid(@"2000-02-29"));
  XCTAssertFalse(PIDateIsValid(@"2024-13-01"));
  XCTAssertFalse(PIDateIsValid(@"2024-00-10"));
  XCTAssertFalse(PIDateIsValid(@"2024-04-31"));
  XCTAssertFalse(PIDateIsValid(@"2024-4-1"));
  XCTAssertFalse(PIDateIsValid(@"2024/04/01"));
  XCTAssertFalse(PIDateIsValid(@"2024-04-01 "));
  XCTAssertFalse(PIDateIsValid(@""));
  XCTAssertFalse(PIDateIsValid(nil));
  XCTAssertFalse(PIDateIsValid(@"abcd-ef-gh"));
}

- (void)testDateAddDays
{
  XCTAssertEqualObjects(PIDateAddDays(@"2024-02-28", 1), @"2024-02-29");
  XCTAssertEqualObjects(PIDateAddDays(@"2023-12-31", 1), @"2024-01-01");
  XCTAssertEqualObjects(PIDateAddDays(@"2024-03-01", -1), @"2024-02-29");
  XCTAssertEqualObjects(PIDateAddDays(@"2023-03-01", -1), @"2023-02-28");
  XCTAssertEqualObjects(PIDateAddDays(@"2024-01-01", 366), @"2025-01-01");
  XCTAssertEqualObjects(PIDateAddDays(@"2024-05-05", 0), @"2024-05-05");
  XCTAssertNil(PIDateAddDays(@"not-a-date", 1));
}

- (void)testDateAddMonthsClampsToMonthEnd
{
  XCTAssertEqualObjects(PIDateAddMonths(@"2024-01-31", 1), @"2024-02-29");
  XCTAssertEqualObjects(PIDateAddMonths(@"2023-01-31", 1), @"2023-02-28");
  XCTAssertEqualObjects(PIDateAddMonths(@"2024-02-29", 12), @"2025-02-28");
  XCTAssertEqualObjects(PIDateAddMonths(@"2024-03-31", -1), @"2024-02-29");
  XCTAssertEqualObjects(PIDateAddMonths(@"2024-11-15", 3), @"2025-02-15");
  XCTAssertEqualObjects(PIDateAddMonths(@"2024-01-15", -1), @"2023-12-15");
  XCTAssertEqualObjects(PIDateAddMonths(@"2024-06-10", 0), @"2024-06-10");
  XCTAssertNil(PIDateAddMonths(@"2024-02-30", 1));
}

- (void)testDateDaysBetween
{
  XCTAssertEqual(PIDateDaysBetween(@"2024-01-01", @"2025-01-01"), 366);
  XCTAssertEqual(PIDateDaysBetween(@"2023-01-01", @"2024-01-01"), 365);
  XCTAssertEqual(PIDateDaysBetween(@"2024-03-01", @"2024-02-28"), -2);
  XCTAssertEqual(PIDateDaysBetween(@"2024-05-05", @"2024-05-05"), 0);
  XCTAssertEqual(PIDateDaysBetween(@"1970-01-01", @"2000-03-01"), 11017);
  XCTAssertEqual(PIDateDaysBetween(@"bad", @"2024-01-01"), 0);
}

#pragma mark - Clock

- (void)testClockOverrideDrivesDateStrings
{
  [PITestSupport setClockToISO:@"2025-06-15T13:45:10Z"];
  XCTAssertEqualObjects(PIDateTodayString(), @"2025-06-15");
  XCTAssertEqualObjects(PITimestampNowString(), @"2025-06-15T13:45:10Z");
  XCTAssertEqualObjects([PIClock now], [PITestSupport dateFromISO:@"2025-06-15T13:45:10Z"]);
}

- (void)testClockUsesUTCNotLocalTimeZone
{
  [PITestSupport setClockToISO:@"2025-12-31T23:59:59Z"];
  XCTAssertEqualObjects(PIDateTodayString(), @"2025-12-31");
  [PITestSupport setClockToISO:@"2026-01-01T00:00:00Z"];
  XCTAssertEqualObjects(PIDateTodayString(), @"2026-01-01");
}

- (void)testClockRestoresRealTime
{
  [PITestSupport setClockToISO:@"2001-01-01T00:00:00Z"];
  [PITestSupport resetClock];
  NSTimeInterval difference = fabs([[PIClock now] timeIntervalSinceNow]);
  XCTAssertLessThan(difference, 5.0);
  XCTAssertTrue(PIDateIsValid(PIDateTodayString()));
}

#pragma mark - Config

- (void)testConfigDefaults
{
  PIConfig *config = [PIConfig defaultConfig];
  XCTAssertEqual(config.lockoutThreshold, 5);
  XCTAssertEqual(config.lockoutMinutes, 15);
  XCTAssertEqual(config.sessionMinutes, 30);
  XCTAssertEqual(config.passwordHashIterations, 20000);
  XCTAssertEqual(config.searchLimit, 200);
  XCTAssertEqual(config.highValuePaymentCents, 500000LL);
  XCTAssertEqual(config.maxUnderwriteLimitCents, 1000000000LL);
}

- (void)testConfigFromPlistOverridesAndFallsBack
{
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"pi-config-%@.plist", [[NSUUID UUID] UUIDString]]];
  NSDictionary *values = @{@"lockoutThreshold": @3,
                           @"sessionMinutes": @45,
                           @"highValuePaymentCents": @750000,
                           @"searchLimit": @"not a number",     // wrong type -> default
                           @"passwordHashIterations": @5};      // below the schema minimum -> default
  XCTAssertTrue([values writeToFile:path atomically:YES]);
  PIConfig *config = [PIConfig configFromPlistAtPath:path];
  XCTAssertEqual(config.lockoutThreshold, 3);
  XCTAssertEqual(config.sessionMinutes, 45);
  XCTAssertEqual(config.highValuePaymentCents, 750000LL);
  XCTAssertEqual(config.lockoutMinutes, 15);
  XCTAssertEqual(config.searchLimit, 200);
  XCTAssertEqual(config.passwordHashIterations, 20000);
  [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
}

- (void)testConfigMissingOrInvalidFileGivesDefaults
{
  PIConfig *missing = [PIConfig configFromPlistAtPath:@"/nonexistent/path/app.config.plist"];
  XCTAssertEqual(missing.lockoutThreshold, 5);
  PIConfig *nilPath = [PIConfig configFromPlistAtPath:nil];
  XCTAssertEqual(nilPath.sessionMinutes, 30);

  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"pi-bad-%@.plist", [[NSUUID UUID] UUIDString]]];
  [@"this is not a plist" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
  PIConfig *invalid = [PIConfig configFromPlistAtPath:path];
  XCTAssertEqual(invalid.lockoutMinutes, 15);
  [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
}

#pragma mark - Errors and context

- (void)testErrorHelper
{
  NSError *error = PIMakeError(PIErrorConflict, @"Already exists.");
  XCTAssertEqualObjects(error.domain, PIErrorDomain);
  XCTAssertEqual(error.code, PIErrorConflict);
  XCTAssertEqualObjects(error.localizedDescription, @"Already exists.");
  NSError *fallback = PIMakeError(PIErrorInternal, nil);
  XCTAssertTrue(fallback.localizedDescription.length > 0);
}

- (void)testContextDescriptionHidesToken
{
  PIContext *context = [PIContext contextWithUsername:@"alice" role:@"ADMIN" sessionToken:@"secret-token-value"];
  XCTAssertEqualObjects(context.username, @"alice");
  XCTAssertEqualObjects(context.role, @"ADMIN");
  XCTAssertEqualObjects(context.sessionToken, @"secret-token-value");
  XCTAssertTrue([context.description rangeOfString:@"secret-token-value"].location == NSNotFound);
}

@end
