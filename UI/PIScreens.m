#import "PIScreens.h"
#import "../App/PIServices.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"
#import "../Core/PIMoney.h"
#import "../Core/PIDates.h"
#import "../Security/PIPermissions.h"
#import "PIAlert.h"
#import "PIListViewController.h"
#import "PIDetailViewController.h"
#import "PIFormViewController.h"

#pragma mark - Block types and forward declarations

/// Service call that needs the signed-in context (runs on the service queue).
typedef BOOL (^PIServiceWork)(PIContext *ctx, NSError **error);
/// Form submit work; returns a message on success ("" for none) or nil on failure.
typedef NSString *(^PIFormResultWork)(PIContext *ctx, NSDictionary *values, NSError **error);
/// List loading work.
typedef NSArray *(^PIServiceQuery)(PIContext *ctx, NSString *query, NSError **error);
/// Detail loading work.
typedef NSArray *(^PIServiceRows)(PIContext *ctx, NSError **error);
/// Text loading work for the text result screen.
typedef NSString *(^PITextLoader)(NSError **error);

/// Success message helper for form work blocks: "" on success, nil on failure.
#define PI_OK(expr) ((expr) ? @"" : nil)

static UIViewController *PIPolicyDetail(PIServices *s, int64_t policyId, BOOL worksheet);
static UIViewController *PIInvoiceList(PIServices *s, int64_t policyId);
static UIViewController *PICessionList(PIServices *s, int64_t policyId);
static UIViewController *PIDocumentsList(PIServices *s, NSString *ownerType, int64_t ownerId);
static UIViewController *PIFnolForm(PIServices *s, int64_t policyId);
static UIViewController *PIClaimDetail(PIServices *s, int64_t claimId);

#pragma mark - Text result screen

/// Read-only text screen (CSV preview, document content, job result) with share and print buttons.
@interface PITextResultViewController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, copy) PITextLoader loader;
@property (nonatomic, copy) NSString *text;
/// Creates the screen; the loader runs on the service queue when the view loads.
- (instancetype)initWithTitle:(NSString *)title loader:(PITextLoader)loader;
@end

@implementation PITextResultViewController

- (instancetype)initWithTitle:(NSString *)title loader:(PITextLoader)loader {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        self.title = title;
        _loader = [loader copy];
        _text = @"";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor whiteColor];
    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.editable = NO;
    self.textView.alwaysBounceVertical = YES;
    [PIAlert applyDynamicTypeToView:self.textView textStyle:UIFontTextStyleBody];
    [self.view addSubview:self.textView];
    UIBarButtonItem *share = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(shareTapped:)];
    UIBarButtonItem *print = [[UIBarButtonItem alloc] initWithTitle:@"Print" style:UIBarButtonItemStylePlain target:self action:@selector(printTapped:)];
    self.navigationItem.rightBarButtonItems = @[share, print];
    PITextLoader work = self.loader;
    dispatch_async([PIAlert serviceQueue], ^{
        NSError *error = nil;
        NSString *loaded = work ? work(&error) : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            self.text = loaded ?: @"";
            self.textView.text = loaded ?: [PIAlert safeMessageForError:[PIAlert errorOrFallback:error]];
        });
    });
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [PIAlert decorateNavigationItem:self.navigationItem];
}

/// Opens the system share sheet with the text (popover on iPad).
- (void)shareTapped:(UIBarButtonItem *)sender {
    UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[self.text] applicationActivities:nil];
    sheet.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:sheet animated:YES completion:nil];
}

/// Prints the text with the system print dialog.
- (void)printTapped:(UIBarButtonItem *)sender {
    if (![UIPrintInteractionController isPrintingAvailable] || self.text.length == 0) {
        [PIAlert showTitle:@"Print" message:@"Printing is not available or there is nothing to print." from:self];
        return;
    }
    UIPrintInfo *info = [UIPrintInfo printInfo];
    info.outputType = UIPrintInfoOutputGeneral;
    info.jobName = self.title ?: @"Report";
    UIPrintInteractionController *printer = [UIPrintInteractionController sharedPrintController];
    printer.printInfo = info;
    printer.printFormatter = [[UISimpleTextPrintFormatter alloc] initWithText:self.text];
    [printer presentFromBarButtonItem:sender animated:YES completionHandler:nil];
}

@end

#pragma mark - Formatting helpers

/// Returns the signed-in context or a sign-in error.
static PIContext *PIUIContext(PIServices *s, NSError **error) {
    PIContext *ctx = s.context;
    if (ctx == nil && error != NULL) {
        *error = PIMakeError(PIErrorAuthentication, @"Please sign in again.");
    }
    return ctx;
}

/// Display text for a record value; "-" when empty.
static NSString *PIText(id value) {
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
        return value;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)value stringValue];
    }
    return @"-";
}

/// Display text for a cents value.
static NSString *PIMoneyText(id value) {
    return [value isKindOfClass:[NSNumber class]] ? PIMoneyFormatCents([(NSNumber *)value longLongValue]) : @"-";
}

/// Builds label/value rows from "Label=key;Label=$moneyKey;Label=?flagKey" (a $ key is cents, a ? key is yes/no).
static NSArray *PIRowsFromRecord(NSDictionary *record, NSString *spec) {
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *part in [spec componentsSeparatedByString:@";"]) {
        NSArray *pair = [part componentsSeparatedByString:@"="];
        if (pair.count != 2) {
            continue;
        }
        NSString *key = pair[1];
        id value = nil;
        if ([key hasPrefix:@"$"]) {
            value = PIMoneyText(record[[key substringFromIndex:1]]);
        } else if ([key hasPrefix:@"?"]) {
            value = [record[[key substringFromIndex:1]] boolValue] ? @"Yes" : @"No";
        } else {
            value = PIText(record[key]);
        }
        [rows addObject:@[pair[0], value]];
    }
    return rows;
}

/// Pre-fill values (strings) for a form from the named record keys.
static NSDictionary *PIInitialFromRecord(NSDictionary *record, NSArray *keys) {
    NSMutableDictionary *initial = [NSMutableDictionary dictionary];
    for (NSString *key in keys) {
        id value = record[key];
        if ([value isKindOfClass:[NSString class]]) {
            initial[key] = value;
        } else if ([value isKindOfClass:[NSNumber class]]) {
            initial[key] = [(NSNumber *)value stringValue];
        }
    }
    return initial;
}

/// Row formatter result.
static NSDictionary *PIFmt(NSString *title, NSString *subtitle) {
    return @{@"title": title ?: @"", @"subtitle": subtitle ?: @""};
}

