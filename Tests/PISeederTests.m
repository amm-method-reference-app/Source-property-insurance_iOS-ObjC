#import <XCTest/XCTest.h>
#import "PITestSupport.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIError.h"
#import "../Services/PIDemoSeeder.h"

// Inserts the demo label row directly, as the seed script does.
static BOOL PSInsertLabel(PIDatabase *db) {
    return [db run:@"INSERT INTO app_config (config_key, config_value, updated_at) VALUES ('DATABASE_LABEL', 'PROPERTY_INSURANCE_DEMO_SYNTHETIC', '2026-06-15T12:00:00Z')" params:@[] error:nil];
}

// Inserts one customer row directly.
static BOOL PSInsertCustomer(PIDatabase *db, NSString *customerNo) {
    NSString *sql = @"INSERT INTO customers (customer_no, full_name, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES (?, 'Seed Customer', '1 Demo St', 'Springfield', 'IL', '62701', 'ACTIVE', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')";
    return [db run:sql params:@[customerNo] error:nil];
}

// Counts rows in a table; table names here are test constants.
static int64_t PSCount(PIDatabase *db, NSString *table) {
    // static-check: allow-sql-format table names are test constants
    NSString *sql = [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@", table];
    return [db scalarInt:sql params:@[] error:nil];
}

// Writes UTF-8 SQL text to a fresh temporary file and returns its path.
static NSString *PSWriteSeedFile(NSString *sql) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-seed.sql", [[NSUUID UUID] UUIDString]]];
    BOOL ok = [sql writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return ok ? path : nil;
}

// A tiny seed script: one user and one customer, no transaction keywords (the seeder wraps it).
static NSString *PSTinySeedSQL(void) {
    return @"INSERT INTO users (username, display_name, role, password_hash, password_salt, hash_iterations, active, must_change_password, failed_attempts, locked_until, created_at) VALUES ('seed_admin', 'Seed Admin', 'ADMIN', 'aa', 'bb', 10000, 1, 0, 0, NULL, '2026-01-01T00:00:00Z');\n"
           @"INSERT INTO customers (customer_no, full_name, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES ('CUST-SEED-1', 'Seed Customer', '1 Demo St', 'Springfield', 'IL', '62701', 'ACTIVE', 'seed_admin', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z');\n";
}

@interface PISeederTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@end

@implementation PISeederTests

// Creates a fresh schema database for each test.
- (void)setUp {
    [super setUp];
    self.db = [PITestSupport newDatabaseWithSchema];
    XCTAssertNotNil(self.db);
}

// Removes the database.
- (void)tearDown {
    [PITestSupport removeDatabase:self.db];
    self.db = nil;
    [super tearDown];
}

// Marking an empty database writes the label row; marking it twice is harmless.
- (void)testMarkAsDemoDatabaseIsIdempotent {
    NSError *error = nil;
    XCTAssertTrue([PIDemoSeeder markAsDemoDatabase:self.db error:&error], @"%@", error);
    XCTAssertTrue([PIDemoSeeder markAsDemoDatabase:self.db error:&error], @"%@", error);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM app_config WHERE config_key = 'DATABASE_LABEL'" params:@[] error:nil], 1);
}

// A database that already holds customers cannot be labelled as demo data.
- (void)testMarkAsDemoRefusesNonEmptyDatabase {
    XCTAssertTrue(PSInsertCustomer(self.db, @"REAL-1"));
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder markAsDemoDatabase:self.db error:&error]);
    XCTAssertEqual(error.code, PIErrorConflict);
    XCTAssertEqual(PSCount(self.db, @"app_config"), 0);
}

// Seeding refuses when the database has no demo label row.
- (void)testSeedRefusesWithoutLabel {
    NSString *path = PSWriteSeedFile(PSTinySeedSQL());
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    XCTAssertEqual(PSCount(self.db, @"customers"), 0);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

// Seeding refuses when a customer already exists, even with the label present.
- (void)testSeedRefusesNonEmptyCustomers {
    XCTAssertTrue(PSInsertLabel(self.db));
    XCTAssertTrue(PSInsertCustomer(self.db, @"REAL-2"));
    NSString *path = PSWriteSeedFile(PSTinySeedSQL());
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error]);
    XCTAssertEqual(error.code, PIErrorConflict);
    XCTAssertEqual(PSCount(self.db, @"customers"), 1);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

