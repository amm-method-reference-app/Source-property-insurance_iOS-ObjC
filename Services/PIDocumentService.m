#import "PIDocumentService.h"
#import "PIDatabase.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIPermissions.h"
#import "PIAuditService.h"
#import "PIDates.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <string.h>

static const NSUInteger kPIMaxDocumentBytes = 2 * 1024 * 1024;
static const NSUInteger kPIMaxOriginalNameLength = 120;
static const NSUInteger kPIMaxTemplateValueLength = 2000;
static NSString *const kPIDocumentColumns = @"id, owner_type, owner_id, original_name, content_type, size_bytes, sha256, created_by, created_at";

static void PISetError(NSError **error, PIErrorCode code, NSString *message) {
    if (error) { *error = PIMakeError(code, message); }
}

// Maps an owner type to its table; nil for unknown owner types. Table names are code constants only.
static NSString *PITableForOwnerType(NSString *type) {
    if ([type isEqualToString:@"CUSTOMER"]) { return @"customers"; }
    if ([type isEqualToString:@"POLICY"]) { return @"policies"; }
    if ([type isEqualToString:@"CLAIM"]) { return @"claims"; }
    return nil;
}

// True when the owner row exists; errors are reported through the out parameter.
static BOOL PIOwnerExists(PIDatabase *db, NSString *type, int64_t ownerId, NSError **error) {
    NSString *table = PITableForOwnerType(type);
    if (!table) { PISetError(error, PIErrorValidation, @"Unknown owner type"); return NO; }
    // static-check: allow-sql-format table name comes from the fixed owner-type map
    NSString *sql = [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@ WHERE id = ?", table];
    NSError *local = nil;
    int64_t count = [db scalarInt:sql params:@[@(ownerId)] error:&local];
    if (local) { if (error) { *error = local; } return NO; }
    if (count < 1) { PISetError(error, PIErrorNotFound, @"Owner record does not exist"); return NO; }
    return YES;
}

// Sniffs the content type from magic bytes; text must be valid UTF-8 without NUL bytes.
static NSString *PISniffContentType(NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger n = data.length;
    if (n == 0) { return nil; }
    if (n >= 4 && memcmp(bytes, "%PDF", 4) == 0) { return @"application/pdf"; }
    static const uint8_t kPNGSignature[8] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
    if (n >= 8 && memcmp(bytes, kPNGSignature, 8) == 0) { return @"image/png"; }
    if (memchr(bytes, 0, n) != NULL) { return nil; }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return text ? @"text/plain" : nil;
}

// Maps an allowed lower-case extension to the only content type it may carry.
static NSString *PIContentTypeForExtension(NSString *ext) {
    if ([ext isEqualToString:@"pdf"]) { return @"application/pdf"; }
    if ([ext isEqualToString:@"png"]) { return @"image/png"; }
    if ([ext isEqualToString:@"txt"]) { return @"text/plain"; }
    return nil;
}

// Keeps only letters, digits, dot, dash, underscore and space; path separators are dropped to the last component.
static NSString *PISanitizeOriginalName(NSString *raw) {
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@"/\\"];
    NSString *last = [[raw componentsSeparatedByCharactersInSet:separators] lastObject];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._- "];
    NSMutableString *out = [NSMutableString stringWithCapacity:last.length];
    for (NSUInteger i = 0; i < last.length; i++) {
        unichar c = [last characterAtIndex:i];
        if ([allowed characterIsMember:c]) { [out appendFormat:@"%C", c]; } else { [out appendString:@"_"]; }
    }
    // Leading dots and spaces are removed so the name can never be hidden or relative.
    return [out stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@". "]];
}

// Stored names are 32 lowercase hex characters (16 random bytes).
static BOOL PIIsValidStoredName(NSString *name) {
    if (name.length != 32) { return NO; }
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    for (NSUInteger i = 0; i < name.length; i++) {
        if (![hex characterIsMember:[name characterAtIndex:i]]) { return NO; }
    }
    return YES;
}

// Returns a new random stored name, or nil with error when the random source fails.
static NSString *PINewStoredName(NSError **error) {
    uint8_t bytes[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
        PISetError(error, PIErrorInternal, @"Secure random source unavailable");
        return nil;
    }
    NSMutableString *hex = [NSMutableString stringWithCapacity:32];
    for (NSUInteger i = 0; i < sizeof(bytes); i++) { [hex appendFormat:@"%02x", bytes[i]]; }
    return hex;
}

// Creates the storage directory with NSFileProtectionComplete when it does not exist yet.
static BOOL PIEnsureDirectory(NSString *dir, NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:dir isDirectory:&isDir] && isDir) { return YES; }
    return [fm createDirectoryAtPath:dir
         withIntermediateDirectories:YES
                          attributes:@{NSFileProtectionKey: NSFileProtectionComplete}
                               error:error];
}

// True when every character of the string is an ASCII upper-case letter, digit or underscore.
static BOOL PIIsUpperCodeChars(NSString *code) {
    if (code.length == 0 || code.length > 64) { return NO; }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"];
    for (NSUInteger i = 0; i < code.length; i++) {
        if (![allowed characterIsMember:[code characterAtIndex:i]]) { return NO; }
    }
    return YES;
}

