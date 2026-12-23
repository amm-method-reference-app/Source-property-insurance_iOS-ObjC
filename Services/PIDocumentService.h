#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIContext;

// Document storage (random stored names, sniffed content types, SHA-256 checks) and template rendering.
@interface PIDocumentService : NSObject

// Designated initializer; the storage directory is created with complete file protection on first write.
- (instancetype)initWithDatabase:(PIDatabase *)db storageDirectory:(NSString *)dir;

// Sniffs, validates and stores a PDF, PNG or UTF-8 text file (max 2 MB); returns its metadata without the stored name.
- (NSDictionary *)storeDocumentData:(NSData *)data originalName:(NSString *)name ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;

// Reads a stored document and verifies its size and SHA-256 before returning the bytes.
- (NSData *)readDocumentId:(int64_t)documentId context:(PIContext *)ctx error:(NSError **)error;

// Lists document metadata for one owner, oldest first.
- (NSArray *)documentsForOwnerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;

// Renders a template body in one pass: {{name}} placeholders only, unknown placeholder is an error, values are never re-scanned.
- (NSString *)renderTemplateCode:(NSString *)code values:(NSDictionary *)values ownerType:(NSString *)type ownerId:(int64_t)ownerId context:(PIContext *)ctx error:(NSError **)error;

@end