/// Parses a positive numeric id typed by the user.
static BOOL PIParseId(NSString *text, int64_t *out, NSError **error) {
    NSScanner *scanner = [NSScanner scannerWithString:[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
    long long value = 0;
    if ([scanner scanLongLong:&value] && [scanner isAtEnd] && value > 0) {
        *out = value;
        return YES;
    }
    if (error != NULL) {
        *error = PIMakeError(PIErrorValidation, @"Enter a numeric id such as 15.");
    }
    return NO;
}

/// Shows a result alert from the front-most controller.
static void PIAnnounce(NSString *title, NSString *message) {
    [PIAlert showTitle:title message:message from:nil];
}

/// Pushes a screen onto the navigation stack that is currently on top.
static void PIPushOnFront(UIViewController *screen) {
    UIViewController *front = [PIAlert frontmostControllerFrom:nil];
    UINavigationController *nav = [front isKindOfClass:[UINavigationController class]] ? (UINavigationController *)front : front.navigationController;
    [nav pushViewController:screen animated:YES];
}

#pragma mark - Generic screen builders

/// Form field shorthand.
static PIFormField *PIFld(NSString *key, NSString *title, PIFormFieldKind kind, BOOL required) {
    return [PIFormField fieldWithKey:key title:title kind:kind required:required];
}

/// Secure text field shorthand.
static PIFormField *PISecret(NSString *key, NSString *title) {
    PIFormField *field = PIFld(key, title, PIFormFieldText, YES);
    field.secure = YES;
    return field;
}

/// Builds a form whose work returns a message; the deliver block shows the message after the form closes.
static PIFormViewController *PIBuildForm(PIServices *s, NSString *title, NSArray *fields, NSDictionary *initial, PIFormResultWork work, void (^deliver)(NSString *result)) {
    __block NSString *result = nil;
    PIFormViewController *form = [[PIFormViewController alloc] initWithFields:fields submitTitle:title completion:^BOOL(NSDictionary *values, NSError **error) {
        PIContext *ctx = PIUIContext(s, error);
        result = ctx ? work(ctx, values, error) : nil;
        return result != nil;
    }];
    form.title = title;
    form.initialValues = initial;
    form.onFinish = ^{
        if (result.length > 0) {
            deliver(result);
        }
    };
    return form;
}

/// Form that announces the work message in an alert.
static PIFormViewController *PIForm(PIServices *s, NSString *title, NSArray *fields, NSDictionary *initial, PIFormResultWork work) {
    return PIBuildForm(s, title, fields, initial, work, ^(NSString *result) {
        PIAnnounce(title, result);
    });
}

/// Form that shows the work message in the text result screen (report preview, rendered letter, job result).
static PIFormViewController *PITextForm(PIServices *s, NSString *title, NSArray *fields, NSDictionary *initial, PIFormResultWork work) {
    return PIBuildForm(s, title, fields, initial, work, ^(NSString *result) {
        PIPushOnFront([[PITextResultViewController alloc] initWithTitle:title loader:^NSString *(NSError **error) {
            return result;
        }]);
    });
}

/// Searchable list screen; a nil placeholder hides the search bar.
static PIListViewController *PIList(PIServices *s, NSString *title, NSString *placeholder, PIServiceQuery query, PIListFormatter formatter) {
    PIListViewController *list = [[PIListViewController alloc] initWithTitle:title loader:^NSArray *(NSString *text, NSError **error) {
        PIContext *ctx = PIUIContext(s, error);
        return ctx ? query(ctx, text, error) : nil;
    } formatter:formatter];
    list.searchPlaceholder = placeholder;
    list.searchEnabled = placeholder != nil;
    return list;
}

/// Detail screen whose rows come from a service call.
static PIDetailViewController *PIDetail(PIServices *s, NSString *title, PIServiceRows rows, NSArray *actions) {
    return [[PIDetailViewController alloc] initWithTitle:title loader:^NSArray *(NSError **error) {
        PIContext *ctx = PIUIContext(s, error);
        return ctx ? rows(ctx, error) : nil;
    } actions:actions];
}

/// Detail screen for a record that is already loaded (no service call).
static PIDetailViewController *PIStaticDetail(NSString *title, NSArray *rows, NSArray *actions) {
    return [[PIDetailViewController alloc] initWithTitle:title loader:^NSArray *(NSError **error) {
        return rows;
    } actions:actions];
}

/// Detail action that opens a form.
static PIDetailAction *PIFormAction(PIServices *s, NSString *title, NSArray *fields, NSDictionary *initial, PIFormResultWork work) {
    return [PIDetailAction actionWithTitle:title navigation:^UIViewController *{
        return PIForm(s, title, fields, initial, work);
    }];
}

/// Detail action that confirms and runs a service call.
static PIDetailAction *PIWorkAction(PIServices *s, NSString *title, BOOL destructive, PIServiceWork work) {
    return [PIDetailAction actionWithTitle:title destructive:destructive work:^NSError *{
        NSError *error = nil;
        PIContext *ctx = PIUIContext(s, &error);
        if (ctx != nil && work(ctx, &error)) {
            return nil;
        }
        return [PIAlert errorOrFallback:error];
    }];
}

/// Detail action that opens another screen.
static PIDetailAction *PIOpenAction(NSString *title, PIDetailNavigation open) {
    return [PIDetailAction actionWithTitle:title navigation:open];
}

#pragma mark - Customers and properties

/// Fields shared by the create and edit customer forms.
static NSArray *PICustomerFields(void) {
    return @[PIFld(@"full_name", @"Full name", PIFormFieldText, YES),
             PIFld(@"date_of_birth", @"Date of birth", PIFormFieldDate, NO),
             PIFld(@"email", @"Email", PIFormFieldText, NO),
             PIFld(@"phone", @"Phone", PIFormFieldText, NO),
             PIFld(@"address_line", @"Address", PIFormFieldText, YES),
             PIFld(@"city", @"City", PIFormFieldText, YES),
             PIFld(@"region", @"Region", PIFormFieldText, YES),
             PIFld(@"postal_code", @"Postal code", PIFormFieldText, YES)];
}

/// Fields of the add property form.
static NSArray *PIPropertyFields(void) {
    return @[PIFld(@"address_line", @"Address", PIFormFieldText, YES),
             PIFld(@"city", @"City", PIFormFieldText, YES),
             PIFld(@"region", @"Region", PIFormFieldText, YES),
             PIFld(@"postal_code", @"Postal code", PIFormFieldText, YES),
             [PIFormField choiceWithKey:@"construction" title:@"Construction" choices:@[@"FRAME", @"MASONRY", @"STEEL"]],
             [PIFormField integerWithKey:@"year_built" title:@"Year built" minimum:1800 maximum:2100],
             [PIFormField integerWithKey:@"protection_class" title:@"Protection class (1-10)" minimum:1 maximum:10],
             [PIFormField choiceWithKey:@"occupancy" title:@"Occupancy" choices:@[@"OWNER_OCCUPIED", @"TENANT", @"SEASONAL"]],
             PIFld(@"replacement_cost_cents", @"Replacement cost", PIFormFieldMoney, YES),
             [PIFormField choiceWithKey:@"flood_zone" title:@"Flood zone" choices:@[@"NONE", @"X", @"A", @"AE"]],
             [PIFormField choiceWithKey:@"territory" title:@"Territory" choices:@[@"T1", @"T2", @"T3", @"T4", @"T5"]]];
}

/// Quote form; a known property id is pre-filled, otherwise the user types it.
static UIViewController *PIQuoteForm(PIServices *s, int64_t propertyId) {
    NSArray *fields = @[[PIFormField integerWithKey:@"property_id" title:@"Property id" minimum:1 maximum:LLONG_MAX],
                        PIFld(@"term_start", @"Term start", PIFormFieldDate, YES),
                        PIFld(@"building_limit_cents", @"Building limit", PIFormFieldMoney, YES),
                        PIFld(@"contents_limit_cents", @"Contents limit", PIFormFieldMoney, YES),
                        PIFld(@"liability_limit_cents", @"Liability limit", PIFormFieldMoney, YES),
                        PIFld(@"deductible_cents", @"Deductible", PIFormFieldMoney, YES),
                        PIFld(@"producer_username", @"Producer username", PIFormFieldText, YES)];
    NSMutableDictionary *initial = [NSMutableDictionary dictionaryWithObjectsAndKeys:PIDateTodayString(), @"term_start", nil];
    if (s.context.username != nil) {
        initial[@"producer_username"] = s.context.username;
    }
    if (propertyId > 0) {
        initial[@"property_id"] = [NSString stringWithFormat:@"%lld", (long long)propertyId];
    }
    return PIForm(s, @"New quote", fields, initial, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
        NSMutableDictionary *quoteFields = [values mutableCopy];
        [quoteFields removeObjectForKey:@"property_id"];
        NSDictionary *policy = [s.policies quoteForPropertyId:[values[@"property_id"] longLongValue] fields:quoteFields context:ctx error:error];
        if (policy == nil) {
            return nil;
        }
        return [NSString stringWithFormat:@"Policy %@ is %@ with premium %@.", PIText(policy[@"policy_no"]), PIText(policy[@"status"]), PIMoneyText(policy[@"premium_cents"])];
    });
}

/// Property record screen with the quote action.
static UIViewController *PIPropertyDetail(PIServices *s, NSDictionary *property) {
    NSString *spec = @"Address=address_line;City=city;Region=region;Postal code=postal_code;Construction=construction;Year built=year_built;Protection class=protection_class;Occupancy=occupancy;Replacement cost=$replacement_cost_cents;Flood zone=flood_zone;Territory=territory";
    int64_t propertyId = [property[@"id"] longLongValue];
    PIDetailViewController *detail = PIStaticDetail(@"Property", PIRowsFromRecord(property, spec), @[
        PIOpenAction(@"Get a quote", ^UIViewController *{ return PIQuoteForm(s, propertyId); })]);
    return detail;
}

/// One-line policy summary used by every policy list.
static NSDictionary *PIPolicyRow(NSDictionary *policy) {
    return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(policy[@"policy_no"]), PIText(policy[@"status"])],
                 [NSString stringWithFormat:@"%@ to %@  premium %@", PIText(policy[@"term_start"]), PIText(policy[@"term_end"]), PIMoneyText(policy[@"premium_cents"])]);
}