// SHA-256 of the data as lower-case hex (CommonCrypto).
static NSString *PISHA256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) { [hex appendFormat:@"%02x", digest[i]]; }
    return hex;
}

// Placeholder names are a lower-case letter followed by up to 39 lower-case letters, digits or underscores.
static BOOL PIIsPlaceholderName(NSString *name) {
    if (name.length == 0 || name.length > 40) { return NO; }
    NSCharacterSet *first = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz"];
    NSCharacterSet *rest = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789_"];
    if (![first characterIsMember:[name characterAtIndex:0]]) { return NO; }
    for (NSUInteger i = 1; i < name.length; i++) {
        if (![rest characterIsMember:[name characterAtIndex:i]]) { return NO; }
    }
    return YES;
}

// Single-pass renderer: values are appended verbatim and never scanned again, so they cannot add placeholders.
static NSString *PIRenderTemplate(NSString *template, NSDictionary *values, NSError **error) {
    NSMutableString *out = [NSMutableString string];
    NSUInteger len = template.length;
    NSUInteger pos = 0;
    while (pos < len) {
        NSRange open = [template rangeOfString:@"{{" options:0 range:NSMakeRange(pos, len - pos)];
        if (open.location == NSNotFound) {
            [out appendString:[template substringFromIndex:pos]];
            break;
        }
        [out appendString:[template substringWithRange:NSMakeRange(pos, open.location - pos)]];
        NSUInteger nameStart = open.location + 2;
        NSRange close = [template rangeOfString:@"}}" options:0 range:NSMakeRange(nameStart, len - nameStart)];
        if (close.location == NSNotFound) {
            PISetError(error, PIErrorValidation, @"Template has an unclosed placeholder");
            return nil;
        }
        NSString *name = [template substringWithRange:NSMakeRange(nameStart, close.location - nameStart)];
        if (!PIIsPlaceholderName(name)) {
            PISetError(error, PIErrorValidation, @"Template has an invalid placeholder");
            return nil;
        }
        id value = values[name];
        if (![value isKindOfClass:[NSString class]]) {
            PISetError(error, PIErrorValidation, [NSString stringWithFormat:@"No value supplied for placeholder %@", name]);
            return nil;
        }
        [out appendString:value];
        pos = close.location + 2;
    }
    return out;
}

@interface PIDocumentService ()
@property (nonatomic, strong) PIDatabase *db;
@property (nonatomic, copy) NSString *storageDirectory;
@end

@implementation PIDocumentService

// Designated initializer; the storage directory is created with complete file protection on first write.
- (instancetype)initWithDatabase:(PIDatabase *)db storageDirectory:(NSString *)dir {
    self = [super init];
    if (self) {
        _db = db;
        _storageDirectory = [dir copy];
    }
    return self;
}

// Sniffs, validates and stores a PDF, PNG or UTF-8 text file (max 2 MB); returns its metadata without the stored name.
- (NSDictionary *)storeDocumentData:(NSData *)data originalName:(NSString *)name ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_DOCUMENT, error)) { return nil; }
    if (data.length == 0 || data.length > kPIMaxDocumentBytes) {
        PISetError(error, PIErrorValidation, @"Document must be between 1 byte and 2 MB");
        return nil;
    }
    NSString *contentType = PISniffContentType(data);
    if (!contentType) {
        PISetError(error, PIErrorValidation, @"Document content type is not supported");
        return nil;
    }
    NSString *safeName = PISanitizeOriginalName(name ?: @"");
    if (safeName.length == 0 || safeName.length > kPIMaxOriginalNameLength) {
        PISetError(error, PIErrorValidation, @"Document file name is invalid");
        return nil;
    }
    NSString *expected = PIContentTypeForExtension([[safeName pathExtension] lowercaseString]);
    if (!expected || ![expected isEqualToString:contentType]) {
        PISetError(error, PIErrorValidation, @"File content does not match its extension");
        return nil;
    }
    if (!PIOwnerExists(self.db, type, ownerId, error)) { return nil; }
    NSString *storedName = PINewStoredName(error);
    if (!storedName) { return nil; }
    if (!PIEnsureDirectory(self.storageDirectory, error)) { return nil; }

    NSString *path = [self.storageDirectory stringByAppendingPathComponent:storedName];
    NSString *sha = PISHA256Hex(data);
    NSString *timestamp = PITimestampNowString();
    __block int64_t newId = 0;
    BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
        NSString *insert = @"INSERT INTO documents (owner_type, owner_id, original_name, stored_name, content_type, size_bytes, sha256, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)";
        NSArray *params = @[type, @(ownerId), safeName, storedName, contentType, @((long long)data.length), sha, ctx.username, timestamp];
        if (![self.db run:insert params:params error:e]) { return NO; }
        newId = [self.db lastInsertRowId];
        NSString *detail = [NSString stringWithFormat:@"type=%@ size=%lu", contentType, (unsigned long)data.length];
        if (!PIAuditWrite(self.db, ctx.username, @"DOCUMENT_STORE", @"DOCUMENT", [NSString stringWithFormat:@"%lld", newId], @"SUCCESS", detail, e)) { return NO; }
        return [data writeToFile:path options:(NSDataWritingAtomic | NSDataWritingFileProtectionComplete) error:e];
    } error:error];
    if (!ok) {
        // The file is removed when the row could not be committed, so no orphan remains.
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return nil;
    }
    return @{@"id": @(newId),
             @"owner_type": type,
             @"owner_id": @(ownerId),
             @"original_name": safeName,
             @"content_type": contentType,
             @"size_bytes": @((long long)data.length),
             @"sha256": sha,
             @"created_by": ctx.username,
             @"created_at": timestamp};
}

