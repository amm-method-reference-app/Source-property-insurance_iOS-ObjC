#import "PIDatabase.h"
#import "PIError.h"
#import <sqlite3.h>
#import <string.h>

/// Busy timeout applied to every connection, in milliseconds.
static const int PIDatabaseBusyTimeoutMs = 5000;

@interface PIDatabase () {
  sqlite3 *_db;
  NSString *_path;
  NSInteger _transactionDepth;
  BOOL _transactionFailed;
  NSError *_transactionFailureError;
}
@end

// Maps a SQLite result code to a generic PIErrorDatabase message. Never includes SQL, parameters or driver text.
static NSError *PIDatabaseErrorForCode(int rc)
{
  NSString *message = nil;
  switch (rc & 0xFF) {
    case SQLITE_CONSTRAINT:
      message = @"A database constraint was violated. The change was not saved.";
      break;
    case SQLITE_BUSY:
    case SQLITE_LOCKED:
      message = @"The database is busy. Please try again.";
      break;
    case SQLITE_FULL:
      message = @"The device is out of storage space.";
      break;
    case SQLITE_IOERR:
    case SQLITE_CANTOPEN:
      message = @"The database file could not be accessed.";
      break;
    case SQLITE_CORRUPT:
    case SQLITE_NOTADB:
      message = @"The database file is damaged.";
      break;
    case SQLITE_READONLY:
      message = @"The database is read-only.";
      break;
    default:
      message = @"A database error occurred.";
      break;
  }
  return PIMakeError(PIErrorDatabase, message);
}

// Runs SQL that has no parameters on a raw handle (used for PRAGMA, BEGIN, COMMIT and ROLLBACK).
static BOOL PIDatabaseExec(sqlite3 *handle, NSString *sql, NSError **error)
{
  char *message = NULL;
  int rc = sqlite3_exec(handle, sql.UTF8String, NULL, NULL, &message);
  if (message) {
    sqlite3_free(message);
  }
  if (rc != SQLITE_OK) {
    if (error) {
      *error = PIDatabaseErrorForCode(rc);
    }
    return NO;
  }
  return YES;
}

// Returns YES when the name is a plain SQL identifier (ASCII letters, digits and underscore).
static BOOL PIDatabaseIsIdentifier(NSString *name)
{
  if (![name isKindOfClass:[NSString class]] || name.length == 0 || name.length > 64) {
    return NO;
  }
  for (NSUInteger i = 0; i < name.length; i++) {
    unichar c = [name characterAtIndex:i];
    BOOL letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    BOOL digit = (c >= '0' && c <= '9');
    if (!letter && !digit && c != '_') {
      return NO;
    }
  }
  return YES;
}

// Binds every parameter by its type. NSString -> text, NSNumber -> int64 or double, NSNull -> NULL.
static BOOL PIDatabaseBindParams(sqlite3_stmt *stmt, NSArray *params, NSError **error)
{
  NSArray *values = (params != nil) ? params : @[];
  int expected = sqlite3_bind_parameter_count(stmt);
  if ((NSUInteger)expected != values.count) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"The statement parameters do not match the query.");
    }
    return NO;
  }
  for (NSUInteger i = 0; i < values.count; i++) {
    id value = values[i];
    int index = (int)i + 1;
    int rc = SQLITE_OK;
    if ([value isKindOfClass:[NSString class]]) {
      const char *utf8 = [(NSString *)value UTF8String];
      if (utf8 == NULL) {
        if (error) {
          *error = PIMakeError(PIErrorValidation, @"A text value could not be read.");
        }
        return NO;
      }
      rc = sqlite3_bind_text(stmt, index, utf8, (int)strlen(utf8), SQLITE_TRANSIENT);
    } else if ([value isKindOfClass:[NSNumber class]]) {
      NSNumber *number = (NSNumber *)value;
      const char *numberType = [number objCType];
      if (strcmp(numberType, @encode(float)) == 0 || strcmp(numberType, @encode(double)) == 0) {
        rc = sqlite3_bind_double(stmt, index, [number doubleValue]);
      } else {
        rc = sqlite3_bind_int64(stmt, index, (sqlite3_int64)[number longLongValue]);
      }
    } else if ([value isKindOfClass:[NSNull class]]) {
      rc = sqlite3_bind_null(stmt, index);
    } else {
      if (error) {
        *error = PIMakeError(PIErrorValidation, @"A value of an unsupported type was passed to the database.");
      }
      return NO;
    }
    if (rc != SQLITE_OK) {
      if (error) {
        *error = PIDatabaseErrorForCode(rc);
      }
      return NO;
    }
  }
  return YES;
}

