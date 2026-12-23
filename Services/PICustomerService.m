#import "PICustomerService.h"
#import "PIDatabase.h"
#import "PIConfig.h"
#import "PIContext.h"
#import "PIError.h"
#import "PIMoney.h"
#import "PIDates.h"
#import "PIPermissions.h"
#import "PIAuditService.h"

static const NSInteger PICustomerMaxQueryLength = 80;
static const NSInteger PICustomerDefaultLimit = 200;

// Sets *error (when non-nil) to a PIError with the given code and safe message.
static void PIFail(NSError **error, PIErrorCode code, NSString *message) {
    if (error) *error = PIMakeError(code, message);
}

// Permission gate used by every public method: nil context is an authentication failure, otherwise PIRequirePermission.
static BOOL PICheck(PIDatabase *db, PIContext *ctx, NSString *permission, NSError **error) {
    return PIRequirePermission(db, ctx, permission, error);
}

// Trimmed string value of a field, or nil when the value is absent or not a string.
static NSString *PIText(NSDictionary *fields, NSString *key) {
    id value = fields[key];
    if (![value isKindOfClass:[NSString class]]) return nil;
    return [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

// Required trimmed text no longer than max characters; nil with a validation error otherwise.
static NSString *PIRequiredText(NSDictionary *fields, NSString *key, NSInteger max, NSError **error) {
    NSString *text = PIText(fields, key);
    if (text.length == 0 || (NSInteger)text.length > max) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ is required (up to %ld characters).", key, (long)max]);
        return nil;
    }
    return text;
}

// Integer field from an NSNumber or a digit-only NSString, within lo...hi; NO with a validation error otherwise.
static BOOL PIIntField(NSDictionary *fields, NSString *key, int64_t lo, int64_t hi, int64_t *out, NSError **error) {
    id value = fields[key];
    int64_t n = 0;
    if ([value isKindOfClass:[NSNumber class]]) {
        n = [(NSNumber *)value longLongValue];
        if ((double)n != [(NSNumber *)value doubleValue]) n = lo - 1;
    } else if ([value isKindOfClass:[NSString class]]) {
        NSString *text = (NSString *)value;
        BOOL digitsOnly = text.length > 0 && [text rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
        n = digitsOnly ? [text longLongValue] : lo - 1;
    } else {
        n = lo - 1;
    }
    if (n < lo || n > hi) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ must be a whole number from %lld to %lld.", key, lo, hi]);
        return NO;
    }
    *out = n;
    return YES;
}

// Money field in cents from an NSNumber (whole cents) or a PIMoneyParseString text; must be > 0.
static BOOL PIMoneyField(NSDictionary *fields, NSString *key, int64_t *out, NSError **error) {
    id value = fields[key];
    BOOL ok = NO;
    int64_t cents = 0;
    if ([value isKindOfClass:[NSNumber class]]) {
        cents = [(NSNumber *)value longLongValue];
        ok = (double)cents == [(NSNumber *)value doubleValue];
    } else if ([value isKindOfClass:[NSString class]]) {
        cents = PIMoneyParseString((NSString *)value, &ok);
    }
    if (!ok || cents <= 0) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ must be a money amount greater than zero.", key]);
        return NO;
    }
    *out = cents;
    return YES;
}

// Value must be one of the allowed enumeration codes (matching the schema CHECK lists).
static BOOL PIEnumField(NSDictionary *fields, NSString *key, NSArray<NSString *> *allowed, NSString **out, NSError **error) {
    NSString *text = PIText(fields, key);
    if (text == nil || ![allowed containsObject:text]) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ has an unsupported value.", key]);
        return NO;
    }
    *out = text;
    return YES;
}

// Lenient e-mail shape check: one @, a dot in the domain, no whitespace.
static BOOL PIEmailLooksValid(NSString *email) {
    NSRange at = [email rangeOfString:@"@"];
    if (at.location == NSNotFound || at.location == 0) return NO;
    NSString *domain = [email substringFromIndex:at.location + 1];
    NSRange dot = [domain rangeOfString:@"."];
    if (dot.location == NSNotFound || dot.location == 0 || dot.location + 1 >= domain.length) return NO;
    return [email rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]].location == NSNotFound;
}

