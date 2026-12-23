#import <XCTest/XCTest.h>
#import "../Security/PISecurity.h"
#import "../Security/PIPermissions.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIError.h"
#import "../Core/PIContext.h"
#import "PITestSupport.h"

@interface PISecurityTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@end

@implementation PISecurityTests

- (void)setUp
{
  [super setUp];
  self.db = [PITestSupport newDatabaseWithSchema];
  XCTAssertNotNil(self.db);
}

- (void)tearDown
{
  [PITestSupport removeDatabase:self.db];
  self.db = nil;
  [super tearDown];
}

#pragma mark - PBKDF2

- (void)testPBKDF2KnownAnswerOneIteration
{
  // RFC 6070-style vector for PBKDF2-HMAC-SHA256: password "password", salt "salt" (hex 73616c74), 1 iteration.
  NSString *hex = [PISecurity pbkdf2HexForPassword:@"password" saltHex:@"73616c74" iterations:1];
  XCTAssertEqualObjects(hex, @"120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b");
}

- (void)testPBKDF2KnownAnswerFourThousandIterations
{
  NSString *hex = [PISecurity pbkdf2HexForPassword:@"password" saltHex:@"73616c74" iterations:4096];
  XCTAssertEqualObjects(hex, @"c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a");
}

- (void)testPBKDF2RejectsInvalidInputs
{
  XCTAssertNil([PISecurity pbkdf2HexForPassword:@"password" saltHex:@"xyz" iterations:1]);
  XCTAssertNil([PISecurity pbkdf2HexForPassword:@"password" saltHex:@"abc" iterations:1]);
  XCTAssertNil([PISecurity pbkdf2HexForPassword:@"password" saltHex:@"" iterations:1]);
  XCTAssertNil([PISecurity pbkdf2HexForPassword:@"password" saltHex:@"73616c74" iterations:0]);
  XCTAssertNil([PISecurity pbkdf2HexForPassword:@"" saltHex:@"73616c74" iterations:1]);
}

- (void)testPasswordMatchAndMismatch
{
  NSString *salt = [PISecurity newSaltHex];
  NSString *hash = [PISecurity pbkdf2HexForPassword:@"Correct-Horse-42" saltHex:salt iterations:10000];
  XCTAssertNotNil(hash);
  XCTAssertTrue([PISecurity password:@"Correct-Horse-42" matchesHash:hash saltHex:salt iterations:10000]);
  XCTAssertFalse([PISecurity password:@"Correct-Horse-43" matchesHash:hash saltHex:salt iterations:10000]);
  XCTAssertFalse([PISecurity password:@"Correct-Horse-42" matchesHash:hash saltHex:salt iterations:10001]);
  XCTAssertFalse([PISecurity password:@"Correct-Horse-42" matchesHash:@"" saltHex:salt iterations:10000]);
  XCTAssertFalse([PISecurity password:@"Correct-Horse-42" matchesHash:nil saltHex:salt iterations:10000]);
}

- (void)testSaltsAndTokensAreUniqueAndWellFormed
{
  NSString *saltA = [PISecurity newSaltHex];
  NSString *saltB = [PISecurity newSaltHex];
  XCTAssertEqual(saltA.length, 32u);
  XCTAssertNotEqualObjects(saltA, saltB);

  NSString *tokenA = [PISecurity newSessionTokenHex];
  NSString *tokenB = [PISecurity newSessionTokenHex];
  XCTAssertEqual(tokenA.length, 64u);
  XCTAssertNotEqualObjects(tokenA, tokenB);

  NSCharacterSet *hexSet = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
  for (NSUInteger i = 0; i < tokenA.length; i++) {
    XCTAssertTrue([hexSet characterIsMember:[tokenA characterAtIndex:i]]);
  }
}