// Converts the current row of a statement into a dictionary keyed by column name.
static NSDictionary *PIDatabaseRowFromStatement(sqlite3_stmt *stmt)
{
  NSMutableDictionary *row = [NSMutableDictionary dictionary];
  int columns = sqlite3_column_count(stmt);
  for (int i = 0; i < columns; i++) {
    const char *columnName = sqlite3_column_name(stmt, i);
    if (columnName == NULL) {
      continue;
    }
    NSString *key = [NSString stringWithUTF8String:columnName];
    if (key == nil) {
      continue;
    }
    id value = nil;
    switch (sqlite3_column_type(stmt, i)) {
      case SQLITE_INTEGER:
        value = [NSNumber numberWithLongLong:sqlite3_column_int64(stmt, i)];
        break;
      case SQLITE_FLOAT:
        value = [NSNumber numberWithDouble:sqlite3_column_double(stmt, i)];
        break;
      case SQLITE_TEXT: {
        const unsigned char *text = sqlite3_column_text(stmt, i);
        int bytes = sqlite3_column_bytes(stmt, i);
        value = (text != NULL) ? [[NSString alloc] initWithBytes:text length:(NSUInteger)bytes encoding:NSUTF8StringEncoding] : @"";
        break;
      }
      case SQLITE_BLOB: {
        const void *blob = sqlite3_column_blob(stmt, i);
        int bytes = sqlite3_column_bytes(stmt, i);
        value = (blob != NULL && bytes > 0) ? [NSData dataWithBytes:blob length:(NSUInteger)bytes] : [NSData data];
        break;
      }
      default:
        value = [NSNull null];
        break;
    }
    row[key] = value;
  }
  return row;
}

@implementation PIDatabase

- (instancetype)initWithPath:(NSString *)path
{
  self = [super init];
  if (self) {
    _path = [path copy];
    _db = NULL;
    _transactionDepth = 0;
    _transactionFailed = NO;
    _transactionFailureError = nil;
  }
  return self;
}

- (void)dealloc
{
  [self close];
}

- (BOOL)open:(NSError **)error
{
  @synchronized (self) {
    if (_db != NULL) {
      return YES;
    }
    if (_path.length == 0) {
      if (error) {
        *error = PIMakeError(PIErrorDatabase, @"The database path is empty.");
      }
      return NO;
    }
    sqlite3 *handle = NULL;
    int flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX;
    int rc = sqlite3_open_v2(_path.UTF8String, &handle, flags, NULL);
    if (rc != SQLITE_OK) {
      if (handle != NULL) {
        sqlite3_close_v2(handle);
      }
      if (error) {
        *error = PIDatabaseErrorForCode(rc);
      }
      return NO;
    }
    sqlite3_busy_timeout(handle, PIDatabaseBusyTimeoutMs);
    NSError *pragmaError = nil;
    if (!PIDatabaseExec(handle, @"PRAGMA foreign_keys = ON", &pragmaError)) {
      sqlite3_close_v2(handle);
      if (error) {
        *error = pragmaError;
      }
      return NO;
    }
    _db = handle;
    return YES;
  }
}

- (void)close
{
  @synchronized (self) {
    if (_db != NULL) {
      sqlite3_close_v2(_db);
      _db = NULL;
    }
    _transactionDepth = 0;
    _transactionFailed = NO;
    _transactionFailureError = nil;
  }
}

