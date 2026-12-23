#import <XCTest/XCTest.h>
#import "../UI/PIFormViewController.h"
#import "../UI/PIListViewController.h"
#import "../Core/PIError.h"

/// Validation tests for PIFormViewController and the PIListViewController filtering helpers (no window needed).
@interface PIUIFormTests : XCTestCase
@end

@implementation PIUIFormTests

/// Builds a form with the given fields and no completion work.
- (PIFormViewController *)formWithFields:(NSArray<PIFormField *> *)fields {
    return [[PIFormViewController alloc] initWithFields:fields submitTitle:@"Save" completion:nil];
}

/// Asserts that validation failed with a PIErrorValidation error whose message mentions the text.
- (void)assertFailureForForm:(PIFormViewController *)form raw:(NSDictionary *)raw mentioning:(NSString *)text {
    NSError *error = nil;
    NSDictionary *values = [form validatedValuesFromRawValues:raw error:&error];
    XCTAssertNil(values);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects(error.domain, PIErrorDomain);
    XCTAssertEqual(error.code, PIErrorValidation);
    XCTAssertTrue([error.localizedDescription containsString:text], @"message was: %@", error.localizedDescription);
}

- (void)testRequiredFieldMissingFails {
    PIFormViewController *form = [self formWithFields:@[[PIFormField fieldWithKey:@"name" title:@"Name" kind:PIFormFieldText required:YES]]];
    [self assertFailureForForm:form raw:@{@"name": @"   "} mentioning:@"Name"];
    [self assertFailureForForm:form raw:@{} mentioning:@"required"];
}

- (void)testOptionalEmptyValueIsOmitted {
    PIFormViewController *form = [self formWithFields:@[[PIFormField fieldWithKey:@"name" title:@"Name" kind:PIFormFieldText required:YES],
                                                        [PIFormField fieldWithKey:@"email" title:@"Email" kind:PIFormFieldText required:NO]]];
    NSError *error = nil;
    NSDictionary *values = [form validatedValuesFromRawValues:@{@"name": @"  Ada  ", @"email": @" "} error:&error];
    XCTAssertNil(error);
    XCTAssertEqualObjects(values, @{@"name": @"Ada"});
}

- (void)testMoneyIsParsedToCents {
    PIFormViewController *form = [self formWithFields:@[[PIFormField fieldWithKey:@"amount" title:@"Amount" kind:PIFormFieldMoney required:YES]]];
    NSError *error = nil;
    NSDictionary *values = [form validatedValuesFromRawValues:@{@"amount": @"1234.50"} error:&error];
    XCTAssertNil(error);
    XCTAssertEqualObjects(values[@"amount"], @123450);
    values = [form validatedValuesFromRawValues:@{@"amount": @"7"} error:&error];
    XCTAssertEqualObjects(values[@"amount"], @700);
}

- (void)testInvalidMoneyFails {
    PIFormViewController *form = [self formWithFields:@[[PIFormField fieldWithKey:@"amount" title:@"Amount" kind:PIFormFieldMoney required:YES]]];
    for (NSString *bad in @[@"abc", @"12.345", @"-5"]) {
        [self assertFailureForForm:form raw:@{@"amount": bad} mentioning:@"Amount"];
    }
}

- (void)testDateValidation {
    PIFormViewController *form = [self formWithFields:@[[PIFormField fieldWithKey:@"due" title:@"Due" kind:PIFormFieldDate required:YES]]];
    NSError *error = nil;
    NSDictionary *values = [form validatedValuesFromRawValues:@{@"due": @"2024-02-29"} error:&error];
    XCTAssertEqualObjects(values[@"due"], @"2024-02-29");
    [self assertFailureForForm:form raw:@{@"due": @"2023-02-29"} mentioning:@"Due"];
    [self assertFailureForForm:form raw:@{@"due": @"2024-13-01"} mentioning:@"date"];
    [self assertFailureForForm:form raw:@{@"due": @"01/02/2024"} mentioning:@"date"];
}