// Phone shape check: digits, spaces, + - ( ) only, with 7 to 15 digits.
static BOOL PIPhoneLooksValid(NSString *phone) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789+-() "];
    if ([phone rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound) return NO;
    NSUInteger digits = 0;
    for (NSUInteger i = 0; i < phone.length; i++) {
        unichar c = [phone characterAtIndex:i];
        if (c >= '0' && c <= '9') digits++;
    }
    return digits >= 7 && digits <= 15;
}

// Optional field: NSNull when absent or empty; trimmed NSString when valid; nil with a validation error otherwise.
static id PIOptionalField(NSDictionary *fields, NSString *key, NSInteger max, NSError **error) {
    id raw = fields[key];
    if (raw == nil || [raw isKindOfClass:[NSNull class]]) return [NSNull null];
    NSString *text = PIText(fields, key);
    if (text == nil) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ must be text.", key]);
        return nil;
    }
    if (text.length == 0) return [NSNull null];
    BOOL valid = (NSInteger)text.length <= max;
    if ([key isEqualToString:@"email"]) valid = valid && PIEmailLooksValid(text);
    if ([key isEqualToString:@"phone"]) valid = valid && PIPhoneLooksValid(text);
    if ([key isEqualToString:@"date_of_birth"]) {
        valid = valid && PIDateIsValid(text) && [text compare:@"1900-01-01"] != NSOrderedAscending && [text compare:PIDateTodayString()] != NSOrderedDescending;
    }
    if (!valid) {
        PIFail(error, PIErrorValidation, [NSString stringWithFormat:@"%@ is not valid.", key]);
        return nil;
    }
    return text;
}

// Normalizes customer fields; partial updates only validate and return the keys that were supplied.
static NSDictionary *PINormalizeCustomer(NSDictionary *fields, BOOL partial, NSError **error) {
    if (![fields isKindOfClass:[NSDictionary class]]) {
        PIFail(error, PIErrorValidation, @"Customer fields are missing.");
        return nil;
    }
    NSDictionary *requiredLimits = @{@"full_name": @120, @"address_line": @200, @"city": @80, @"region": @40, @"postal_code": @10};
    NSDictionary *optionalLimits = @{@"date_of_birth": @10, @"email": @120, @"phone": @20};
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *key in requiredLimits) {
        if (partial && fields[key] == nil) continue;
        NSString *text = PIRequiredText(fields, key, [requiredLimits[key] integerValue], error);
        if (text == nil) return nil;
        out[key] = text;
    }
    for (NSString *key in optionalLimits) {
        if (partial && fields[key] == nil) continue;
        id value = PIOptionalField(fields, key, [optionalLimits[key] integerValue], error);
        if (value == nil) return nil;
        out[key] = value;
    }
    if (!partial) return out;
    if (fields[@"status"] != nil) {
        NSString *status = nil;
        if (!PIEnumField(fields, @"status", @[@"ACTIVE", @"INACTIVE"], &status, error)) return nil;
        out[@"status"] = status;
    }
    return out;
}

// Loads one customer row without a permission check (callers have already checked).
static NSDictionary *PICustomerFetch(PIDatabase *db, int64_t customerId, NSError **error) {
    NSArray *rows = [db query:@"SELECT id, customer_no, full_name, date_of_birth, email, phone, address_line, city, region, postal_code, status, created_by, created_at, updated_at FROM customers WHERE id = ?"
                       params:@[@(customerId)] error:error];
    if (rows == nil) return nil;
    if (rows.count == 0) {
        PIFail(error, PIErrorNotFound, @"Customer not found.");
        return nil;
    }
    return rows[0];
}