/// Customer record screen with edit, property, policy, history and document actions.
static UIViewController *PICustomerDetail(PIServices *s, int64_t customerId) {
    // The loader keeps the latest record so the edit form can be pre-filled with current values.
    __block NSDictionary *latest = nil;
    NSString *spec = @"Customer no=customer_no;Name=full_name;Date of birth=date_of_birth;Email=email;Phone=phone;Address=address_line;City=city;Region=region;Postal code=postal_code;Status=status";
    NSArray *editKeys = @[@"full_name", @"date_of_birth", @"email", @"phone", @"address_line", @"city", @"region", @"postal_code"];
    NSArray *actions = @[
        PIOpenAction(@"Edit customer", ^UIViewController *{
            return PIForm(s, @"Edit customer", PICustomerFields(), PIInitialFromRecord(latest, editKeys), ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
                return PI_OK([s.customers updateCustomerId:customerId fields:values context:ctx error:error]);
            });
        }),
        PIFormAction(s, @"Add property", PIPropertyFields(), nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.customers addProperty:values customerId:customerId context:ctx error:error] != nil);
        }),
        PIOpenAction(@"Properties", ^UIViewController *{
            PIListViewController *list = PIList(s, @"Properties", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
                return [s.customers propertiesForCustomerId:customerId context:ctx error:error];
            }, ^NSDictionary *(NSDictionary *row) {
                return PIFmt([NSString stringWithFormat:@"#%@  %@", PIText(row[@"id"]), PIText(row[@"address_line"])],
                             [NSString stringWithFormat:@"%@ %@  territory %@", PIText(row[@"city"]), PIText(row[@"postal_code"]), PIText(row[@"territory"])]);
            });
            list.emptyText = @"This customer has no properties yet.";
            list.onSelect = ^UIViewController *(NSDictionary *row) { return PIPropertyDetail(s, row); };
            return list;
        }),
        PIOpenAction(@"Policies", ^UIViewController *{
            PIListViewController *list = PIList(s, @"Customer policies", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
                return [s.customers policiesForCustomerId:customerId context:ctx error:error];
            }, ^NSDictionary *(NSDictionary *row) { return PIPolicyRow(row); });
            list.emptyText = @"This customer has no policies yet.";
            list.onSelect = ^UIViewController *(NSDictionary *row) { return PIPolicyDetail(s, [row[@"id"] longLongValue], NO); };
            return list;
        }),
        PIOpenAction(@"History", ^UIViewController *{
            PIListViewController *list = PIList(s, @"Customer history", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
                return [s.customers historyForCustomerId:customerId context:ctx error:error];
            }, ^NSDictionary *(NSDictionary *row) {
                return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"action"]), PIText(row[@"outcome"])],
                             [NSString stringWithFormat:@"%@  %@ %@  by %@", PIText(row[@"occurred_at"]), PIText(row[@"entity_type"]), PIText(row[@"entity_id"]), PIText(row[@"actor"])]);
            });
            return list;
        }),
        PIOpenAction(@"Documents", ^UIViewController *{ return PIDocumentsList(s, @"CUSTOMER", customerId); })];
    return PIDetail(s, @"Customer", ^NSArray *(PIContext *ctx, NSError **error) {
        NSDictionary *customer = [s.customers customerById:customerId context:ctx error:error];
        latest = customer;
        return customer ? PIRowsFromRecord(customer, spec) : nil;
    }, actions);
}

#pragma mark - Policies

/// Policy screen; the worksheet variant shows the rating detail with only the bind action.
static UIViewController *PIPolicyDetail(PIServices *s, int64_t policyId, BOOL worksheet) {
    NSString *spec = @"Policy no=policy_no;Status=status;Premium=$premium_cents;Rating detail=rating_detail;Referral reason=referral_reason;Term start=term_start;Term end=term_end;Building limit=$building_limit_cents;Contents limit=$contents_limit_cents;Liability limit=$liability_limit_cents;Deductible=$deductible_cents;Customer id=customer_id;Property id=property_id;Producer=producer_username;Cancelled at=cancelled_at;Cancel reason=cancel_reason;Renewed from=renewed_from_id";
    NSMutableArray *actions = [NSMutableArray arrayWithObject:PIWorkAction(s, @"Bind policy", NO, ^BOOL(PIContext *ctx, NSError **error) {
        return [s.policies bindPolicyId:policyId context:ctx error:error];
    })];
    if (!worksheet) {
        [actions addObjectsFromArray:@[
            PIFormAction(s, @"Endorse", @[PIFld(@"description", @"Description", PIFormFieldText, YES),
                                          [PIFormField integerWithKey:@"premium_delta_cents" title:@"Premium change (cents, may be negative)" minimum:-100000000000 maximum:100000000000],
                                          [PIFormField integerWithKey:@"limit_delta_cents" title:@"Contents limit change (cents)" minimum:-100000000000 maximum:100000000000]], nil,
                         ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
                return PI_OK([s.policies endorsePolicyId:policyId description:values[@"description"] premiumDeltaCents:[values[@"premium_delta_cents"] longLongValue] limitDeltaCents:[values[@"limit_delta_cents"] longLongValue] context:ctx error:error]);
            }),
            PIWorkAction(s, @"Renew policy", NO, ^BOOL(PIContext *ctx, NSError **error) {
                return [s.policies renewPolicyId:policyId context:ctx error:error] != nil;
            }),
            PIFormAction(s, @"Cancel policy", @[PIFld(@"reason", @"Reason", PIFormFieldMultiline, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
                return PI_OK([s.policies cancelPolicyId:policyId reason:values[@"reason"] context:ctx error:error]);
            }),
            PIWorkAction(s, @"Reinstate policy", NO, ^BOOL(PIContext *ctx, NSError **error) {
                return [s.policies reinstatePolicyId:policyId context:ctx error:error];
            }),
            PIFormAction(s, @"Create invoice", @[PIFld(@"amount", @"Amount", PIFormFieldMoney, YES), PIFld(@"due_date", @"Due date", PIFormFieldDate, YES)], nil,
                         ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
                NSDictionary *invoice = [s.billing createInvoiceForPolicyId:policyId amountCents:[values[@"amount"] longLongValue] dueDate:values[@"due_date"] context:ctx error:error];
                return invoice ? [NSString stringWithFormat:@"Invoice %@ created.", PIText(invoice[@"invoice_no"])] : nil;
            }),
            PIFormAction(s, @"Payment plan", @[[PIFormField integerWithKey:@"installments" title:@"Installments (2-12)" minimum:2 maximum:12], PIFld(@"start_date", @"First due date", PIFormFieldDate, YES)],
                         @{@"start_date": PIDateTodayString()}, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
                return PI_OK([s.billing createPaymentPlanPolicyId:policyId installments:[values[@"installments"] integerValue] startDate:values[@"start_date"] context:ctx error:error]);
            }),
            PIFormAction(s, @"Request refund", @[PIFld(@"amount", @"Amount", PIFormFieldMoney, YES), PIFld(@"reason", @"Reason", PIFormFieldText, YES)], nil,
                         ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
                NSInteger refundId = [s.billing requestRefundPolicyId:policyId cents:[values[@"amount"] longLongValue] reason:values[@"reason"] context:ctx error:error];
                return refundId > 0 ? [NSString stringWithFormat:@"Refund request %ld was created. Decide it under Billing, Invoices by policy.", (long)refundId] : nil;
            }),
            PIFormAction(s, @"Cede to treaty", @[[PIFormField integerWithKey:@"treaty_id" title:@"Treaty id" minimum:1 maximum:LLONG_MAX]], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
                return PI_OK([s.reinsurance cedePolicyId:policyId treatyId:[values[@"treaty_id"] longLongValue] context:ctx error:error]);
            }),
            PIOpenAction(@"Invoices", ^UIViewController *{ return PIInvoiceList(s, policyId); }),
            PIOpenAction(@"Cessions", ^UIViewController *{ return PICessionList(s, policyId); }),
            PIOpenAction(@"Documents", ^UIViewController *{ return PIDocumentsList(s, @"POLICY", policyId); }),
            PIOpenAction(@"File a claim", ^UIViewController *{ return PIFnolForm(s, policyId); })]];
    }
    return PIDetail(s, worksheet ? @"Rating worksheet" : @"Policy", ^NSArray *(PIContext *ctx, NSError **error) {
        NSDictionary *policy = [s.policies policyById:policyId context:ctx error:error];
        if (policy == nil) {
            return nil;
        }
        NSMutableArray *rows = [NSMutableArray arrayWithArray:PIRowsFromRecord(policy, spec)];
        if (!worksheet) {
            // Endorsements and the balance are extras: a failure there must not hide the policy itself.
            NSError *extra = nil;
            for (NSDictionary *item in [s.policies endorsementsForPolicyId:policyId context:ctx error:&extra]) {
                [rows addObject:@[[NSString stringWithFormat:@"Endorsement %@", PIText(item[@"seq"])],
                                  [NSString stringWithFormat:@"%@ (premium %@, limit %@)", PIText(item[@"description"]), PIMoneyText(item[@"premium_delta_cents"]), PIMoneyText(item[@"limit_delta_cents"])]]];
            }
            NSDictionary *balance = [s.billing balanceForPolicyId:policyId context:ctx error:&extra];
            if (balance != nil) {
                [rows addObjectsFromArray:PIRowsFromRecord(balance, @"Invoiced=$invoiced_cents;Paid=$paid_cents;Outstanding=$outstanding_cents")];
            }
        }
        return rows;
    }, actions);
}