- (void)testSHA256KnownAnswer
{
  // SHA-256 of the empty input.
  XCTAssertEqualObjects([PISecurity sha256HexOfData:[NSData data]],
                        @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
  // SHA-256 of "abc".
  NSData *abc = [@"abc" dataUsingEncoding:NSUTF8StringEncoding];
  XCTAssertEqualObjects([PISecurity sha256HexOfData:abc],
                        @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
}

#pragma mark - Password policy

- (void)testPasswordPolicy
{
  NSError *error = nil;
  XCTAssertTrue([PISecurity validatePasswordPolicy:@"abcdefghij12" error:&error]);
  XCTAssertNil(error);
  XCTAssertTrue([PISecurity validatePasswordPolicy:@"Passw0rd-Long-Enough" error:&error]);

  NSArray *weak = @[@"short1",            // too short
                    @"abcdefghijklmnop",  // no digit
                    @"123456789012345",   // no letter
                    @""];
  for (NSString *candidate in weak) {
    error = nil;
    XCTAssertFalse([PISecurity validatePasswordPolicy:candidate error:&error], @"should reject '%@'", candidate);
    XCTAssertEqual(error.code, PIErrorValidation);
  }

  NSMutableString *tooLong = [NSMutableString string];
  for (NSUInteger i = 0; i < 129; i++) {
    [tooLong appendString:@"a1"];
  }
  error = nil;
  XCTAssertFalse([PISecurity validatePasswordPolicy:tooLong error:&error]);
}

#pragma mark - Permission matrix

- (void)testRoleMatrixSpotChecks
{
  XCTAssertTrue([PIPermissions role:@"ADMIN" grants:PI_PERM_ADMIN]);
  XCTAssertFalse([PIPermissions role:@"SUPERVISOR" grants:PI_PERM_ADMIN]);
  XCTAssertTrue([PIPermissions role:@"UNDERWRITER" grants:PI_PERM_UNDERWRITE]);
  XCTAssertFalse([PIPermissions role:@"ADJUSTER" grants:PI_PERM_UNDERWRITE]);
  XCTAssertTrue([PIPermissions role:@"ADJUSTER" grants:PI_PERM_PAYMENT_REQUEST]);
  XCTAssertFalse([PIPermissions role:@"ADJUSTER" grants:PI_PERM_PAYMENT_APPROVE]);
  XCTAssertTrue([PIPermissions role:@"SUPERVISOR" grants:PI_PERM_PAYMENT_APPROVE]);
  XCTAssertFalse([PIPermissions role:@"BILLING" grants:PI_PERM_PAYMENT_APPROVE]);
  XCTAssertTrue([PIPermissions role:@"BILLING" grants:PI_PERM_BILLING_WRITE]);
  XCTAssertFalse([PIPermissions role:@"AUDITOR" grants:PI_PERM_BILLING_WRITE]);
  XCTAssertTrue([PIPermissions role:@"AUDITOR" grants:PI_PERM_AUDIT_READ]);
  XCTAssertFalse([PIPermissions role:@"AGENT" grants:PI_PERM_CLAIM_READ]);
  XCTAssertTrue([PIPermissions role:@"AGENT" grants:PI_PERM_CUSTOMER_WRITE]);
  XCTAssertFalse([PIPermissions role:@"AUDITOR" grants:PI_PERM_CUSTOMER_WRITE]);
  XCTAssertFalse([PIPermissions role:@"NOBODY" grants:PI_PERM_CUSTOMER_READ]);
  XCTAssertFalse([PIPermissions role:nil grants:PI_PERM_CUSTOMER_READ]);
  XCTAssertFalse([PIPermissions role:@"ADMIN" grants:@"PI_PERM_UNKNOWN"]);
}

- (void)testAllRolesList
{
  NSArray *roles = [PIPermissions allRoles];
  XCTAssertEqual(roles.count, 7u);
  XCTAssertTrue([roles containsObject:@"ADMIN"]);
  XCTAssertTrue([roles containsObject:@"AGENT"]);
}

- (void)testDeniedPermissionWritesDeniedAuditRow
{
  PIContext *agent = [PITestSupport contextForRole:@"AGENT"];
  NSError *error = nil;
  XCTAssertFalse(PIRequirePermission(self.db, agent, PI_PERM_ADMIN, &error));
  XCTAssertEqual(error.code, PIErrorPermissionDenied);
  XCTAssertEqualObjects(error.localizedDescription, @"You do not have permission to do that.");

  NSArray *rows = [self.db query:@"SELECT actor, outcome, entity_type, detail FROM audit_log WHERE outcome = 'DENIED'"
                          params:@[]
                           error:&error];
  XCTAssertEqual(rows.count, 1u);
  XCTAssertEqualObjects(rows[0][@"actor"], @"test_agent");
  XCTAssertEqualObjects(rows[0][@"entity_type"], @"PERMISSION");
}

- (void)testGrantedPermissionWritesNoAuditRow
{
  PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
  NSError *error = nil;
  XCTAssertTrue(PIRequirePermission(self.db, admin, PI_PERM_ADMIN, &error));
  XCTAssertNil(error);
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM audit_log" params:@[] error:&error], 0LL);
}

- (void)testDenialWithNilDatabaseStillReturnsPermissionError
{
  PIContext *agent = [PITestSupport contextForRole:@"AGENT"];
  NSError *error = nil;
  XCTAssertFalse(PIRequirePermission(nil, agent, PI_PERM_REPORT, &error));
  XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

@end