// Seeding refuses when a user already exists, which also counts as non-empty.
- (void)testSeedRefusesNonEmptyUsers {
    XCTAssertTrue(PSInsertLabel(self.db));
    XCTAssertTrue([PITestSupport addUserToDatabase:self.db role:@"ADMIN" username:@"test_admin" password:@"Password123456"]);
    NSString *path = PSWriteSeedFile(PSTinySeedSQL());
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error]);
    XCTAssertEqual(error.code, PIErrorConflict);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

// A missing seed file is NotFound and writes nothing.
- (void)testSeedMissingFileIsNotFound {
    XCTAssertTrue(PSInsertLabel(self.db));
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:@"/nonexistent/none-seed.sql" error:&error]);
    XCTAssertEqual(error.code, PIErrorNotFound);
    XCTAssertEqual(PSCount(self.db, @"users"), 0);
}

// A labelled empty database receives the tiny seed script in one transaction.
- (void)testSuccessfulSeedFromTemporaryFile {
    XCTAssertTrue(PSInsertLabel(self.db));
    NSString *path = PSWriteSeedFile(PSTinySeedSQL());
    XCTAssertNotNil(path);
    NSError *error = nil;
    XCTAssertTrue([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error], @"%@", error);
    XCTAssertEqual(PSCount(self.db, @"users"), 1);
    XCTAssertEqual(PSCount(self.db, @"customers"), 1);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

// A seed script that fails part-way leaves no partial rows, because the whole load is one transaction.
- (void)testFailingSeedScriptRollsBack {
    XCTAssertTrue(PSInsertLabel(self.db));
    // static-check: allow-sql-format deliberately invalid statement for the rollback test
    NSString *bad = [PSTinySeedSQL() stringByAppendingString:@"INSERT INTO no_such_table (x) VALUES (1);\n"];
    NSString *path = PSWriteSeedFile(bad);
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error]);
    XCTAssertNotNil(error);
    XCTAssertEqual(PSCount(self.db, @"users"), 0);
    XCTAssertEqual(PSCount(self.db, @"customers"), 0);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

// Reset refuses a wrong phrase (including different case) and keeps the data.
- (void)testResetRefusesWrongPhrase {
    XCTAssertTrue(PSInsertLabel(self.db));
    XCTAssertTrue(PSInsertCustomer(self.db, @"KEEP-1"));
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder resetDemoDatabase:self.db confirmationPhrase:@"reset demo data" error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    XCTAssertFalse([PIDemoSeeder resetDemoDatabase:self.db confirmationPhrase:nil error:&error]);
    XCTAssertEqual(PSCount(self.db, @"customers"), 1);
}

// Reset refuses a database without the demo label, even with the right phrase.
- (void)testResetRefusesWithoutLabel {
    XCTAssertTrue(PSInsertCustomer(self.db, @"KEEP-2"));
    NSError *error = nil;
    XCTAssertFalse([PIDemoSeeder resetDemoDatabase:self.db confirmationPhrase:@"RESET DEMO DATA" error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    XCTAssertEqual(PSCount(self.db, @"customers"), 1);
}

// Reset with the exact phrase and label deletes operational data in FK-safe order and keeps reference data.
- (void)testResetDeletesDataAndKeepsReference {
    XCTAssertTrue(PSInsertLabel(self.db));
    NSString *path = PSWriteSeedFile(PSTinySeedSQL());
    NSError *error = nil;
    XCTAssertTrue([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error], @"%@", error);
    XCTAssertTrue([PIDemoSeeder resetDemoDatabase:self.db confirmationPhrase:@"RESET DEMO DATA" error:&error], @"%@", error);
    XCTAssertEqual(PSCount(self.db, @"customers"), 0);
    XCTAssertEqual(PSCount(self.db, @"users"), 0);
    XCTAssertEqual(PSCount(self.db, @"lookups"), 14);
    XCTAssertEqual(PSCount(self.db, @"correspondence_templates"), 3);
    XCTAssertEqual(PSCount(self.db, @"app_config"), 1, @"the label row stays so the database remains demo-labelled");
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

// After a reset the database is empty again, so the seed can be applied once more.
- (void)testSeedAgainAfterReset {
    XCTAssertTrue(PSInsertLabel(self.db));
    NSString *path = PSWriteSeedFile(PSTinySeedSQL());
    NSError *error = nil;
    XCTAssertTrue([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error], @"%@", error);
    XCTAssertTrue([PIDemoSeeder resetDemoDatabase:self.db confirmationPhrase:@"RESET DEMO DATA" error:&error], @"%@", error);
    XCTAssertTrue([PIDemoSeeder seedIfEmptyDatabase:self.db seedSQLPath:path error:&error], @"%@", error);
    XCTAssertEqual(PSCount(self.db, @"customers"), 1);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

@end