// Reads a stored document and verifies its size and SHA-256 before returning the bytes.
- (NSData *)readDocumentId:(int64_t)documentId context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_DOCUMENT, error)) { return nil; }
    NSArray *rows = [self.db query:@"SELECT stored_name, size_bytes, sha256 FROM documents WHERE id = ?" params:@[@(documentId)] error:error];
    if (!rows) { return nil; }
    if (rows.count == 0) { PISetError(error, PIErrorNotFound, @"Document not found"); return nil; }
    NSDictionary *row = rows[0];
    NSString *storedName = row[@"stored_name"];
    if (![storedName isKindOfClass:[NSString class]] || !PIIsValidStoredName(storedName)) {
        PISetError(error, PIErrorInternal, @"Document storage record is invalid");
        return nil;
    }
    NSString *path = [self.storageDirectory stringByAppendingPathComponent:storedName];
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:error];
    if (!data) { return nil; }
    BOOL sizeMatches = (long long)data.length == [row[@"size_bytes"] longLongValue];
    BOOL hashMatches = [PISHA256Hex(data) isEqualToString:row[@"sha256"]];
    if (!sizeMatches || !hashMatches) {
        PISetError(error, PIErrorInternal, @"Document failed its integrity check");
        return nil;
    }
    return data;
}

// Lists document metadata for one owner, oldest first.
- (NSArray *)documentsForOwnerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_DOCUMENT, error)) { return nil; }
    if (!PITableForOwnerType(type)) { PISetError(error, PIErrorValidation, @"Unknown owner type"); return nil; }
    // static-check: allow-sql-format column list is a code constant, owner type is validated and values are bound
    NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM documents WHERE owner_type = ? AND owner_id = ? ORDER BY id", kPIDocumentColumns];
    return [self.db query:sql params:@[type, @(ownerId)] error:error];
}

// Renders a template body in one pass: {{name}} placeholders only, unknown placeholder is an error, values are never re-scanned.
- (NSString *)renderTemplateCode:(NSString *)code values:(NSDictionary *)values ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PIRequirePermission(self.db, ctx, PI_PERM_DOCUMENT, error)) { return nil; }
    if (!PIIsUpperCodeChars(code)) {
        PISetError(error, PIErrorValidation, @"Template code is invalid");
        return nil;
    }
    if (!PIOwnerExists(self.db, type, ownerId, error)) { return nil; }
    NSArray *rows = [self.db query:@"SELECT subject, body FROM correspondence_templates WHERE template_code = ?" params:@[code] error:error];
    if (!rows) { return nil; }
    if (rows.count == 0) { PISetError(error, PIErrorNotFound, @"Template not found"); return nil; }
    NSDictionary *vals = values ?: @{};
    for (NSString *key in vals) {
        id raw = vals[key];
        if (![raw isKindOfClass:[NSString class]]) {
            PISetError(error, PIErrorValidation, @"Template values must be text");
            return nil;
        }
        NSString *text = (NSString *)raw;
        if (text.length > kPIMaxTemplateValueLength) {
            PISetError(error, PIErrorValidation, @"Template value is too long");
            return nil;
        }
    }
    NSString *subject = PIRenderTemplate(rows[0][@"subject"], vals, error);
    if (!subject) { return nil; }
    NSString *body = PIRenderTemplate(rows[0][@"body"], vals, error);
    if (!body) { return nil; }
    NSString *timestamp = PITimestampNowString();
    BOOL ok = [self.db runInTransaction:^BOOL(NSError **e) {
        NSString *insert = @"INSERT INTO correspondence (template_code, owner_type, owner_id, rendered_subject, rendered_body, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)";
        if (![self.db run:insert params:@[code, type, @(ownerId), subject, body, ctx.username, timestamp] error:e]) { return NO; }
        NSString *entityId = [NSString stringWithFormat:@"%lld", [self.db lastInsertRowId]];
        return PIAuditWrite(self.db, ctx.username, @"CORRESPONDENCE_RENDER", @"CORRESPONDENCE", entityId, @"SUCCESS", [NSString stringWithFormat:@"template=%@ owner=%@", code, type], e);
    } error:error];
    if (!ok) { return nil; }
    return body;
}

@end
