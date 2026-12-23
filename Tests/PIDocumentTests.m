#import <XCTest/XCTest.h>
#import <string.h>
#import "PITestSupport.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"
#import "../Services/PIDocumentService.h"

// Inserts a minimal ACTIVE customer and returns its id (0 on failure).
static int64_t PTInsertCustomer(PIDatabase *db, NSString *customerNo) {
    NSString *sql = @"INSERT INTO customers (customer_no, full_name, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES (?, 'Test Customer', '1 Main St', 'Springfield', 'IL', '62701', 'ACTIVE', 'seed', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')";
    if (![db run:sql params:@[customerNo] error:nil]) { return 0; }
    return [db lastInsertRowId];
}

// Inserts a correspondence template row for the template tests.
static BOOL PTInsertTemplate(PIDatabase *db, NSString *code, NSString *subject, NSString *body) {
    return [db run:@"INSERT INTO correspondence_templates (template_code, subject, body) VALUES (?, ?, ?)"
            params:@[code, subject, body] error:nil];
}

// Counts audit rows with the given outcome.
static int64_t PTAuditCount(PIDatabase *db, NSString *outcome) {
    return [db scalarInt:@"SELECT COUNT(*) FROM audit_log WHERE outcome = ?" params:@[outcome] error:nil];
}

// A small valid PDF body.
static NSData *PTPDFData(void) {
    return [@"%PDF-1.4\n1 0 obj\n<< >>\nendobj\n%%EOF\n" dataUsingEncoding:NSUTF8StringEncoding];
}

// A PNG signature followed by padding bytes.
static NSData *PTPNGData(void) {
    const uint8_t bytes[] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x00};
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

// UTF-8 text body.
static NSData *PTTextData(NSString *text) {
    return [text dataUsingEncoding:NSUTF8StringEncoding];
}

// Fresh per-test storage directory under the temporary folder.
static NSString *PTNewStorageDir(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
}

// Returns the stored_name of a document row.
static NSString *PTStoredName(PIDatabase *db, int64_t documentId) {
    NSArray *rows = [db query:@"SELECT stored_name FROM documents WHERE id = ?" params:@[@(documentId)] error:nil];
    return rows.count > 0 ? rows[0][@"stored_name"] : nil;
}

@interface PIDocumentTests : XCTestCase
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, strong) PIDocumentService *service;
@property (nonatomic, copy) NSString *dir;
@property (nonatomic, assign) int64_t customerId;
@end

@implementation PIDocumentTests

// Creates a fresh schema database, a storage folder and one customer owner.
- (void)setUp {
    [super setUp];
    [PITestSupport setClockToISO:@"2026-06-15T12:00:00Z"];
    self.db = [PITestSupport newDatabaseWithSchema];
    XCTAssertNotNil(self.db);
    self.dir = PTNewStorageDir();
    self.service = [[PIDocumentService alloc] initWithDatabase:self.db storageDirectory:self.dir];
    self.customerId = PTInsertCustomer(self.db, @"CUST-001");
    XCTAssertGreaterThan(self.customerId, 0);
}

// Removes the database, the storage folder and the clock override.
- (void)tearDown {
    [PITestSupport removeDatabase:self.db];
    [[NSFileManager defaultManager] removeItemAtPath:self.dir error:nil];
    [PITestSupport resetClock];
    self.service = nil;
    self.db = nil;
    [super tearDown];
}

// Stores a PDF as an ADJUSTER and checks the sniffed type and the random stored name.
- (void)testStoresPDFWithSniffedTypeAndRandomStoredName {
    PIContext *ctx = [PITestSupport contextForRole:@"ADJUSTER"];
    NSError *error = nil;
    NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:@"policy.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertNotNil(doc, @"%@", error);
    XCTAssertEqualObjects(doc[@"content_type"], @"application/pdf");
    XCTAssertEqualObjects(doc[@"original_name"], @"policy.pdf");
    XCTAssertEqualObjects(doc[@"created_by"], ctx.username);
    XCTAssertEqualObjects(doc[@"created_at"], @"2026-06-15T12:00:00Z");
    NSString *stored = PTStoredName(self.db, [doc[@"id"] longLongValue]);
    XCTAssertEqual(stored.length, 32u);
    XCTAssertFalse([stored isEqualToString:@"policy.pdf"]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[self.dir stringByAppendingPathComponent:stored]]);
}