#pragma mark - Claims

/// Claim status filter: a status typed in the search bar goes to the service, anything else filters locally.
static NSArray *PISearchClaims(PIServices *s, PIContext *ctx, NSString *text, NSError **error) {
    NSString *status = [text uppercaseString];
    BOOL known = [@[@"OPEN", @"FRAUD_REVIEW", @"SETTLED", @"CLOSED", @"DENIED"] containsObject:status];
    return [s.claims searchClaimsWithStatus:known ? status : nil context:ctx error:error];
}

/// First-notice-of-loss form; the policy id is pre-filled when known.
static UIViewController *PIFnolForm(PIServices *s, int64_t policyId) {
    NSArray *fields = @[[PIFormField integerWithKey:@"policy_id" title:@"Policy id" minimum:1 maximum:LLONG_MAX],
                        PIFld(@"loss_date", @"Loss date", PIFormFieldDate, YES),
                        [PIFormField choiceWithKey:@"cause_code" title:@"Cause of loss" choices:@[@"FIRE", @"WATER", @"WIND", @"THEFT", @"LIABILITY", @"HAIL", @"FLOOD"]],
                        PIFld(@"description", @"Description (10-2000 characters)", PIFormFieldMultiline, YES),
                        PIFld(@"reserve_cents", @"Initial reserve", PIFormFieldMoney, NO)];
    NSMutableDictionary *initial = [NSMutableDictionary dictionaryWithObject:PIDateTodayString() forKey:@"loss_date"];
    if (policyId > 0) {
        initial[@"policy_id"] = [NSString stringWithFormat:@"%lld", (long long)policyId];
    }
    return PIForm(s, @"File a claim", fields, initial, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
        NSMutableDictionary *claimFields = [values mutableCopy];
        [claimFields removeObjectForKey:@"policy_id"];
        NSDictionary *claim = [s.claims fileClaimForPolicyId:[values[@"policy_id"] longLongValue] fields:claimFields context:ctx error:error];
        return claim ? [NSString stringWithFormat:@"Claim %@ was filed.", PIText(claim[@"claim_no"])] : nil;
    });
}

/// Activity list of a claim.
static UIViewController *PIClaimActivities(PIServices *s, int64_t claimId) {
    PIListViewController *list = PIList(s, @"Claim activity", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.claims activitiesForClaimId:claimId context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"activity_type"]), PIText(row[@"created_at"])],
                     [NSString stringWithFormat:@"%@  (%@)", PIText(row[@"note"]), PIText(row[@"actor"])]);
    });
    list.emptyText = @"No activity has been recorded.";
    return list;
}

/// Claim record screen with every adjuster, supervisor and payment action.
static UIViewController *PIClaimDetail(PIServices *s, int64_t claimId) {
    NSString *spec = @"Claim no=claim_no;Status=status;Policy id=policy_id;Loss date=loss_date;Reported=reported_date;Cause=cause_code;Description=description;Assigned to=assigned_to;Reserve=$reserve_cents;Paid=$paid_cents;Recovery=$recovery_cents;Fraud score=fraud_score;Subrogation=subrogation_status";
    NSArray *actions = @[
        PIFormAction(s, @"Assign adjuster", @[PIFld(@"username", @"Adjuster username", PIFormFieldText, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.claims assignClaimId:claimId toUsername:values[@"username"] context:ctx error:error]);
        }),
        PIFormAction(s, @"Set reserve", @[PIFld(@"amount", @"Reserve", PIFormFieldMoney, YES), PIFld(@"reason", @"Reason", PIFormFieldText, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.claims setReserveCents:[values[@"amount"] longLongValue] claimId:claimId reason:values[@"reason"] context:ctx error:error]);
        }),
        PIFormAction(s, @"Add note", @[PIFld(@"text", @"Note", PIFormFieldMultiline, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.claims addNoteClaimId:claimId text:values[@"text"] context:ctx error:error]);
        }),
        PIFormAction(s, @"Request payment", @[PIFld(@"payee", @"Payee", PIFormFieldText, YES), PIFld(@"amount", @"Amount", PIFormFieldMoney, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            NSInteger paymentId = [s.claims requestPaymentClaimId:claimId payee:values[@"payee"] cents:[values[@"amount"] longLongValue] context:ctx error:error];
            return paymentId > 0 ? [NSString stringWithFormat:@"Payment request %ld is waiting for approval. Note this number; a supervisor needs it.", (long)paymentId] : nil;
        }),
        PIFormAction(s, @"Approve or reject payment", @[[PIFormField integerWithKey:@"payment_id" title:@"Payment request id" minimum:1 maximum:LLONG_MAX],
                                                        [PIFormField choiceWithKey:@"decision" title:@"Decision" choices:@[@"APPROVE", @"REJECT"]]], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.claims decidePaymentId:[values[@"payment_id"] longLongValue] approve:[values[@"decision"] isEqualToString:@"APPROVE"] context:ctx error:error]);
        }),
        PIFormAction(s, @"Record recovery", @[PIFld(@"amount", @"Amount", PIFormFieldMoney, YES), PIFld(@"source", @"Source", PIFormFieldText, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.claims recordRecoveryClaimId:claimId cents:[values[@"amount"] longLongValue] source:values[@"source"] context:ctx error:error]);
        }),
        PIFormAction(s, @"Set subrogation", @[[PIFormField choiceWithKey:@"status" title:@"Status" choices:@[@"NONE", @"OPEN", @"RECOVERED", @"CLOSED"]]], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.claims setSubrogationClaimId:claimId status:values[@"status"] context:ctx error:error]);
        }),
        PIFormAction(s, @"Set fraud score", @[[PIFormField integerWithKey:@"score" title:@"Score (0-100)" minimum:0 maximum:100]], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.claims setFraudScoreClaimId:claimId score:[values[@"score"] integerValue] context:ctx error:error]);
        }),
        PIWorkAction(s, @"Fraud review: clear", NO, ^BOOL(PIContext *ctx, NSError **error) {
            return [s.claims decideFraudClaimId:claimId clear:YES context:ctx error:error];
        }),
        PIWorkAction(s, @"Fraud review: deny claim", YES, ^BOOL(PIContext *ctx, NSError **error) {
            return [s.claims decideFraudClaimId:claimId clear:NO context:ctx error:error];
        }),
        PIWorkAction(s, @"Settle claim", NO, ^BOOL(PIContext *ctx, NSError **error) {
            return [s.claims settleClaimId:claimId context:ctx error:error];
        }),
        PIWorkAction(s, @"Close claim", YES, ^BOOL(PIContext *ctx, NSError **error) {
            return [s.claims closeClaimId:claimId context:ctx error:error];
        }),
        PIOpenAction(@"Activity", ^UIViewController *{ return PIClaimActivities(s, claimId); }),
        PIOpenAction(@"Documents", ^UIViewController *{ return PIDocumentsList(s, @"CLAIM", claimId); })];
    return PIDetail(s, @"Claim", ^NSArray *(PIContext *ctx, NSError **error) {
        NSDictionary *claim = [s.claims claimById:claimId context:ctx error:error];
        return claim ? PIRowsFromRecord(claim, spec) : nil;
    }, actions);
}

#pragma mark - Underwriting