- (BOOL)isOpen
{
  @synchronized (self) {
    return _db != NULL;
  }
}

- (BOOL)executeScript:(NSString *)sql error:(NSError **)error
{
  @synchronized (self) {
    if (_db == NULL) {
      if (error) {
        *error = PIMakeError(PIErrorDatabase, @"The database is not open.");
      }
      return NO;
    }
    return PIDatabaseExec(_db, sql, error);
  }
}

// Prepares one statement; returns NULL with error set on failure. Caller must finalize a non-NULL result.
- (sqlite3_stmt *)prepareSQL:(NSString *)sql error:(NSError **)error
{
  if (_db == NULL) {
    if (error) {
      *error = PIMakeError(PIErrorDatabase, @"The database is not open.");
    }
    return NULL;
  }
  if (![sql isKindOfClass:[NSString class]] || sql.length == 0) {
    if (error) {
      *error = PIMakeError(PIErrorValidation, @"The database statement is empty.");
    }
    return NULL;
  }
  sqlite3_stmt *stmt = NULL;
  int rc = sqlite3_prepare_v2(_db, sql.UTF8String, -1, &stmt, NULL);
  if (rc != SQLITE_OK) {
    if (stmt != NULL) {
      sqlite3_finalize(stmt);
    }
    if (error) {
      *error = PIDatabaseErrorForCode(rc);
    }
    return NULL;
  }
  if (stmt == NULL) {
    if (error) {
      *error = PIMakeError(PIErrorValidation, @"The database statement is empty.");
    }
    return NULL;
  }
  return stmt;
}

- (BOOL)run:(NSString *)sql params:(NSArray *)params error:(NSError **)error
{
  @synchronized (self) {
    sqlite3_stmt *stmt = [self prepareSQL:sql error:error];
    if (stmt == NULL) {
      return NO;
    }
    BOOL ok = PIDatabaseBindParams(stmt, params, error);
    if (ok) {
      int rc = SQLITE_DONE;
      do {
        rc = sqlite3_step(stmt);
      } while (rc == SQLITE_ROW);
      if (rc != SQLITE_DONE) {
        ok = NO;
        if (error) {
          *error = PIDatabaseErrorForCode(rc);
        }
      }
    }
    sqlite3_finalize(stmt);
    return ok;
  }
}

- (NSArray<NSDictionary *> *)query:(NSString *)sql params:(NSArray *)params error:(NSError **)error
{
  @synchronized (self) {
    sqlite3_stmt *stmt = [self prepareSQL:sql error:error];
    if (stmt == NULL) {
      return nil;
    }
    NSMutableArray *rows = [NSMutableArray array];
    NSArray *result = nil;
    if (PIDatabaseBindParams(stmt, params, error)) {
      int rc = sqlite3_step(stmt);
      while (rc == SQLITE_ROW) {
        [rows addObject:PIDatabaseRowFromStatement(stmt)];
        rc = sqlite3_step(stmt);
      }
      if (rc == SQLITE_DONE) {
        result = rows;
      } else if (error) {
        *error = PIDatabaseErrorForCode(rc);
      }
    }
    sqlite3_finalize(stmt);
    return result;
  }
}

- (int64_t)scalarInt:(NSString *)sql params:(NSArray *)params error:(NSError **)error
{
  @synchronized (self) {
    sqlite3_stmt *stmt = [self prepareSQL:sql error:error];
    if (stmt == NULL) {
      return 0;
    }
    int64_t value = 0;
    if (PIDatabaseBindParams(stmt, params, error)) {
      int rc = sqlite3_step(stmt);
      if (rc == SQLITE_ROW) {
        if (sqlite3_column_type(stmt, 0) != SQLITE_NULL) {
          value = sqlite3_column_int64(stmt, 0);
        }
      } else if (rc != SQLITE_DONE && error) {
        *error = PIDatabaseErrorForCode(rc);
      }
    }
    sqlite3_finalize(stmt);
    return value;
  }
}