// PNG and UTF-8 text are recognised by their leading bytes.
- (void)testStoresPNGAndTextByMagicBytes {
    PIContext *ctx = [PITestSupport contextForRole:@"UNDERWRITER"];
    NSError *error = nil;
    NSDictionary *png = [self.service storeDocumentData:PTPNGData() originalName:@"scan.png" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertEqualObjects(png[@"content_type"], @"image/png", @"%@", error);
    NSDictionary *txt = [self.service storeDocumentData:PTTextData(@"Plain notes\n") originalName:@"notes.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertEqualObjects(txt[@"content_type"], @"text/plain", @"%@", error);
}

// Spoofing: a .pdf name holding plain text is refused because the magic bytes do not say PDF.
- (void)testRejectsPDFNameWithTextContent {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *doc = [self.service storeDocumentData:PTTextData(@"just some words") originalName:@"invoice.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertNil(doc);
    XCTAssertEqual(error.code, PIErrorValidation);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM documents" params:@[] error:nil], 0);
}

// A .txt name holding PDF bytes is refused because the sniffed type does not match the extension.
- (void)testRejectsTextNameWithPDFContent {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:@"notes.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertNil(doc);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// Binary data that is neither PDF nor PNG nor UTF-8 text is refused.
- (void)testRejectsUnknownBinaryContent {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    const uint8_t bytes[] = {0x00, 0xFF, 0xFE, 0x00, 0x12};
    NSData *data = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    NSError *error = nil;
    XCTAssertNil([self.service storeDocumentData:data originalName:@"blob.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// Directory components are dropped and the file lands inside the storage folder with a sanitised name.
- (void)testPathTraversalNameIsSanitisedAndStaysInsideStorage {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:@"../../../etc/evil.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertNotNil(doc, @"%@", error);
    XCTAssertEqualObjects(doc[@"original_name"], @"evil.pdf");
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.dir error:nil];
    XCTAssertEqual(files.count, 1u);
    XCTAssertEqualObjects(files.firstObject, PTStoredName(self.db, [doc[@"id"] longLongValue]));
}

// Names with no usable characters, or that resolve to a traversal, are refused.
- (void)testRejectsDotOnlyAndTraversalOnlyNames {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSArray *names = @[@"..", @"../..", @"...", @"", @"../../etc/passwd"];
    for (NSString *name in names) {
        NSError *error = nil;
        NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:name ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
        XCTAssertNil(doc, @"name %@ should be refused", name);
        XCTAssertNotNil(error);
    }
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.dir error:nil];
    XCTAssertEqual(files.count, 0u);
}

// Exactly 2 MB is accepted; one byte more is refused before anything is written.
- (void)testOversizeIsRefusedAndExactLimitIsAccepted {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSMutableData *limit = [NSMutableData dataWithLength:2 * 1024 * 1024];
    memset(limit.mutableBytes, 'a', limit.length);
    NSError *error = nil;
    XCTAssertNotNil([self.service storeDocumentData:limit originalName:@"max.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error], @"%@", error);
    NSMutableData *big = [NSMutableData dataWithLength:2 * 1024 * 1024 + 1];
    memset(big.mutableBytes, 'a', big.length);
    XCTAssertNil([self.service storeDocumentData:big originalName:@"big.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM documents" params:@[] error:nil], 1);
}

// Empty data is refused.
- (void)testEmptyDataIsRefused {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    XCTAssertNil([self.service storeDocumentData:[NSData data] originalName:@"empty.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// The owner must exist; a missing customer is NotFound and an unknown owner type is Validation.
- (void)testOwnerMustExist {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    XCTAssertNil([self.service storeDocumentData:PTPDFData() originalName:@"a.pdf" ownerType:@"CUSTOMER" ownerId:9999 context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorNotFound);
    error = nil;
    XCTAssertNil([self.service storeDocumentData:PTPDFData() originalName:@"a.pdf" ownerType:@"INVOICE" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// AUDITOR has no DOCUMENT permission: the call is denied and a DENIED audit row is kept.
- (void)testAuditorIsDeniedAndDenialIsAudited {
    PIContext *ctx = [PITestSupport contextForRole:@"AUDITOR"];
    NSError *error = nil;
    XCTAssertNil([self.service storeDocumentData:PTPDFData() originalName:@"a.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
    XCTAssertGreaterThanOrEqual(PTAuditCount(self.db, @"DENIED"), 1);
}

// Each role that holds DOCUMENT can store a file.
- (void)testAllowedRolesCanStore {
    NSArray *roles = @[@"ADMIN", @"UNDERWRITER", @"ADJUSTER", @"BILLING", @"SUPERVISOR", @"AGENT"];
    for (NSString *role in roles) {
        NSError *error = nil;
        NSDictionary *doc = [self.service storeDocumentData:PTTextData(role) originalName:@"ok.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:[PITestSupport contextForRole:role] error:&error];
        XCTAssertNotNil(doc, @"role %@: %@", role, error);
    }
}

// Reading returns the exact bytes after the SHA-256 and size check.
- (void)testReadReturnsStoredBytes {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:@"read.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    NSData *read = [self.service readDocumentId:[doc[@"id"] longLongValue] context:ctx error:&error];
    XCTAssertEqualObjects(read, PTPDFData(), @"%@", error);
}

// Changing one byte on disk (same size) fails the SHA-256 check.
- (void)testTamperWithSameSizeIsDetectedOnRead {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:@"tamper.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    int64_t docId = [doc[@"id"] longLongValue];
    NSString *path = [self.dir stringByAppendingPathComponent:PTStoredName(self.db, docId)];
    NSMutableData *changed = [PTPDFData() mutableCopy];
    ((uint8_t *)changed.mutableBytes)[changed.length - 2] ^= 0x01;
    XCTAssertTrue([changed writeToFile:path options:0 error:nil]);
    XCTAssertNil([self.service readDocumentId:docId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorInternal);
}

// Truncating the file fails the size check.
- (void)testTamperWithSizeChangeIsDetectedOnRead {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:@"short.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    int64_t docId = [doc[@"id"] longLongValue];
    NSString *path = [self.dir stringByAppendingPathComponent:PTStoredName(self.db, docId)];
    XCTAssertTrue([[PTPDFData() subdataWithRange:NSMakeRange(0, 5)] writeToFile:path options:0 error:nil]);
    XCTAssertNil([self.service readDocumentId:docId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorInternal);
}

// A missing document id is NotFound, and AUDITOR cannot read.
- (void)testReadNotFoundAndPermission {
    PIContext *admin = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    XCTAssertNil([self.service readDocumentId:4242 context:admin error:&error]);
    XCTAssertEqual(error.code, PIErrorNotFound);
    NSDictionary *doc = [self.service storeDocumentData:PTPDFData() originalName:@"x.pdf" ownerType:@"CUSTOMER" ownerId:self.customerId context:admin error:&error];
    error = nil;
    XCTAssertNil([self.service readDocumentId:[doc[@"id"] longLongValue] context:[PITestSupport contextForRole:@"AUDITOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

// Documents for one owner are listed oldest first and metadata excludes the stored name.
- (void)testDocumentsForOwnerListsOldestFirst {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    [self.service storeDocumentData:PTTextData(@"first") originalName:@"a.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    [self.service storeDocumentData:PTTextData(@"second") originalName:@"b.txt" ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    NSArray *docs = [self.service documentsForOwnerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertEqual(docs.count, 2u);
    XCTAssertEqualObjects(docs[0][@"original_name"], @"a.txt");
    XCTAssertNil(docs[0][@"stored_name"]);
    XCTAssertEqualObjects([self.service documentsForOwnerType:@"CLAIM" ownerId:self.customerId context:ctx error:&error], @[]);
    XCTAssertNil([self.service documentsForOwnerType:@"BOGUS" ownerId:1 context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// Template placeholders are replaced and a correspondence row is written.
- (void)testRendersQuoteLetterAndStoresCorrespondence {
    PIContext *ctx = [PITestSupport contextForRole:@"UNDERWRITER"];
    NSDictionary *values = @{@"customer_name": @"Ada Lovelace", @"policy_no": @"P-000123", @"premium": @"1,234.50"};
    NSError *error = nil;
    NSString *body = [self.service renderTemplateCode:@"QUOTE_LETTER" values:values ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertEqualObjects(body, @"Dear Ada Lovelace, your quotation P-000123 premium is 1,234.50.", @"%@", error);
    XCTAssertEqual([self.db scalarInt:@"SELECT COUNT(*) FROM correspondence WHERE template_code = 'QUOTE_LETTER'" params:@[] error:nil], 1);
}

// A placeholder with no supplied value is an error, not an empty string.
- (void)testMissingValueIsAnError {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSString *body = [self.service renderTemplateCode:@"QUOTE_LETTER" values:@{@"customer_name": @"Ada"} ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertNil(body);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// A placeholder name the values do not know about, and not a valid placeholder name, both fail.
- (void)testUnknownPlaceholderInTemplateIsAnError {
    XCTAssertTrue(PTInsertTemplate(self.db, @"BAD_LETTER", @"Subject", @"Hello {{customer_name}} {{ssn}}"));
    XCTAssertTrue(PTInsertTemplate(self.db, @"SPACED_LETTER", @"Subject", @"Hello {{ bad name }}"));
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSDictionary *values = @{@"customer_name": @"Ada"};
    NSError *error = nil;
    XCTAssertNil([self.service renderTemplateCode:@"BAD_LETTER" values:values ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertNil([self.service renderTemplateCode:@"SPACED_LETTER" values:values ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// A value containing placeholder syntax is inserted literally and never rendered again.
- (void)testValuesCannotInjectPlaceholders {
    XCTAssertTrue(PTInsertTemplate(self.db, @"INJECT_TEST", @"Subj", @"Name: {{customer_name}}"));
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSDictionary *values = @{@"customer_name": @"{{policy_no}} {{ssn}}"};
    NSError *error = nil;
    NSString *body = [self.service renderTemplateCode:@"INJECT_TEST" values:values ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error];
    XCTAssertEqualObjects(body, @"Name: {{policy_no}} {{ssn}}", @"%@", error);
}

// Template codes are restricted to upper-case identifiers, and unknown codes are NotFound.
- (void)testTemplateCodeValidationAndNotFound {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    XCTAssertNil([self.service renderTemplateCode:@"quote-letter" values:@{} ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
    error = nil;
    XCTAssertNil([self.service renderTemplateCode:@"NO_SUCH_TEMPLATE" values:@{} ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorNotFound);
}

// Non-text values are refused before rendering.
- (void)testNonTextValuesAreRefused {
    PIContext *ctx = [PITestSupport contextForRole:@"ADMIN"];
    NSError *error = nil;
    NSDictionary *values = @{@"customer_name": @42, @"policy_no": @"P", @"premium": @"1"};
    XCTAssertNil([self.service renderTemplateCode:@"QUOTE_LETTER" values:values ownerType:@"CUSTOMER" ownerId:self.customerId context:ctx error:&error]);
    XCTAssertEqual(error.code, PIErrorValidation);
}

// AUDITOR cannot render templates.
- (void)testRenderDeniedForAuditor {
    NSError *error = nil;
    XCTAssertNil([self.service renderTemplateCode:@"QUOTE_LETTER" values:@{} ownerType:@"CUSTOMER" ownerId:self.customerId context:[PITestSupport contextForRole:@"AUDITOR"] error:&error]);
    XCTAssertEqual(error.code, PIErrorPermissionDenied);
}

@end