/// Decision form for one referral.
static UIViewController *PIReferralDecision(PIServices *s, NSDictionary *referral) {
    int64_t referralId = [referral[@"id"] longLongValue];
    NSString *spec = @"Referral=id;Policy no=policy_no;Policy id=policy_id;Producer=producer_username;Reason=reason;Status=status;Created=created_at";
    return PIStaticDetail(@"Referral", PIRowsFromRecord(referral, spec), @[
        PIFormAction(s, @"Approve", @[PIFld(@"note", @"Note", PIFormFieldText, NO)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.underwriting decideReferralId:referralId approve:YES note:values[@"note"] context:ctx error:error]);
        }),
        PIFormAction(s, @"Decline", @[PIFld(@"note", @"Note", PIFormFieldText, NO)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.underwriting decideReferralId:referralId approve:NO note:values[@"note"] context:ctx error:error]);
        }),
        PIOpenAction(@"Open rating worksheet", ^UIViewController *{ return PIPolicyDetail(s, [referral[@"policy_id"] longLongValue], YES); })]);
}

#pragma mark - Billing

/// Payment method choices (contract value set).
static NSArray *PIPaymentMethods(void) {
    return @[@"CASH", @"CHECK", @"CARD", @"BANK"];
}

/// One-line invoice summary.
static NSDictionary *PIInvoiceRow(NSDictionary *invoice) {
    return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(invoice[@"invoice_no"]), PIText(invoice[@"status"])],
                 [NSString stringWithFormat:@"due %@  amount %@  paid %@", PIText(invoice[@"due_date"]), PIMoneyText(invoice[@"amount_cents"]), PIMoneyText(invoice[@"paid_cents"])]);
}

/// Invoice record screen with the record-payment action.
static UIViewController *PIInvoiceDetail(PIServices *s, NSDictionary *invoice) {
    int64_t invoiceId = [invoice[@"id"] longLongValue];
    NSString *spec = @"Invoice=invoice_no;Policy id=policy_id;Status=status;Amount=$amount_cents;Paid=$paid_cents;Due date=due_date";
    return PIStaticDetail(@"Invoice", PIRowsFromRecord(invoice, spec), @[
        PIFormAction(s, @"Record payment", @[PIFld(@"amount", @"Amount", PIFormFieldMoney, YES),
                                             [PIFormField choiceWithKey:@"method" title:@"Method" choices:PIPaymentMethods()],
                                             PIFld(@"reference", @"Reference", PIFormFieldText, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.billing recordPaymentInvoiceId:invoiceId amountCents:[values[@"amount"] longLongValue] method:values[@"method"] reference:values[@"reference"] context:ctx error:error]);
        })]);
}

/// Refund decision form; refund requests have no list service, so the id from the request is typed.
static UIViewController *PIRefundDecisionForm(PIServices *s) {
    NSArray *fields = @[[PIFormField integerWithKey:@"refund_id" title:@"Refund request id" minimum:1 maximum:LLONG_MAX],
                        [PIFormField choiceWithKey:@"decision" title:@"Decision" choices:@[@"APPROVE", @"REJECT"]]];
    return PIForm(s, @"Decide refund", fields, nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
        return PI_OK([s.billing decideRefundId:[values[@"refund_id"] longLongValue] approve:[values[@"decision"] isEqualToString:@"APPROVE"] context:ctx error:error]);
    });
}

/// Invoices of one policy with balance and refund decision actions.
static UIViewController *PIInvoiceList(PIServices *s, int64_t policyId) {
    PIListViewController *list = PIList(s, [NSString stringWithFormat:@"Invoices, policy %lld", (long long)policyId], nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.billing invoicesForPolicyId:policyId context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) { return PIInvoiceRow(row); });
    list.emptyText = @"This policy has no invoices.";
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIInvoiceDetail(s, row); };
    list.actionTitle = @"Balance";
    list.onAction = ^UIViewController *{
        return PIDetail(s, @"Balance", ^NSArray *(PIContext *ctx, NSError **error) {
            NSDictionary *balance = [s.billing balanceForPolicyId:policyId context:ctx error:error];
            return balance ? PIRowsFromRecord(balance, @"Invoiced=$invoiced_cents;Paid=$paid_cents;Outstanding=$outstanding_cents") : nil;
        }, @[PIOpenAction(@"Decide refund", ^UIViewController *{ return PIRefundDecisionForm(s); })]);
    };
    return list;
}

#pragma mark - Reinsurance and documents

/// Cessions of one policy.
static UIViewController *PICessionList(PIServices *s, int64_t policyId) {
    PIListViewController *list = PIList(s, [NSString stringWithFormat:@"Cessions, policy %lld", (long long)policyId], nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.reinsurance cessionsForPolicyId:policyId context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"treaty_code"]), PIText(row[@"reinsurer"])],
                     [NSString stringWithFormat:@"ceded premium %@  ceded limit %@", PIMoneyText(row[@"ceded_premium_cents"]), PIMoneyText(row[@"ceded_limit_cents"])]);
    });
    list.emptyText = @"This policy has not been ceded.";
    return list;
}

/// Parses "TYPE ID" (for example POLICY 15) typed in a search bar.
static BOOL PIParseOwner(NSString *text, NSString **type, int64_t *ownerId, NSError **error) {
    NSArray *parts = [[text uppercaseString] componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    parts = [parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    if (parts.count == 2 && [@[@"CUSTOMER", @"POLICY", @"CLAIM"] containsObject:parts[0]] && PIParseId(parts[1], ownerId, NULL)) {
        *type = parts[0];
        return YES;
    }
    if (error != NULL) {
        *error = PIMakeError(PIErrorValidation, @"Type an owner such as POLICY 15, CLAIM 3 or CUSTOMER 7.");
    }
    return NO;
}

/// Document viewer: stores nothing, only reads and shows the text content.
static UIViewController *PIDocumentViewer(PIServices *s, NSDictionary *document) {
    int64_t documentId = [document[@"id"] longLongValue];
    return [[PITextResultViewController alloc] initWithTitle:PIText(document[@"original_name"]) loader:^NSString *(NSError **error) {
        PIContext *ctx = PIUIContext(s, error);
        NSData *data = ctx ? [s.documents readDocumentId:documentId context:ctx error:error] : nil;
        return data ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"(binary content cannot be shown)") : nil;
    }];
}

/// Add-document form storing typed text; a nil owner type adds owner fields so the user chooses the owner.
static UIViewController *PIAddDocumentForm(PIServices *s, NSString *ownerType, int64_t ownerId) {
    NSMutableArray *fields = [NSMutableArray array];
    if (ownerType == nil) {
        [fields addObject:[PIFormField choiceWithKey:@"owner_type" title:@"Owner type" choices:@[@"CUSTOMER", @"POLICY", @"CLAIM"]]];
        [fields addObject:[PIFormField integerWithKey:@"owner_id" title:@"Owner id" minimum:1 maximum:LLONG_MAX]];
    }
    [fields addObject:PIFld(@"name", @"File name (for example note.txt)", PIFormFieldText, YES)];
    [fields addObject:PIFld(@"content", @"Text content", PIFormFieldMultiline, YES)];
    return PIForm(s, @"Add document", fields, nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
        NSData *data = [values[@"content"] dataUsingEncoding:NSUTF8StringEncoding];
        NSString *type = ownerType ?: values[@"owner_type"];
        int64_t owner = ownerType ? ownerId : [values[@"owner_id"] longLongValue];
        return PI_OK([s.documents storeDocumentData:data originalName:values[@"name"] ownerType:type ownerId:owner context:ctx error:error] != nil);
    });
}

/// Documents of one owner with an add-text-document form.
static UIViewController *PIDocumentsList(PIServices *s, NSString *ownerType, int64_t ownerId) {
    PIListViewController *list = PIList(s, [NSString stringWithFormat:@"Documents, %@ %lld", ownerType, (long long)ownerId], nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.documents documentsForOwnerType:ownerType ownerId:ownerId context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt(PIText(row[@"original_name"]), [NSString stringWithFormat:@"%@  %@ bytes  %@", PIText(row[@"content_type"]), PIText(row[@"size_bytes"]), PIText(row[@"created_at"])]);
    });
    list.emptyText = @"No documents are stored for this owner.";
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIDocumentViewer(s, row); };
    list.actionTitle = @"Add";
    list.onAction = ^UIViewController *{ return PIAddDocumentForm(s, ownerType, ownerId); };
    return list;
}