- (int64_t)lastInsertRowId
{
  @synchronized (self) {
    if (_db == NULL) {
      return 0;
    }
    return sqlite3_last_insert_rowid(_db);
  }
}

// Rolls back only when SQLite still has an open transaction; ignores errors (used on failure paths).
- (void)rollbackActiveTransaction
{
  if (_db != NULL && !sqlite3_get_autocommit(_db)) {
    sqlite3_exec(_db, "ROLLBACK", NULL, NULL, NULL);
  }
}

- (BOOL)runInTransaction:(BOOL (^)(NSError **error))work error:(NSError **)error
{
  @synchronized (self) {
    if (work == nil) {
      if (error) {
        *error = PIMakeError(PIErrorInternal, @"The transaction has no work to run.");
      }
      return NO;
    }
    if (_db == NULL) {
      if (error) {
        *error = PIMakeError(PIErrorDatabase, @"The database is not open.");
      }
      return NO;
    }

    if (_transactionDepth > 0) {
      // Nested call: run the block directly. A failure marks the outermost transaction for rollback.
      _transactionDepth++;
      NSError *nestedError = nil;
      BOOL nestedOK = NO;
      @try {
        nestedOK = work(&nestedError);
      } @catch (NSException *exception) {
        (void)exception;
        _transactionDepth--;
        _transactionFailed = YES;
        @throw;
      }
      _transactionDepth--;
      if (!nestedOK) {
        NSError *failure = nestedError;
        if (failure == nil) {
          failure = PIMakeError(PIErrorInternal, @"The operation failed and the transaction was rolled back.");
        }
        _transactionFailed = YES;
        if (_transactionFailureError == nil) {
          _transactionFailureError = failure;
        }
        if (error) {
          *error = failure;
        }
      }
      return nestedOK;
    }

    // Outermost call: BEGIN IMMEDIATE, then COMMIT or ROLLBACK.
    NSError *beginError = nil;
    if (!PIDatabaseExec(_db, @"BEGIN IMMEDIATE", &beginError)) {
      if (error) {
        *error = beginError;
      }
      return NO;
    }
    _transactionDepth = 1;
    _transactionFailed = NO;
    _transactionFailureError = nil;

    NSError *workError = nil;
    BOOL ok = NO;
    @try {
      ok = work(&workError);
    } @catch (NSException *exception) {
      (void)exception;
      _transactionDepth = 0;
      _transactionFailed = NO;
      _transactionFailureError = nil;
      [self rollbackActiveTransaction];
      @throw;
    }
    _transactionDepth = 0;

    BOOL failed = _transactionFailed || !ok;
    NSError *failure = workError;
    if (failure == nil) {
      failure = _transactionFailureError;
    }
    _transactionFailed = NO;
    _transactionFailureError = nil;

    if (!failed) {
      NSError *commitError = nil;
      if (PIDatabaseExec(_db, @"COMMIT", &commitError)) {
        return YES;
      }
      [self rollbackActiveTransaction];
      if (error) {
        *error = commitError;
      }
      return NO;
    }

    [self rollbackActiveTransaction];
    if (error) {
      *error = (failure != nil) ? failure : PIMakeError(PIErrorInternal, @"The transaction was rolled back.");
    }
    return NO;
  }
}

- (BOOL)tableIsEmpty:(NSString *)table error:(NSError **)error
{
  if (!PIDatabaseIsIdentifier(table)) {
    if (error) {
      *error = PIMakeError(PIErrorInternal, @"The table name is not valid.");
    }
    return NO;
  }
  // static-check: allow-sql-format table name is validated as an identifier above
  NSString *sql = [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@", table];
  NSError *countError = nil;
  int64_t count = [self scalarInt:sql params:@[] error:&countError];
  if (countError != nil) {
    if (error) {
      *error = countError;
    }
    return NO;
  }
  return count == 0;
}

@end
