#import <Foundation/Foundation.h>
#import "../Core/PIDatabase.h"
#import "../Core/PIConfig.h"
#import "../Core/PIContext.h"
#import "../Security/PIAuthService.h"
#import "../Services/PIAuditService.h"
#import "../Services/PICustomerService.h"
#import "../Services/PIPolicyService.h"
#import "../Services/PIUnderwritingService.h"
#import "../Services/PIClaimService.h"
#import "../Services/PIBillingService.h"
#import "../Services/PIReinsuranceService.h"
#import "../Services/PIDocumentService.h"
#import "../Services/PIWorkflowService.h"
#import "../Services/PIReportService.h"
#import "../Services/PIAdminService.h"
#import "../Services/PIJobService.h"

/// One container for every service and the signed-in session. Created once by AppDelegate and reached
/// through +sharedServices. Services never read the session; they only use the context passed to them.
@interface PIServices : NSObject
/// Open demo database.
@property (nonatomic, strong, readonly) PIDatabase *database;
/// Non-secret configuration.
@property (nonatomic, strong, readonly) PIConfig *config;
/// Sign-in and user administration.
@property (nonatomic, strong, readonly) PIAuthService *auth;
/// Audit trail reads.
@property (nonatomic, strong, readonly) PIAuditService *audit;
/// Customers and properties.
@property (nonatomic, strong, readonly) PICustomerService *customers;
/// Policy lifecycle.
@property (nonatomic, strong, readonly) PIPolicyService *policies;
/// Referrals and moratoriums.
@property (nonatomic, strong, readonly) PIUnderwritingService *underwriting;
/// Claims, payments and fraud review.
@property (nonatomic, strong, readonly) PIClaimService *claims;
/// Invoices, payments, refunds and commissions.
@property (nonatomic, strong, readonly) PIBillingService *billing;
/// Treaties and cessions.
@property (nonatomic, strong, readonly) PIReinsuranceService *reinsurance;
/// Document storage and correspondence.
@property (nonatomic, strong, readonly) PIDocumentService *documents;
/// Tasks and notifications.
@property (nonatomic, strong, readonly) PIWorkflowService *workflow;
/// CSV reports and dashboard counts.
@property (nonatomic, strong, readonly) PIReportService *reports;
/// Lookups and system information.
@property (nonatomic, strong, readonly) PIAdminService *admin;
/// Batch jobs.
@property (nonatomic, strong, readonly) PIJobService *jobs;
/// Context of the signed-in user, nil when signed out.
@property (nonatomic, strong, readwrite) PIContext *context;
/// Session token of the signed-in user, nil when signed out.
@property (nonatomic, copy, readwrite) NSString *sessionToken;
/// Returns the process-wide container created by -initWithDatabase:config:documentsDirectory:.
+ (instancetype)sharedServices;
/// Builds every service over the database; documentsDirectory is where document files are stored.
- (instancetype)initWithDatabase:(PIDatabase *)database config:(PIConfig *)config documentsDirectory:(NSString *)documentsDirectory;
/// Signs in through PIAuthService and stores the context and token on success.
- (BOOL)signInWithUsername:(NSString *)username password:(NSString *)password error:(NSError **)error;
/// Clears the session and ends the server-side session token.
- (void)signOut;
@end
