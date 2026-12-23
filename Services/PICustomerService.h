#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIConfig;
@class PIContext;

// Customers and their properties: validation, duplicate check, bounded search and audit history.
@interface PICustomerService : NSObject

// Designated initializer; config supplies the search and history row limit.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
// Creates a customer after field validation and the duplicate check (name + DOB + postal code -> PIErrorConflict).
- (NSDictionary *)createCustomer:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;
// Updates only the supplied fields of an existing customer; re-runs the duplicate check when identity fields change.
- (BOOL)updateCustomerId:(int64_t)customerId fields:(NSDictionary *)fields context:(PIContext *)ctx error:(NSError **)error;
// Returns one customer row by id, or PIErrorNotFound.
- (NSDictionary *)customerById:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
// Searches customer number and full name (LIKE, escaped), query 1-80 characters, at most searchLimit rows.
- (NSArray *)searchCustomers:(NSString *)query context:(PIContext *)ctx error:(NSError **)error;
// Adds a property to an ACTIVE customer after validating construction, year, class, occupancy, money and zones.
- (NSDictionary *)addProperty:(NSDictionary *)fields customerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
// Lists the customer's properties, bounded by the search limit.
- (NSArray *)propertiesForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
// Lists the customer's policies, bounded by the search limit.
- (NSArray *)policiesForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
// Lists audit rows written for the customer, newest first, bounded by the search limit.
- (NSArray *)historyForCustomerId:(int64_t)customerId context:(PIContext *)ctx error:(NSError **)error;
@end
