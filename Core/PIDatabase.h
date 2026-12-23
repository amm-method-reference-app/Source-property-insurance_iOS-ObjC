#import <Foundation/Foundation.h>

/// SQLite wrapper over the C API. Every public method is serialized on the instance (recursive lock),
/// so calls from several threads are safe. runInTransaction: holds the lock for the whole block;
/// the block must not wait on another thread that uses this same database (that would deadlock).
@interface PIDatabase : NSObject
/// Creates an unopened database for the file path; ":memory:" is for unit tests only.
- (instancetype)initWithPath:(NSString *)path;
/// Opens the file (creating it), sets PRAGMA foreign_keys=ON and busy_timeout 5000 ms.
- (BOOL)open:(NSError **)error;
/// Closes the connection; safe to call more than once.
- (void)close;
/// Runs multiple SQL statements with no parameters (schema and seed scripts only).
- (BOOL)executeScript:(NSString *)sql error:(NSError **)error;
/// Runs one parameterized statement that returns no rows; params are NSString, NSNumber, or NSNull.
- (BOOL)run:(NSString *)sql params:(NSArray *)params error:(NSError **)error;
/// Runs one parameterized query and returns each row as a dictionary keyed by column name (NULL is NSNull).
- (NSArray<NSDictionary *> *)query:(NSString *)sql params:(NSArray *)params error:(NSError **)error;
/// Returns the first column of the first row as int64 (0 when there are no rows or the value is NULL).
- (int64_t)scalarInt:(NSString *)sql params:(NSArray *)params error:(NSError **)error;
/// Returns the rowid of the most recent successful INSERT on this connection.
- (int64_t)lastInsertRowId;
/// Runs work inside BEGIN IMMEDIATE / COMMIT; re-entrant, the outermost call decides commit or rollback.
- (BOOL)runInTransaction:(BOOL (^)(NSError **error))work error:(NSError **)error;
/// Returns YES when the table has no rows; on failure returns NO and sets error. Table name must be a plain identifier.
- (BOOL)tableIsEmpty:(NSString *)table error:(NSError **)error;
/// Returns YES while the connection is open.
- (BOOL)isOpen;
@end