// Duplicate check on name + date of birth + postal code, excluding one customer id (0 for none).
static BOOL PICustomerIsDuplicate(PIDatabase *db, NSDictionary *values, int64_t excludeId, BOOL *duplicate, NSError **error) {
    id dob = values[@"date_of_birth"] ?: [NSNull null];
    NSString *sql = @"SELECT COUNT(*) FROM customers WHERE full_name = ? COLLATE NOCASE AND date_of_birth IS ? AND postal_code = ? COLLATE NOCASE AND id <> ?";
    NSError *inner = nil;
    int64_t count = [db scalarInt:sql params:@[values[@"full_name"], dob, values[@"postal_code"], @(excludeId)] error:&inner];
    if (inner != nil) {
        if (error) *error = inner;
        return NO;
    }
    *duplicate = count > 0;
    return YES;
}

// Escapes LIKE wildcards and the escape character itself.
static NSString *PIEscapeLike(NSString *text) {
    NSString *s = [text stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"%" withString:@"\\%"];
    return [s stringByReplacingOccurrencesOfString:@"_" withString:@"\\_"];
}

// Normalizes a property; all keys are required and every enumeration and range follows the schema CHECKs.
static NSDictionary *PINormalizeProperty(NSDictionary *fields, NSError **error) {
    if (![fields isKindOfClass:[NSDictionary class]]) {
        PIFail(error, PIErrorValidation, @"Property fields are missing.");
        return nil;
    }
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *limits = @{@"address_line": @200, @"city": @80, @"region": @40, @"postal_code": @10};
    for (NSString *key in limits) {
        NSString *text = PIRequiredText(fields, key, [limits[key] integerValue], error);
        if (text == nil) return nil;
        out[key] = text;
    }
    NSString *construction = nil, *occupancy = nil, *flood = nil, *territory = nil;
    if (!PIEnumField(fields, @"construction", @[@"FRAME", @"MASONRY", @"STEEL"], &construction, error)) return nil;
    if (!PIEnumField(fields, @"occupancy", @[@"OWNER_OCCUPIED", @"TENANT", @"SEASONAL"], &occupancy, error)) return nil;
    if (!PIEnumField(fields, @"flood_zone", @[@"NONE", @"X", @"A", @"AE"], &flood, error)) return nil;
    if (!PIEnumField(fields, @"territory", @[@"T1", @"T2", @"T3", @"T4", @"T5"], &territory, error)) return nil;
    out[@"construction"] = construction;
    out[@"occupancy"] = occupancy;
    out[@"flood_zone"] = flood;
    out[@"territory"] = territory;

    // Year built may not be later than the current calendar year (PIDateTodayString uses PIClock).
    int64_t currentYear = [[PIDateTodayString() substringToIndex:4] longLongValue];
    int64_t year = 0, pc = 0, replacement = 0;
    if (!PIIntField(fields, @"year_built", 1800, currentYear, &year, error)) return nil;
    if (!PIIntField(fields, @"protection_class", 1, 10, &pc, error)) return nil;
    if (!PIMoneyField(fields, @"replacement_cost_cents", &replacement, error)) return nil;
    out[@"year_built"] = @(year);
    out[@"protection_class"] = @(pc);
    out[@"replacement_cost_cents"] = @(replacement);
    return out;
}

@implementation PICustomerService {
    PIDatabase *_db;
    NSInteger _limit;
}

// Designated initializer; the list limit comes from config (default 200).
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config {
    self = [super init];
    if (self) {
        _db = db;
        _limit = config != nil && config.searchLimit > 0 ? config.searchLimit : PICustomerDefaultLimit;
    }
    return self;
}