/// Report CSV form: date range plus an optional status filter; the CSV opens in the text preview.
static UIViewController *PIReportForm(PIServices *s, NSString *title, BOOL withStatus, BOOL withRange, PIFormResultWork work) {
    NSMutableArray *fields = [NSMutableArray array];
    NSMutableDictionary *initial = [NSMutableDictionary dictionary];
    if (withRange) {
        [fields addObject:PIFld(@"from", @"From date", PIFormFieldDate, YES)];
        [fields addObject:PIFld(@"to", @"To date", PIFormFieldDate, YES)];
        initial[@"from"] = PIDateAddMonths(PIDateTodayString(), -12);
        initial[@"to"] = PIDateTodayString();
    } else {
        [fields addObject:PIFld(@"as_of", @"As of date", PIFormFieldDate, YES)];
        initial[@"as_of"] = PIDateTodayString();
    }
    if (withStatus) {
        [fields addObject:[PIFormField choiceWithKey:@"status" title:@"Status" choices:@[@"ALL", @"QUOTED", @"REFERRED", @"DECLINED", @"ACTIVE", @"CANCELLED", @"EXPIRED", @"RENEWED"]]];
        initial[@"status"] = @"ALL";
    }
    return PITextForm(s, title, fields, initial, work);
}

#pragma mark - Administration helpers

/// Create-user form.
static UIViewController *PICreateUserForm(PIServices *s) {
    NSArray *fields = @[PIFld(@"username", @"Username", PIFormFieldText, YES), PIFld(@"display_name", @"Display name", PIFormFieldText, YES),
                        [PIFormField choiceWithKey:@"role" title:@"Role" choices:[PIPermissions allRoles]], PISecret(@"password", @"Temporary password")];
    return PIForm(s, @"Create user", fields, nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
        return PI_OK([s.auth createUserWithUsername:values[@"username"] displayName:values[@"display_name"] role:values[@"role"] password:values[@"password"] actor:ctx error:error] != nil);
    });
}

/// User record screen with reset password and activate or deactivate; rows reload so the Active flag stays current.
static UIViewController *PIUserDetail(PIServices *s, NSDictionary *user) {
    NSString *username = user[@"username"];
    NSString *spec = @"Username=username;Name=display_name;Role=role;Active=?active";
    return PIDetail(s, @"User", ^NSArray *(PIContext *ctx, NSError **error) {
        NSArray *users = [s.auth listUsersForContext:ctx error:error];
        for (NSDictionary *candidate in users) {
            if ([candidate[@"username"] isEqualToString:username]) {
                return PIRowsFromRecord(candidate, spec);
            }
        }
        return users == nil ? nil : PIRowsFromRecord(user, spec);
    }, @[
        PIFormAction(s, @"Reset password", @[PISecret(@"password", @"New temporary password")], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.auth resetPasswordForUsername:username newPassword:values[@"password"] actor:ctx error:error]);
        }),
        PIWorkAction(s, @"Activate", NO, ^BOOL(PIContext *ctx, NSError **error) { return [s.auth setActive:YES forUsername:username actor:ctx error:error]; }),
        PIWorkAction(s, @"Deactivate", YES, ^BOOL(PIContext *ctx, NSError **error) { return [s.auth setActive:NO forUsername:username actor:ctx error:error]; })]);
}
/// Parses an audit query "type:POLICY actor:name" into its two filters; remaining words are returned as free text.
static NSString *PIParseAuditQuery(NSString *text, NSString **type, NSString **actor) {
    NSMutableArray *free = [NSMutableArray array];
    for (NSString *word in [text componentsSeparatedByString:@" "]) {
        if ([word.lowercaseString hasPrefix:@"type:"]) {
            *type = [[word substringFromIndex:5] uppercaseString];
        } else if ([word.lowercaseString hasPrefix:@"actor:"]) {
            *actor = [word substringFromIndex:6];
        } else if (word.length > 0) {
            [free addObject:word];
        }
    }
    return [free componentsJoinedByString:@" "];
}

/// Task record screen with the complete action.
static UIViewController *PITaskDetail(PIServices *s, NSDictionary *task) {
    int64_t taskId = [task[@"id"] longLongValue];
    NSString *spec = @"Title=title;Assigned to=assigned_to;Due date=due_date;Status=status;Owner type=owner_type;Owner id=owner_id";
    return PIStaticDetail(@"Task", PIRowsFromRecord(task, spec), @[
        PIWorkAction(s, @"Complete task", NO, ^BOOL(PIContext *ctx, NSError **error) { return [s.workflow completeTaskId:taskId context:ctx error:error]; })]);
}

/// Notification screen with the mark-read action.
static UIViewController *PINotificationDetail(PIServices *s, NSDictionary *note) {
    int64_t noteId = [note[@"id"] longLongValue];
    return PIStaticDetail(@"Notification", PIRowsFromRecord(note, @"Message=message;Received=created_at;Read=?read_flag"), @[
        PIWorkAction(s, @"Mark as read", NO, ^BOOL(PIContext *ctx, NSError **error) { return [s.workflow markNotificationRead:noteId context:ctx error:error]; })]);
}

/// Lookup record screen with the activate and deactivate actions.
static UIViewController *PILookupDetail(PIServices *s, NSDictionary *lookup) {
    NSString *category = lookup[@"category"];
    NSString *code = lookup[@"code"];
    PIServiceWork (^toggle)(BOOL) = ^PIServiceWork(BOOL active) {
        return ^BOOL(PIContext *ctx, NSError **error) { return [s.admin setLookupActive:active category:category code:code context:ctx error:error]; };
    };
    return PIDetail(s, @"Lookup value", ^NSArray *(PIContext *ctx, NSError **error) {
        NSArray *rows = [s.admin lookupsForCategory:category context:ctx error:error];
        for (NSDictionary *row in rows) {
            if ([row[@"code"] isEqualToString:code]) {
                return PIRowsFromRecord(row, @"Category=category;Code=code;Label=label;Active=?active");
            }
        }
        return rows == nil ? nil : PIRowsFromRecord(lookup, @"Category=category;Code=code;Label=label;Active=?active");
    }, @[PIWorkAction(s, @"Activate", NO, toggle(YES)), PIWorkAction(s, @"Deactivate", YES, toggle(NO))]);
}

/// Report catalogue row.
static NSDictionary *PIReportEntry(NSString *title, NSString *subtitle, NSString *kind) {
    return @{@"title": title, @"subtitle": subtitle, @"kind": kind};
}

/// Report text: the generated header followed by the CSV body.
static NSString *PIReportText(PIServices *s, NSString *title, PIContext *ctx, NSString *csv) {
    return csv ? [[s.reports generatedHeaderForReportTitle:title actor:ctx.username] stringByAppendingString:csv] : nil;
}

#pragma mark - PIScreens

@implementation PIScreens

+ (UIViewController *)customersScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Customers", @"Customer name or number", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return text.length == 0 ? @[] : [s.customers searchCustomers:text context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"customer_no"]), PIText(row[@"full_name"])],
                     [NSString stringWithFormat:@"%@  %@", PIText(row[@"postal_code"]), PIText(row[@"status"])]);
    });
    list.emptyText = @"Type a name or customer number to search.";
    list.actionTitle = @"New";
    list.onAction = ^UIViewController *{
        return PIForm(s, @"New customer", PICustomerFields(), nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            NSDictionary *customer = [s.customers createCustomer:values context:ctx error:error];
            return customer ? [NSString stringWithFormat:@"Customer %@ was created.", PIText(customer[@"customer_no"])] : nil;
        });
    };
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PICustomerDetail(s, [row[@"id"] longLongValue]); };
    return list;
}

+ (UIViewController *)policiesScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Policies", @"Status such as ACTIVE, or text to filter", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        BOOL known = [@[@"QUOTED", @"REFERRED", @"DECLINED", @"ACTIVE", @"CANCELLED", @"EXPIRED", @"RENEWED"] containsObject:text.uppercaseString];
        return [s.policies searchPoliciesWithStatus:known ? text.uppercaseString : nil context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) { return PIPolicyRow(row); });
    list.clientSideFilter = YES;
    list.actionTitle = @"Quote";
    list.onAction = ^UIViewController *{ return PIQuoteForm(s, 0); };
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIPolicyDetail(s, [row[@"id"] longLongValue], NO); };
    return list;
}

+ (UIViewController *)claimsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Claims", @"Status such as OPEN, or text to filter", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return PISearchClaims(s, ctx, text, error);
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"claim_no"]), PIText(row[@"status"])],
                     [NSString stringWithFormat:@"%@ on %@  reserve %@  assigned %@", PIText(row[@"cause_code"]), PIText(row[@"loss_date"]), PIMoneyText(row[@"reserve_cents"]), PIText(row[@"assigned_to"])]);
    });
    list.clientSideFilter = YES;
    list.actionTitle = @"File claim";
    list.onAction = ^UIViewController *{ return PIFnolForm(s, 0); };
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIClaimDetail(s, [row[@"id"] longLongValue]); };
    return list;
}

