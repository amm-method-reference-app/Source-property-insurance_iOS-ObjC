#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIContext;

// Read-only CSV reports and dashboard counts; every export is audited.
@interface PIReportService : NSObject

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db;

// Escapes one CSV field: quotes fields holding , " CR or LF, doubles quotes, prefixes = + - @ (and tab/CR) with an apostrophe.
- (NSString *)csvEscapeField:(NSString *)value;

// Policy CSV (header row then one row per policy whose term starts in the range); status nil means all.
- (NSString *)policyReportCSVWithStatus:(NSString *)status fromDate:(NSString *)from toDate:(NSString *)to context:(PIContext *)ctx error:(NSError **)error;

// Claims CSV (header row then one row per claim reported in the range).
- (NSString *)claimsReportCSVFromDate:(NSString *)from toDate:(NSString *)to context:(PIContext *)ctx error:(NSError **)error;

// Billing CSV of invoices issued on or before the date, with outstanding cents and days overdue as of that date.
- (NSString *)billingReportCSVAsOf:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;

// Dashboard counts: active_policies, open_claims, overdue_invoices, open_referrals, outstanding_cents.
- (NSDictionary *)dashboardCountsContext:(PIContext *)ctx error:(NSError **)error;

// One-field CSV record with the title and UTC generation time (no actor; see the actor variant).
- (NSString *)generatedHeaderForReportTitle:(NSString *)title;

// One-field CSV record with the title, UTC generation time and the actor's username.
- (NSString *)generatedHeaderForReportTitle:(NSString *)title actor:(NSString *)actor;

@end
