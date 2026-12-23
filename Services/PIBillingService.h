#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"

// Billing: invoices, payments, balances, refunds, installment payment plans, overdue and commission listings.
@interface PIBillingService : NSObject

// Designated initializer; config supplies the list limit.
- (instancetype)initWithDatabase:(PIDatabase *)db config:(PIConfig *)config;
// Creates an OPEN invoice on an ACTIVE policy; invoice number is INV-<id>.
- (NSDictionary *)createInvoiceForPolicyId:(int64_t)policyId amountCents:(int64_t)cents dueDate:(NSString *)due context:(PIContext *)ctx error:(NSError **)error;
// Records a payment against an invoice; overpayments are rejected; status becomes PARTIAL or PAID.
- (BOOL)recordPaymentInvoiceId:(int64_t)invoiceId amountCents:(int64_t)cents method:(NSString *)method reference:(NSString *)ref context:(PIContext *)ctx error:(NSError **)error;
// Returns invoiced, paid and outstanding cents for a policy (VOID invoices excluded).
- (NSDictionary *)balanceForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
// Requests a refund of paid money (PENDING_APPROVAL); returns the refund id (0 on failure).
- (NSInteger)requestRefundPolicyId:(int64_t)policyId cents:(int64_t)cents reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;
// Approves or rejects a pending refund; approver must differ from the requester.
- (BOOL)decideRefundId:(int64_t)refundId approve:(BOOL)approve context:(PIContext *)ctx error:(NSError **)error;
// Replaces unpaid invoices with n monthly installments that sum exactly to the premium.
- (BOOL)createPaymentPlanPolicyId:(int64_t)policyId installments:(NSInteger)n startDate:(NSString *)start context:(PIContext *)ctx error:(NSError **)error;
// Lists the invoices of a policy, bounded by the search limit.
- (NSArray *)invoicesForPolicyId:(int64_t)policyId context:(PIContext *)ctx error:(NSError **)error;
// Lists unpaid invoices (OPEN, PARTIAL or OVERDUE) due before the given date.
- (NSArray *)overdueInvoicesAsOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;
// Lists commission rows, newest first, bounded by the search limit.
- (NSArray *)commissionsContext:(PIContext *)ctx error:(NSError **)error;
@end