+ (UIViewController *)referralsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Referral queue", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.underwriting openReferralsContext:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"Policy %@  (referral %@)", PIText(row[@"policy_no"]), PIText(row[@"id"])],
                     [NSString stringWithFormat:@"%@  producer %@", PIText(row[@"reason"]), PIText(row[@"producer_username"])]);
    });
    list.emptyText = @"No referrals are waiting.";
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIReferralDecision(s, row); };
    return list;
}

+ (UIViewController *)moratoriumsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Moratoriums", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.underwriting moratoriumsContext:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@ to %@", PIText(row[@"territory"]), PIText(row[@"start_date"]), PIText(row[@"end_date"])],
                     [NSString stringWithFormat:@"%@  %@", PIText(row[@"reason"]), [row[@"active"] boolValue] ? @"active" : @"inactive"]);
    });
    list.emptyText = @"No moratoriums are defined.";
    list.actionTitle = @"Add";
    list.onAction = ^UIViewController *{
        NSArray *fields = @[[PIFormField choiceWithKey:@"territory" title:@"Territory" choices:@[@"T1", @"T2", @"T3", @"T4", @"T5"]],
                            PIFld(@"start", @"Start date", PIFormFieldDate, YES), PIFld(@"end", @"End date", PIFormFieldDate, YES), PIFld(@"reason", @"Reason", PIFormFieldText, YES)];
        return PIForm(s, @"Add moratorium", fields, @{@"start": PIDateTodayString()}, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.underwriting addMoratoriumTerritory:values[@"territory"] start:values[@"start"] end:values[@"end"] reason:values[@"reason"] context:ctx error:error] != nil);
        });
    };
    return list;
}

+ (UIViewController *)ratingWorksheetsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Quote worksheets", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        NSArray *quoted = [s.policies searchPoliciesWithStatus:@"QUOTED" context:ctx error:error];
        NSArray *referred = quoted ? [s.policies searchPoliciesWithStatus:@"REFERRED" context:ctx error:error] : nil;
        return referred ? [quoted arrayByAddingObjectsFromArray:referred] : nil;
    }, ^NSDictionary *(NSDictionary *row) { return PIPolicyRow(row); });
    list.emptyText = @"There are no quoted or referred policies.";
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIPolicyDetail(s, [row[@"id"] longLongValue], YES); };
    return list;
}

+ (UIViewController *)billingScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Overdue invoices", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.billing overdueInvoicesAsOf:PIDateTodayString() context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) { return PIInvoiceRow(row); });
    list.emptyText = @"No invoices are overdue.";
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIInvoiceDetail(s, row); };
    return list;
}

+ (UIViewController *)billingByPolicyScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Invoices by policy", @"Policy id, for example 15", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        int64_t policyId = 0;
        return text.length == 0 ? @[] : (PIParseId(text, &policyId, error) ? [s.billing invoicesForPolicyId:policyId context:ctx error:error] : nil);
    }, ^NSDictionary *(NSDictionary *row) { return PIInvoiceRow(row); });
    list.emptyText = @"Type a policy id to see its invoices.";
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIInvoiceDetail(s, row); };
    list.actionTitle = @"Refund";
    list.onAction = ^UIViewController *{ return PIRefundDecisionForm(s); };
    return list;
}

+ (UIViewController *)commissionsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Commissions", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.billing commissionsContext:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"producer"]), PIMoneyText(row[@"amount_cents"])],
                     [NSString stringWithFormat:@"policy %@  rate %@ bps  %@", PIText(row[@"policy_id"]), PIText(row[@"rate_bps"]), PIText(row[@"status"])]);
    });
    list.emptyText = @"No commissions have been earned.";
    return list;
}

+ (UIViewController *)treatiesScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Treaties", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.reinsurance treatiesContext:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"treaty_code"]), PIText(row[@"reinsurer"])],
                     [NSString stringWithFormat:@"share %@ bps  retention %@  year %@", PIText(row[@"share_bps"]), PIMoneyText(row[@"retention_cents"]), PIText(row[@"effective_year"])]);
    });
    list.emptyText = @"No treaties are defined.";
    list.actionTitle = @"Add";
    list.onAction = ^UIViewController *{
        NSArray *fields = @[PIFld(@"code", @"Treaty code (upper case)", PIFormFieldText, YES), PIFld(@"reinsurer", @"Reinsurer", PIFormFieldText, YES),
                            [PIFormField integerWithKey:@"share_bps" title:@"Share (basis points, 1-10000)" minimum:1 maximum:10000],
                            PIFld(@"retention", @"Retention", PIFormFieldMoney, YES),
                            [PIFormField integerWithKey:@"year" title:@"Effective year" minimum:1990 maximum:2100]];
        return PIForm(s, @"Add treaty", fields, nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.reinsurance addTreatyCode:values[@"code"] reinsurer:values[@"reinsurer"] shareBps:[values[@"share_bps"] integerValue] retentionCents:[values[@"retention"] longLongValue] effectiveYear:[values[@"year"] integerValue] context:ctx error:error] != nil);
        });
    };
    list.onSelect = ^UIViewController *(NSDictionary *row) {
        int64_t treatyId = [row[@"id"] longLongValue];
        return PIForm(s, [NSString stringWithFormat:@"Cede to %@", PIText(row[@"treaty_code"])], @[[PIFormField integerWithKey:@"policy_id" title:@"Policy id" minimum:1 maximum:LLONG_MAX]], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.reinsurance cedePolicyId:[values[@"policy_id"] longLongValue] treatyId:treatyId context:ctx error:error]);
        });
    };
    return list;
}

+ (UIViewController *)cessionsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Cessions", @"Policy id, for example 15", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        int64_t policyId = 0;
        return text.length == 0 ? @[] : (PIParseId(text, &policyId, error) ? [s.reinsurance cessionsForPolicyId:policyId context:ctx error:error] : nil);
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"treaty_code"]), PIText(row[@"reinsurer"])],
                     [NSString stringWithFormat:@"policy %@  ceded premium %@  ceded limit %@", PIText(row[@"policy_id"]), PIMoneyText(row[@"ceded_premium_cents"]), PIMoneyText(row[@"ceded_limit_cents"])]);
    });
    list.emptyText = @"Type a policy id to see its cessions.";
    return list;
}

+ (UIViewController *)documentsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Documents", @"Owner such as POLICY 15", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        NSString *type = nil;
        int64_t ownerId = 0;
        return text.length == 0 ? @[] : (PIParseOwner(text, &type, &ownerId, error) ? [s.documents documentsForOwnerType:type ownerId:ownerId context:ctx error:error] : nil);
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt(PIText(row[@"original_name"]), [NSString stringWithFormat:@"%@ %@  %@ bytes  %@", PIText(row[@"owner_type"]), PIText(row[@"owner_id"]), PIText(row[@"size_bytes"]), PIText(row[@"created_at"])]);
    });
    list.emptyText = @"Type an owner such as POLICY 15, CLAIM 3 or CUSTOMER 7.";
    list.actionTitle = @"Add";
    list.onAction = ^UIViewController *{ return PIAddDocumentForm(s, nil, 0); };
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIDocumentViewer(s, row); };
    return list;
}

+ (UIViewController *)renderTemplateScreenWithServices:(PIServices *)s {
    NSArray *placeholders = @[@"customer_name", @"policy_no", @"premium", @"claim_no", @"invoice_no", @"amount"];
    NSMutableArray *fields = [NSMutableArray arrayWithObjects:
        [PIFormField choiceWithKey:@"template" title:@"Template" choices:@[@"QUOTE_LETTER", @"CLAIM_ACK", @"INVOICE_REMINDER"]],
        [PIFormField choiceWithKey:@"owner_type" title:@"Owner type" choices:@[@"CUSTOMER", @"POLICY", @"CLAIM"]],
        [PIFormField integerWithKey:@"owner_id" title:@"Owner id" minimum:1 maximum:LLONG_MAX], nil];
    for (NSString *key in placeholders) {
        [fields addObject:PIFld(key, [NSString stringWithFormat:@"Value for {{%@}}", key], PIFormFieldText, NO)];
    }
    return PITextForm(s, @"Render template", fields, nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
        NSMutableDictionary *merge = [NSMutableDictionary dictionary];
        for (NSString *key in placeholders) {
            merge[key] = values[key];
        }
        return [s.documents renderTemplateCode:values[@"template"] values:merge ownerType:values[@"owner_type"] ownerId:[values[@"owner_id"] longLongValue] context:ctx error:error];
    });
}

