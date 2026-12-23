#import <XCTest/XCTest.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIError.h"
#import "PITestSupport.h"

@interface PIDatabaseTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@end

@implementation PIDatabaseTests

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

// Creates a scratch table used by the binding tests; no schema table is touched.
- (void)createScratchTable
{
  NSError *error = nil;
  BOOL ok = [self.db executeScript:@"CREATE TABLE scratch (id INTEGER PRIMARY KEY, txt TEXT, num INTEGER, dbl REAL, nothing TEXT);" error:&error];
  XCTAssertTrue(ok, @"%@", error);
}

#pragma mark - Binding

- (void)testBindsEveryParameterType
{
  [self createScratchTable];
  NSError *error = nil;
  BOOL ok = [self.db run:@"INSERT INTO scratch (txt, num, dbl, nothing) VALUES (?, ?, ?, ?)"
                  params:@[@"hello", @(9000000000LL), @2.5, [NSNull null]]
                   error:&error];
  XCTAssertTrue(ok, @"%@", error);
  NSArray *rows = [self.db query:@"SELECT txt, num, dbl, nothing FROM scratch" params:@[] error:&error];
  XCTAssertEqual(rows.count, 1u);
  NSDictionary *row = rows[0];
  XCTAssertEqualObjects(row[@"txt"], @"hello");
  XCTAssertEqualObjects(row[@"num"], @(9000000000LL));
  XCTAssertEqualWithAccuracy([row[@"dbl"] doubleValue], 2.5, 0.0001);
  XCTAssertTrue([row[@"nothing"] isKindOfClass:[NSNull class]]);
}

- (void)testBindsBoolAndNegativeInt64
{
  [self createScratchTable];
  NSError *error = nil;
  XCTAssertTrue([self.db run:@"INSERT INTO scratch (num) VALUES (?)" params:@[@YES] error:&error]);
  XCTAssertTrue([self.db run:@"INSERT INTO scratch (num) VALUES (?)" params:@[@(-9223372036854775807LL)] error:&error]);
  XCTAssertEqual([self.db scalarInt:@"SELECT num FROM scratch WHERE id = 1" params:@[] error:&error], 1LL);
  XCTAssertEqual([self.db scalarInt:@"SELECT num FROM scratch WHERE id = 2" params:@[] error:&error], -9223372036854775807LL);
}

- (void)testNullParameterStoresNull
{
  [self createScratchTable];
  NSError *error = nil;
  XCTAssertTrue([self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[[NSNull null]] error:&error]);
  NSArray *rows = [self.db query:@"SELECT txt FROM scratch WHERE txt IS NULL" params:@[] error:&error];
  XCTAssertEqual(rows.count, 1u);
}

- (void)testRejectsUnsupportedParameterTypes
{
  [self createScratchTable];
  NSError *error = nil;
  BOOL ok = [self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@[@1, @2]] error:&error];
  XCTAssertFalse(ok);
  XCTAssertEqualObjects(error.domain, PIErrorDomain);
  XCTAssertEqual(error.code, PIErrorValidation);

  error = nil;
  ok = [self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[[NSDate date]] error:&error];
  XCTAssertFalse(ok);
  XCTAssertEqual(error.code, PIErrorValidation);

  error = nil;
  ok = [self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@{@"a": @1}] error:&error];
  XCTAssertFalse(ok);
  XCTAssertEqual(error.code, PIErrorValidation);
}

- (void)testParameterCountMismatchFails
{
  [self createScratchTable];
  NSError *error = nil;
  XCTAssertFalse([self.db run:@"INSERT INTO scratch (txt, num) VALUES (?, ?)" params:@[@"only one"] error:&error]);
  XCTAssertNotNil(error);
  XCTAssertFalse([self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"a", @"b"] error:&error]);
}

- (void)testNoSQLTextInErrorMessages
{
  NSError *error = nil;
  XCTAssertFalse([self.db run:@"INSERT INTO no_such_table (x) VALUES (?)" params:@[@"secret-value"] error:&error]);
  XCTAssertNotNil(error);
  XCTAssertEqual(error.code, PIErrorDatabase);
  XCTAssertTrue([error.localizedDescription rangeOfString:@"no_such_table"].location == NSNotFound);
  XCTAssertTrue([error.localizedDescription rangeOfString:@"secret-value"].location == NSNotFound);
  XCTAssertTrue([error.localizedDescription rangeOfString:@"INSERT"].location == NSNotFound);
}