// Creates an ACTIVE customer; the duplicate check, id allocation, insert and audit run in one transaction.
- (NSDictionary *)createCustomer:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_CUSTOMER_WRITE, error)) return nil;
    NSDictionary *values = PINormalizeCustomer(fields, NO, error);
    if (values == nil) return nil;
    PIDatabase *db = _db;
    __block int64_t newId = 0;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        BOOL duplicate = NO;
        if (!PICustomerIsDuplicate(db, values, 0, &duplicate, &inner)) {
            if (e) *e = inner;
            return NO;
        }
        if (duplicate) {
            PIFail(e, PIErrorConflict, @"A customer with the same name, date of birth and postal code already exists.");
            return NO;
        }
        int64_t next = [db scalarInt:@"SELECT COALESCE(MAX(id), 0) + 1 FROM customers" params:@[] error:&inner];
        if (inner != nil) {
            if (e) *e = inner;
            return NO;
        }
        NSString *customerNo = [NSString stringWithFormat:@"C%08lld", (long long)next];
        NSString *now = PITimestampNowString();
        NSArray *params = @[@(next), customerNo, values[@"full_name"], values[@"date_of_birth"], values[@"email"], values[@"phone"],
                            values[@"address_line"], values[@"city"], values[@"region"], values[@"postal_code"],
                            @"ACTIVE", ctx.username, now, now];
        if (![db run:@"INSERT INTO customers (id, customer_no, full_name, date_of_birth, email, phone, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)"
              params:params error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        if (!PIAuditWrite(db, ctx.username, @"CUSTOMER_CREATE", @"CUSTOMER", [NSString stringWithFormat:@"%lld", (long long)next], @"SUCCESS", @"customer created", e)) {
            return NO;
        }
        newId = next;
        return YES;
    } error:error];
    if (!ok) return nil;
    return PICustomerFetch(db, newId, error);
}

// Applies only the supplied, validated fields; a changed identity re-runs the duplicate check; audit lists field names only.
- (BOOL)updateCustomerId:(int64_t)customerId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_CUSTOMER_WRITE, error)) return NO;
    NSDictionary *values = PINormalizeCustomer(fields, YES, error);
    if (values == nil) return NO;
    if (values.count == 0) {
        PIFail(error, PIErrorValidation, @"No customer fields were supplied.");
        return NO;
    }
    PIDatabase *db = _db;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *existing = PICustomerFetch(db, customerId, &inner);
        if (existing == nil) {
            if (e) *e = inner;
            return NO;
        }
        NSMutableDictionary *merged = [existing mutableCopy];
        [merged addEntriesFromDictionary:values];
        BOOL duplicate = NO;
        if (!PICustomerIsDuplicate(db, merged, customerId, &duplicate, &inner)) {
            if (e) *e = inner;
            return NO;
        }
        if (duplicate) {
            PIFail(e, PIErrorConflict, @"Another customer has the same name, date of birth and postal code.");
            return NO;
        }
        // Column names come only from the normalized key set above, never from caller text.
        NSArray *keys = [values allKeys];
        NSMutableArray *assignments = [NSMutableArray array];
        NSMutableArray *params = [NSMutableArray array];
        for (NSString *key in keys) {
            [assignments addObject:[NSString stringWithFormat:@"%@ = ?", key]];
            [params addObject:values[key]];
        }
        [assignments addObject:@"updated_at = ?"];
        [params addObject:PITimestampNowString()];
        [params addObject:@(customerId)];
        // static-check: allow-sql-format column names come from the normalized key set, values are bound
        NSString *sql = [NSString stringWithFormat:@"UPDATE customers SET %@ WHERE id = ?", [assignments componentsJoinedByString:@", "]];
        if (![db run:sql params:params error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        NSString *detail = [NSString stringWithFormat:@"updated fields: %@", [[keys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]];
        return PIAuditWrite(db, ctx.username, @"CUSTOMER_UPDATE", @"CUSTOMER", [NSString stringWithFormat:@"%lld", (long long)customerId], @"SUCCESS", detail, e);
    } error:error];
    return ok;
}

// Returns one customer row.
- (NSDictionary *)customerById:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_CUSTOMER_READ, error)) return nil;
    return PICustomerFetch(_db, customerId, error);
}

// LIKE search on customer number and name; the wildcard characters in user input are escaped.
- (NSArray *)searchCustomers:(NSString *)query context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_CUSTOMER_READ, error)) return nil;
    NSString *text = [query isKindOfClass:[NSString class]] ? [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (text.length == 0 || (NSInteger)text.length > PICustomerMaxQueryLength) {
        PIFail(error, PIErrorValidation, @"Search text must be 1 to 80 characters.");
        return nil;
    }
    NSString *pattern = [NSString stringWithFormat:@"%%%@%%", PIEscapeLike(text)];
    return [_db query:@"SELECT id, customer_no, full_name, postal_code, status FROM customers WHERE customer_no LIKE ? ESCAPE '\\' OR full_name LIKE ? ESCAPE '\\' ORDER BY full_name LIMIT ?"
               params:@[pattern, pattern, @(_limit)] error:error];
}