- (void)testChoiceMustBeListed {
    PIFormViewController *form = [self formWithFields:@[[PIFormField choiceWithKey:@"zone" title:@"Zone" choices:@[@"NONE", @"X", @"A", @"AE"]]]];
    NSError *error = nil;
    NSDictionary *values = [form validatedValuesFromRawValues:@{@"zone": @"AE"} error:&error];
    XCTAssertEqualObjects(values[@"zone"], @"AE");
    [self assertFailureForForm:form raw:@{@"zone": @"Z9"} mentioning:@"Zone"];
    [self assertFailureForForm:form raw:@{@"zone": @""} mentioning:@"required"];
}

- (void)testIntegerRange {
    PIFormViewController *form = [self formWithFields:@[[PIFormField integerWithKey:@"n" title:@"Installments" minimum:2 maximum:12]]];
    NSError *error = nil;
    NSDictionary *values = [form validatedValuesFromRawValues:@{@"n": @"12"} error:&error];
    XCTAssertEqualObjects(values[@"n"], @12);
    [self assertFailureForForm:form raw:@{@"n": @"1"} mentioning:@"between"];
    [self assertFailureForForm:form raw:@{@"n": @"13"} mentioning:@"between"];
    [self assertFailureForForm:form raw:@{@"n": @"4.5"} mentioning:@"whole number"];
}

- (void)testSecureFieldKeepsSpaces {
    PIFormField *secret = [PIFormField fieldWithKey:@"pw" title:@"Password" kind:PIFormFieldText required:YES];
    secret.secure = YES;
    PIFormViewController *form = [self formWithFields:@[secret]];
    NSError *error = nil;
    NSDictionary *values = [form validatedValuesFromRawValues:@{@"pw": @" a b "} error:&error];
    XCTAssertEqualObjects(values[@"pw"], @" a b ");
}

- (void)testFirstProblemIsReportedInFieldOrder {
    PIFormViewController *form = [self formWithFields:@[[PIFormField fieldWithKey:@"a" title:@"Alpha" kind:PIFormFieldText required:YES],
                                                        [PIFormField fieldWithKey:@"b" title:@"Beta" kind:PIFormFieldText required:YES]]];
    [self assertFailureForForm:form raw:@{} mentioning:@"Alpha"];
}

#pragma mark - List helpers

/// Formatter that mirrors the production shape: title plus subtitle.
- (PIListFormatter)formatter {
    return ^NSDictionary *(NSDictionary *record) {
        return @{@"title": record[@"name"] ?: @"", @"subtitle": record[@"city"] ?: @""};
    };
}

- (void)testNormalizedQueryTrimsAndCaps {
    XCTAssertEqualObjects([PIListViewController normalizedQuery:@"  smith \n"], @"smith");
    XCTAssertEqualObjects([PIListViewController normalizedQuery:nil], @"");
    NSString *longText = [@"" stringByPaddingToLength:200 withString:@"x" startingAtIndex:0];
    XCTAssertEqual([PIListViewController normalizedQuery:longText].length, (NSUInteger)80);
}

- (void)testFilterRecordsIsCaseInsensitiveOverTitleAndSubtitle {
    NSArray *records = @[@{@"name": @"Ada Lovelace", @"city": @"London"},
                         @{@"name": @"Grace Hopper", @"city": @"New York"},
                         @{@"name": @"Alan Turing", @"city": @"Wilmslow"}];
    NSArray *byName = [PIListViewController filterRecords:records query:@"GRACE" formatter:[self formatter]];
    XCTAssertEqual(byName.count, (NSUInteger)1);
    XCTAssertEqualObjects(byName[0][@"name"], @"Grace Hopper");
    NSArray *byCity = [PIListViewController filterRecords:records query:@"lon" formatter:[self formatter]];
    XCTAssertEqual(byCity.count, (NSUInteger)1);
    XCTAssertEqualObjects(byCity[0][@"name"], @"Ada Lovelace");
    XCTAssertEqual([PIListViewController filterRecords:records query:@"zzz" formatter:[self formatter]].count, (NSUInteger)0);
}

- (void)testEmptyQueryKeepsEverything {
    NSArray *records = @[@{@"name": @"A", @"city": @"B"}, @{@"name": @"C", @"city": @"D"}];
    XCTAssertEqual([PIListViewController filterRecords:records query:@"   " formatter:[self formatter]].count, (NSUInteger)2);
    XCTAssertEqual([PIListViewController filterRecords:records query:nil formatter:[self formatter]].count, (NSUInteger)2);
}

@end