#pragma mark - Queries

- (void)testQueryReturnsColumnNamedRows
{
  [self createScratchTable];
  NSError *error = nil;
  XCTAssertTrue([self.db run:@"INSERT INTO scratch (txt, num) VALUES (?, ?)" params:@[@"a", @1] error:&error]);
  XCTAssertTrue([self.db run:@"INSERT INTO scratch (txt, num) VALUES (?, ?)" params:@[@"b", @2] error:&error]);
  NSArray *rows = [self.db query:@"SELECT id, txt, num FROM scratch ORDER BY id" params:@[] error:&error];
  XCTAssertEqual(rows.count, 2u);
  XCTAssertEqualObjects(rows[1][@"txt"], @"b");
  XCTAssertEqualObjects(rows[1][@"num"], @2);
}

- (void)testScalarIntAndEmptyResults
{
  [self createScratchTable];
  NSError *error = nil;
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM scratch" params:@[] error:&error], 0LL);
  XCTAssertNil(error);
  XCTAssertTrue([self.db run:@"INSERT INTO scratch (num) VALUES (?)" params:@[@42] error:&error]);
  XCTAssertEqual([self.db scalarInt:@"SELECT num FROM scratch WHERE num = ?" params:@[@42] error:&error], 42LL);
  XCTAssertEqual([self.db scalarInt:@"SELECT num FROM scratch WHERE num = ?" params:@[@7] error:&error], 0LL);
  XCTAssertNil(error);
}

- (void)testLastInsertRowId
{
  [self createScratchTable];
  NSError *error = nil;
  XCTAssertTrue([self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"x"] error:&error]);
  XCTAssertEqual([self.db lastInsertRowId], 1LL);
}

- (void)testTableIsEmpty
{
  NSError *error = nil;
  XCTAssertTrue([self.db tableIsEmpty:@"customers" error:&error]);
  XCTAssertNil(error);
  XCTAssertFalse([self.db tableIsEmpty:@"lookups" error:&error]);
  XCTAssertFalse([self.db tableIsEmpty:@"lookups; DROP TABLE lookups" error:&error]);
  XCTAssertEqual(error.code, PIErrorInternal);
}

- (void)testMemoryDatabaseWorksForPureSQL
{
  PIDatabase *memory = [[PIDatabase alloc] initWithPath:@":memory:"];
  NSError *error = nil;
  XCTAssertTrue([memory open:&error]);
  XCTAssertEqual([memory scalarInt:@"SELECT 6 * 7" params:@[] error:&error], 42LL);
  [memory close];
  XCTAssertFalse([memory isOpen]);
}

#pragma mark - Transactions

- (void)testTransactionCommits
{
  [self createScratchTable];
  NSError *error = nil;
  BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
    return [self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"kept"] error:e];
  } error:&error];
  XCTAssertTrue(ok, @"%@", error);
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM scratch" params:@[] error:&error], 1LL);
}

- (void)testTransactionRollsBackOnFailure
{
  [self createScratchTable];
  NSError *error = nil;
  BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
    if (![self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"lost"] error:e]) {
      return NO;
    }
    if (e) {
      *e = PIMakeError(PIErrorConflict, @"Business rule failed.");
    }
    return NO;
  } error:&error];
  XCTAssertFalse(ok);
  XCTAssertEqualObjects(error.localizedDescription, @"Business rule failed.");
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM scratch" params:@[] error:&error], 0LL);
}

- (void)testNestedTransactionsRollBackWholeOuter
{
  [self createScratchTable];
  NSError *error = nil;
  BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
    if (![self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"outer"] error:e]) {
      return NO;
    }
    // Inner block succeeds on its own, but the outer block fails afterwards.
    BOOL innerOK = [self.db runInTransaction:^BOOL(NSError **inner) {
      return [self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"inner"] error:inner];
    } error:e];
    XCTAssertTrue(innerOK);
    if (e) {
      *e = PIMakeError(PIErrorInternal, @"Outer failed after inner succeeded.");
    }
    return NO;
  } error:&error];
  XCTAssertFalse(ok);
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM scratch" params:@[] error:&error], 0LL);
}

