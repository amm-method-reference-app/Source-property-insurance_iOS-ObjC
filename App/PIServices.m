#import "PIServices.h"

// Process-wide instance set by the designated initializer.
static PIServices *PIServicesShared = nil;

@interface PIServices ()
@property (nonatomic, strong, readwrite) PIDatabase *database;
@property (nonatomic, strong, readwrite) PIConfig *config;
@property (nonatomic, strong, readwrite) PIAuthService *auth;
@property (nonatomic, strong, readwrite) PIAuditService *audit;
@property (nonatomic, strong, readwrite) PICustomerService *customers;
@property (nonatomic, strong, readwrite) PIPolicyService *policies;
@property (nonatomic, strong, readwrite) PIUnderwritingService *underwriting;
@property (nonatomic, strong, readwrite) PIClaimService *claims;
@property (nonatomic, strong, readwrite) PIBillingService *billing;
@property (nonatomic, strong, readwrite) PIReinsuranceService *reinsurance;
@property (nonatomic, strong, readwrite) PIDocumentService *documents;
@property (nonatomic, strong, readwrite) PIWorkflowService *workflow;
@property (nonatomic, strong, readwrite) PIReportService *reports;
@property (nonatomic, strong, readwrite) PIAdminService *admin;
@property (nonatomic, strong, readwrite) PIJobService *jobs;
@end

@implementation PIServices

+ (instancetype)sharedServices
{
  return PIServicesShared;
}

- (instancetype)initWithDatabase:(PIDatabase *)database config:(PIConfig *)config documentsDirectory:(NSString *)documentsDirectory
{
  self = [super init];
  if (self) {
    _database = database;
    _config = config;
    _auth = [[PIAuthService alloc] initWithDatabase:database config:config];
    _audit = [[PIAuditService alloc] initWithDatabase:database];
    _customers = [[PICustomerService alloc] initWithDatabase:database config:config];
    _policies = [[PIPolicyService alloc] initWithDatabase:database config:config];
    _underwriting = [[PIUnderwritingService alloc] initWithDatabase:database];
    _claims = [[PIClaimService alloc] initWithDatabase:database config:config];
    _billing = [[PIBillingService alloc] initWithDatabase:database config:config];
    _reinsurance = [[PIReinsuranceService alloc] initWithDatabase:database];
    _documents = [[PIDocumentService alloc] initWithDatabase:database storageDirectory:documentsDirectory];
    _workflow = [[PIWorkflowService alloc] initWithDatabase:database];
    _reports = [[PIReportService alloc] initWithDatabase:database];
    _admin = [[PIAdminService alloc] initWithDatabase:database];
    _jobs = [[PIJobService alloc] initWithDatabase:database config:config];
    if (PIServicesShared == nil) {
      PIServicesShared = self;
    }
  }
  return self;
}

- (BOOL)signInWithUsername:(NSString *)username password:(NSString *)password error:(NSError **)error
{
  PIContext *signedIn = [self.auth loginWithUsername:username password:password error:error];
  if (signedIn == nil) {
    return NO;
  }
  self.context = signedIn;
  self.sessionToken = signedIn.sessionToken;
  return YES;
}

- (void)signOut
{
  NSString *token = self.sessionToken;
  self.context = nil;
  self.sessionToken = nil;
  if (token.length > 0) {
    (void)[self.auth logoutToken:token];
  }
}

@end