// Adds a property to an ACTIVE customer; the customer check and insert run in one transaction with the audit row.
- (NSDictionary *)addProperty:(NSDictionary *)fields customerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_CUSTOMER_WRITE, error)) return nil;
    NSDictionary *values = PINormalizeProperty(fields, error);
    if (values == nil) return nil;
    PIDatabase *db = _db;
    __block int64_t newId = 0;
    BOOL ok = [db runInTransaction:^BOOL(NSError **e) {
        NSError *inner = nil;
        NSDictionary *customer = PICustomerFetch(db, customerId, &inner);
        if (customer == nil) {
            if (e) *e = inner;
            return NO;
        }
        if (![customer[@"status"] isEqualToString:@"ACTIVE"]) {
            PIFail(e, PIErrorInvalidTransition, @"Properties can only be added to an active customer.");
            return NO;
        }
        NSArray *params = @[@(customerId), values[@"address_line"], values[@"city"], values[@"region"], values[@"postal_code"],
                            values[@"construction"], values[@"year_built"], values[@"protection_class"], values[@"occupancy"],
                            values[@"replacement_cost_cents"], values[@"flood_zone"], values[@"territory"], PITimestampNowString()];
        if (![db run:@"INSERT INTO properties (customer_id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)"
              params:params error:&inner]) {
            if (e) *e = inner;
            return NO;
        }
        newId = [db lastInsertRowId];
        return PIAuditWrite(db, ctx.username, @"PROPERTY_ADD", @"PROPERTY", [NSString stringWithFormat:@"%lld", (long long)newId], @"SUCCESS",
                            [NSString stringWithFormat:@"property added to customer %lld", (long long)customerId], e);
    } error:error];
    if (!ok) return nil;
    NSArray *rows = [db query:@"SELECT id, customer_id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory, created_at FROM properties WHERE id = ?"
                       params:@[@(newId)] error:error];
    return rows.count > 0 ? rows[0] : nil;
}

// Lists properties of a customer, oldest first, bounded by the search limit.
- (NSArray *)propertiesForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_CUSTOMER_READ, error)) return nil;
    return [_db query:@"SELECT id, address_line, city, region, postal_code, construction, year_built, protection_class, occupancy, replacement_cost_cents, flood_zone, territory FROM properties WHERE customer_id = ? ORDER BY id LIMIT ?"
               params:@[@(customerId), @(_limit)] error:error];
}

// Lists policies of a customer, newest first, bounded by the search limit.
- (NSArray *)policiesForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_POLICY_READ, error)) return nil;
    return [_db query:@"SELECT id, policy_no, property_id, status, term_start, term_end, building_limit_cents, contents_limit_cents, liability_limit_cents, deductible_cents, premium_cents FROM policies WHERE customer_id = ? ORDER BY id DESC LIMIT ?"
               params:@[@(customerId), @(_limit)] error:error];
}

// Audit rows for the customer and its properties and policies, newest first, bounded by the search limit.
- (NSArray *)historyForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error {
    if (!PICheck(_db, ctx, PI_PERM_CUSTOMER_READ, error)) return nil;
    NSString *cid = [NSString stringWithFormat:@"%lld", (long long)customerId];
    NSString *sql = @"SELECT id, occurred_at, actor, action, entity_type, entity_id, outcome, detail FROM audit_log "
                    @"WHERE (entity_type = 'CUSTOMER' AND entity_id = ?) "
                    @"OR (entity_type = 'PROPERTY' AND entity_id IN (SELECT CAST(id AS TEXT) FROM properties WHERE customer_id = ?)) "
                    @"OR (entity_type = 'POLICY' AND entity_id IN (SELECT CAST(id AS TEXT) FROM policies WHERE customer_id = ?)) "
                    @"ORDER BY id DESC LIMIT ?";
    return [_db query:sql params:@[cid, @(customerId), @(customerId), @(_limit)] error:error];
}

@end