- (void)testNestedFailurePropagatesAndRollsBackOuterEvenIfOuterIgnoresIt
{
  [self createScratchTable];
  NSError *error = nil;
  __block BOOL innerResult = YES;
  BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
    (void)e;
    XCTAssertTrue([self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"outer"] error:NULL]);
    innerResult = [self.db runInTransaction:^BOOL(NSError **inner) {
      if (inner) {
        *inner = PIMakeError(PIErrorValidation, @"Inner failed.");
      }
      return NO;
    } error:NULL];
    return YES;   // outer ignores the nested failure
  } error:&error];
  XCTAssertFalse(innerResult);
  XCTAssertFalse(ok, @"outer must roll back when a nested block failed");
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM scratch" params:@[] error:&error], 0LL);
}

- (void)testNestedSuccessCommitsEverything
{
  [self createScratchTable];
  NSError *error = nil;
  BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
    if (![self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"a"] error:e]) {
      return NO;
    }
    return [self.db runInTransaction:^BOOL(NSError **inner) {
      return [self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"b"] error:inner];
    } error:e];
  } error:&error];
  XCTAssertTrue(ok, @"%@", error);
  XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM scratch" params:@[] error:&error], 2LL);
}

- (void)testTransactionCanBeReusedAfterRollback
{
  [self createScratchTable];
  NSError *error = nil;
  XCTAssertFalse([self.db runInTransaction:^BOOL(NSError **e) { (void)e; return NO; } error:&error]);
  BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
    return [self.db run:@"INSERT INTO scratch (txt) VALUES (?)" params:@[@"after"] error:e];
  } error:&error];
  XCTAssertTrue(ok, @"%@", error);
}

#pragma mark - Constraints and foreign keys

- (void)testConstraintFailureMapsToSafeDatabaseError
{
  NSError *error = nil;
  // users.role CHECK rejects an unknown role; the message must not echo the SQL or the value.
  BOOL ok = [self.db run:@"INSERT INTO users (username, display_name, role, password_hash, password_salt, hash_iterations, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)"
                  params:@[@"badrole", @"Bad", @"WIZARD", @"h", @"s", @10000, @"2025-01-01T00:00:00Z"]
                   error:&error];
  XCTAssertFalse(ok);
  XCTAssertEqualObjects(error.domain, PIErrorDomain);
  XCTAssertEqual(error.code, PIErrorDatabase);
  XCTAssertTrue([error.localizedDescription rangeOfString:@"WIZARD"].location == NSNotFound);
  XCTAssertTrue([error.localizedDescription rangeOfString:@"CHECK"].location == NSNotFound);
  XCTAssertTrue([error.localizedDescription rangeOfString:@"users"].location == NSNotFound);
}

- (void)testForeignKeysAreEnforced
{
  NSError *error = nil;
  // A policy row with no matching customer or property must be rejected.
  BOOL ok = [self.db run:@"INSERT INTO policies (policy_no, customer_id, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents, rating_detail, producer_username, created_by, created_at, updated_at) VALUES (?, 999, 999, 'QUOTED', '2025-01-01', '2026-01-01', 100, 0, 0, 100, 0, '', 'u', 'u', 'now', 'now')"
                  params:@[@"P-1"]
                   error:&error];
  XCTAssertFalse(ok);
  XCTAssertEqual(error.code, PIErrorDatabase);
}

- (void)testOpenAppliesPragmasAndReportsOpen
{
  NSError *error = nil;
  XCTAssertTrue([self.db isOpen]);
  XCTAssertEqual([self.db scalarInt:@"PRAGMA foreign_keys" params:@[] error:&error], 1LL);
  XCTAssertTrue([self.db open:&error], @"open is idempotent");
}

- (void)testOperationsOnClosedDatabaseFailSafely
{
  NSError *error = nil;
  PIDatabase *closed = [[PIDatabase alloc] initWithPath:@":memory:"];
  XCTAssertFalse([closed run:@"SELECT 1" params:@[] error:&error]);
  XCTAssertEqual(error.code, PIErrorDatabase);
  XCTAssertEqual([closed lastInsertRowId], 0LL);
}

@end
