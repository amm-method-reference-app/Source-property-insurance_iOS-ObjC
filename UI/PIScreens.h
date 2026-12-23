#import <UIKit/UIKit.h>

@class PIServices;

/// Factory for every workflow screen; each method composes the generic controllers with real service calls.
@interface PIScreens : NSObject

/// Customer search list with create, detail, properties, policies and history.
+ (UIViewController *)customersScreenWithServices:(PIServices *)services;
/// Policy list searchable by status, with quote and detail screens.
+ (UIViewController *)policiesScreenWithServices:(PIServices *)services;
/// Claim list searchable by status, with FNOL and detail screens.
+ (UIViewController *)claimsScreenWithServices:(PIServices *)services;
/// Open underwriting referrals with approve and decline.
+ (UIViewController *)referralsScreenWithServices:(PIServices *)services;
/// Moratorium list with an add form.
+ (UIViewController *)moratoriumsScreenWithServices:(PIServices *)services;
/// Quoted and referred policies; each opens the rating worksheet with rating_detail.
+ (UIViewController *)ratingWorksheetsScreenWithServices:(PIServices *)services;
/// Overdue invoices as of today; each opens the invoice with a record-payment action.
+ (UIViewController *)billingScreenWithServices:(PIServices *)services;
/// Invoices for the policy id typed into the search bar.
+ (UIViewController *)billingByPolicyScreenWithServices:(PIServices *)services;
/// Commission list.
+ (UIViewController *)commissionsScreenWithServices:(PIServices *)services;
/// Treaty list with an add form; selecting a treaty opens the cede form.
+ (UIViewController *)treatiesScreenWithServices:(PIServices *)services;
/// Cessions for the policy id typed into the search bar.
+ (UIViewController *)cessionsScreenWithServices:(PIServices *)services;
/// Documents for an owner typed as "TYPE ID" (for example POLICY 15), with add and view.
+ (UIViewController *)documentsScreenWithServices:(PIServices *)services;
/// Form that renders a correspondence template and shows the result.
+ (UIViewController *)renderTemplateScreenWithServices:(PIServices *)services;
/// Open tasks of the signed-in user with add and complete.
+ (UIViewController *)tasksScreenWithServices:(PIServices *)services;
/// Notifications of the signed-in user with mark read and send.
+ (UIViewController *)notificationsScreenWithServices:(PIServices *)services;
/// CSV report previews with share and print.
+ (UIViewController *)reportsScreenWithServices:(PIServices *)services;
/// User list with create, reset password and activate or deactivate.
+ (UIViewController *)usersScreenWithServices:(PIServices *)services;
/// Lookup values with an activate or deactivate toggle.
+ (UIViewController *)lookupsScreenWithServices:(PIServices *)services;
/// Audit log search ("type:POLICY actor:name text").
+ (UIViewController *)auditScreenWithServices:(PIServices *)services;
/// System information rows from the admin service.
+ (UIViewController *)systemInfoScreenWithServices:(PIServices *)services;
/// Batch job run history.
+ (UIViewController *)jobRunsScreenWithServices:(PIServices *)services;
/// Form with a job picker and an as-of date that runs a batch job and shows the result.
+ (UIViewController *)runJobScreenWithServices:(PIServices *)services;

@end