+ (UIViewController *)tasksScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"My tasks", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.workflow tasksForUsername:ctx.username openOnly:YES context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt(PIText(row[@"title"]), [NSString stringWithFormat:@"due %@  %@", PIText(row[@"due_date"]), PIText(row[@"status"])]);
    });
    list.emptyText = @"You have no open tasks.";
    list.actionTitle = @"Add";
    list.onAction = ^UIViewController *{
        NSArray *fields = @[PIFld(@"title", @"Title", PIFormFieldText, YES), PIFld(@"assignee", @"Assign to (username)", PIFormFieldText, YES), PIFld(@"due", @"Due date", PIFormFieldDate, YES)];
        return PIForm(s, @"Add task", fields, @{@"assignee": s.context.username ?: @"", @"due": PIDateAddDays(PIDateTodayString(), 7)}, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            NSInteger taskId = [s.workflow addTaskTitle:values[@"title"] assignedTo:values[@"assignee"] dueDate:values[@"due"] ownerType:nil ownerId:0 context:ctx error:error];
            return taskId > 0 ? @"Task added." : nil;
        });
    };
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PITaskDetail(s, row); };
    return list;
}

+ (UIViewController *)notificationsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Notifications", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.workflow notificationsForUsername:ctx.username context:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@%@", [row[@"read_flag"] boolValue] ? @"" : @"(new) ", PIText(row[@"message"])], PIText(row[@"created_at"]));
    });
    list.emptyText = @"You have no notifications.";
    list.actionTitle = @"Send";
    list.onAction = ^UIViewController *{
        return PIForm(s, @"Send notification", @[PIFld(@"user", @"Username", PIFormFieldText, YES), PIFld(@"message", @"Message", PIFormFieldMultiline, YES)], nil, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            return PI_OK([s.workflow notifyUsername:values[@"user"] message:values[@"message"] context:ctx error:error]);
        });
    };
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PINotificationDetail(s, row); };
    return list;
}

+ (UIViewController *)reportsScreenWithServices:(PIServices *)s {
    NSArray *catalogue = @[PIReportEntry(@"Policy report", @"Policies whose term starts in a date range", @"policy"),
                           PIReportEntry(@"Claims report", @"Claims reported in a date range", @"claims"),
                           PIReportEntry(@"Billing report", @"Invoices as of a date", @"billing")];
    PIListViewController *list = PIList(s, @"Reports", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return catalogue;
    }, ^NSDictionary *(NSDictionary *row) { return PIFmt(row[@"title"], row[@"subtitle"]); });
    list.onSelect = ^UIViewController *(NSDictionary *row) {
        NSString *kind = row[@"kind"];
        NSString *title = row[@"title"];
        return PIReportForm(s, title, [kind isEqualToString:@"policy"], ![kind isEqualToString:@"billing"], ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
            NSString *csv = nil;
            if ([kind isEqualToString:@"policy"]) {
                NSString *status = [values[@"status"] isEqualToString:@"ALL"] ? nil : values[@"status"];
                csv = [s.reports policyReportCSVWithStatus:status fromDate:values[@"from"] toDate:values[@"to"] context:ctx error:error];
            } else if ([kind isEqualToString:@"claims"]) {
                csv = [s.reports claimsReportCSVFromDate:values[@"from"] toDate:values[@"to"] context:ctx error:error];
            } else {
                csv = [s.reports billingReportCSVAsOf:values[@"as_of"] context:ctx error:error];
            }
            return PIReportText(s, title, ctx, csv);
        });
    };
    return list;
}

+ (UIViewController *)usersScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Users", @"Filter by name or role", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.auth listUsersForContext:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  (%@)", PIText(row[@"username"]), PIText(row[@"role"])], [NSString stringWithFormat:@"%@  %@", PIText(row[@"display_name"]), [row[@"active"] boolValue] ? @"active" : @"inactive"]);
    });
    list.clientSideFilter = YES;
    list.actionTitle = @"New user";
    list.onAction = ^UIViewController *{ return PICreateUserForm(s); };
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PIUserDetail(s, row); };
    return list;
}

+ (UIViewController *)lookupsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Lookup values", @"Filter by code or label", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        NSMutableArray *all = [NSMutableArray array];
        for (NSString *category in @[@"CAUSE", @"PAYMENT_METHOD", @"CONSTRUCTION"]) {
            NSArray *rows = [s.admin lookupsForCategory:category context:ctx error:error];
            if (rows == nil) {
                return nil;
            }
            [all addObjectsFromArray:rows];
        }
        return all;
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@: %@", PIText(row[@"category"]), PIText(row[@"code"])], [NSString stringWithFormat:@"%@  %@", PIText(row[@"label"]), [row[@"active"] boolValue] ? @"active" : @"inactive"]);
    });
    list.clientSideFilter = YES;
    list.onSelect = ^UIViewController *(NSDictionary *row) { return PILookupDetail(s, row); };
    return list;
}

+ (UIViewController *)auditScreenWithServices:(PIServices *)s {
    PIListFormatter format = ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@  %@", PIText(row[@"occurred_at"]), PIText(row[@"action"]), PIText(row[@"outcome"])],
                     [NSString stringWithFormat:@"%@ %@  by %@  %@", PIText(row[@"entity_type"]), PIText(row[@"entity_id"]), PIText(row[@"actor"]), PIText(row[@"detail"])]);
    };
    PIListViewController *list = PIList(s, @"Audit log", @"type:POLICY actor:name text", ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        NSString *type = nil;
        NSString *actor = nil;
        NSString *free = PIParseAuditQuery(text, &type, &actor);
        NSArray *rows = [s.audit searchAuditForContext:ctx entityType:type actor:actor limit:200 error:error];
        return rows ? [PIListViewController filterRecords:rows query:free formatter:format] : nil;
    }, format);
    list.emptyText = @"No audit entries match.";
    return list;
}

+ (UIViewController *)systemInfoScreenWithServices:(PIServices *)s {
    return PIDetail(s, @"System information", ^NSArray *(PIContext *ctx, NSError **error) {
        NSDictionary *info = [s.admin systemInfoContext:ctx error:error];
        if (info == nil) {
            return nil;
        }
        NSMutableArray *rows = [NSMutableArray arrayWithArray:PIRowsFromRecord(info, @"Schema version=schema_version;Database file=database_file")];
        NSDictionary *counts = info[@"row_counts"];
        for (NSString *table in [counts.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            [rows addObject:@[[NSString stringWithFormat:@"Rows in %@", table], PIText(counts[table])]];
        }
        return rows;
    }, @[]);
}

+ (UIViewController *)jobRunsScreenWithServices:(PIServices *)s {
    PIListViewController *list = PIList(s, @"Job runs", nil, ^NSArray *(PIContext *ctx, NSString *text, NSError **error) {
        return [s.admin jobRunsContext:ctx error:error];
    }, ^NSDictionary *(NSDictionary *row) {
        return PIFmt([NSString stringWithFormat:@"%@  %@", PIText(row[@"job_name"]), PIText(row[@"status"])],
                     [NSString stringWithFormat:@"%@  processed %@  %@  by %@", PIText(row[@"started_at"]), PIText(row[@"processed_count"]), PIText(row[@"message"]), PIText(row[@"triggered_by"])]);
    });
    list.emptyText = @"No jobs have run yet.";
    return list;
}

+ (UIViewController *)runJobScreenWithServices:(PIServices *)s {
    NSArray *fields = @[[PIFormField choiceWithKey:@"job" title:@"Job" choices:[s.jobs jobNames]], PIFld(@"as_of", @"As of date", PIFormFieldDate, YES)];
    return PITextForm(s, @"Run job", fields, @{@"as_of": PIDateTodayString()}, ^NSString *(PIContext *ctx, NSDictionary *values, NSError **error) {
        NSDictionary *result = [s.jobs runJobNamed:values[@"job"] asOf:values[@"as_of"] context:ctx error:error];
        return result ? [NSString stringWithFormat:@"Job: %@\nAs of: %@\nStatus: %@\nProcessed: %@\n%@", values[@"job"], PIText(result[@"as_of"]), PIText(result[@"status"]), PIText(result[@"processed_count"]), PIText(result[@"message"])] : nil;
    });
}

@end
