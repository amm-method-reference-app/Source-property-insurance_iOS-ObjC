#import "PILoginViewController.h"
#import "../App/PIServices.h"
#import "../Core/PIContext.h"
#import "../Security/PIAuthService.h"
#import "../Core/PIDatabase.h"
#import "../Core/PIError.h"
#import "PIAlert.h"
#import "PIFormViewController.h"
#import "PIMenuViewController.h"

@interface PILoginViewController () <UITextFieldDelegate>
@property (nonatomic, strong) PIServices *services;
@property (nonatomic, strong) UITextField *usernameField;
@property (nonatomic, strong) UITextField *passwordField;
@property (nonatomic, strong) UIButton *signInButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *messageLabel;
@end

@implementation PILoginViewController

- (instancetype)initWithServices:(PIServices *)services {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _services = services;
        self.title = @"Sign In";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor groupTableViewBackgroundColor];

    UILabel *heading = [[UILabel alloc] init];
    heading.text = @"Property Insurance";
    heading.textAlignment = NSTextAlignmentCenter;
    [PIAlert applyDynamicTypeToView:heading textStyle:UIFontTextStyleTitle1];

    self.usernameField = [self makeFieldWithPlaceholder:@"Username" secure:NO];
    self.usernameField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.usernameField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.usernameField.returnKeyType = UIReturnKeyNext;

    self.passwordField = [self makeFieldWithPlaceholder:@"Password" secure:YES];
    self.passwordField.returnKeyType = UIReturnKeyGo;

    self.signInButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.signInButton setTitle:@"Sign In" forState:UIControlStateNormal];
    [PIAlert applyDynamicTypeToView:self.signInButton textStyle:UIFontTextStyleHeadline];
    self.signInButton.backgroundColor = self.view.tintColor;
    self.signInButton.tintColor = [UIColor whiteColor];
    self.signInButton.layer.cornerRadius = 8.0;
    self.signInButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.signInButton addTarget:self action:@selector(signInTapped:) forControlEvents:UIControlEventTouchUpInside];
    [self.signInButton.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleGray];
    self.spinner.hidesWhenStopped = YES;

    self.messageLabel = [[UILabel alloc] init];
    self.messageLabel.numberOfLines = 0;
    self.messageLabel.textAlignment = NSTextAlignmentCenter;
    self.messageLabel.textColor = [UIColor redColor];
    [PIAlert applyDynamicTypeToView:self.messageLabel textStyle:UIFontTextStyleFootnote];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[heading, self.usernameField, self.passwordField,
                                                                         self.signInButton, self.spinner, self.messageLabel]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    // Width is capped at 420pt for iPad, but never wider than the margins; no conflicting required constraints.
    UILayoutGuide *margins = self.view.layoutMarginsGuide;
    NSLayoutConstraint *fillWidth = [stack.widthAnchor constraintEqualToAnchor:margins.widthAnchor];
    fillWidth.priority = 750;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [stack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:margins.leadingAnchor],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:margins.trailingAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:420.0],
        fillWidth,
    ]];
}

/// Creates a 44pt-high text field suitable for the login stack.
- (UITextField *)makeFieldWithPlaceholder:(NSString *)placeholder secure:(BOOL)secure {
    UITextField *field = [[UITextField alloc] init];
    field.placeholder = placeholder;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.secureTextEntry = secure;
    field.delegate = self;
    [PIAlert applyDynamicTypeToView:field textStyle:UIFontTextStyleBody];
    [field.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    return field;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.usernameField) {
        [self.passwordField becomeFirstResponder];
    } else {
        [textField resignFirstResponder];
        [self signInTapped:nil];
    }
    return YES;
}

/// Starts the sign-in; the button stays disabled until the background work finishes.
- (void)signInTapped:(id)sender {
    NSString *username = [self.usernameField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *password = self.passwordField.text ?: @"";
    if (username.length == 0 || password.length == 0) {
        self.messageLabel.text = @"Enter your username and password.";
        return;
    }
    [self setWorking:YES];
    PIServices *services = self.services;
    dispatch_async([PIAlert serviceQueue], ^{
        NSError *error = nil;
        PIContext *ctx = [services.auth loginWithUsername:username password:password error:&error];
        BOOL mustChange = NO;
        if (ctx != nil) {
            mustChange = [self mustChangePasswordForUsername:username services:services];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setWorking:NO];
            if (ctx == nil) {
                self.messageLabel.text = [PIAlert safeMessageForError:error];
                self.passwordField.text = @"";
                return;
            }
            self.messageLabel.text = nil;
            self.passwordField.text = @"";
            services.context = ctx;
            services.sessionToken = ctx.sessionToken;
            if (mustChange) {
                [self presentPasswordChangeForContext:ctx];
            } else {
                [self showMenu];
            }
        });
    });
}

/// Reads the must_change_password flag for the user (flag only; the service enforces policy).
- (BOOL)mustChangePasswordForUsername:(NSString *)username services:(PIServices *)services {
    NSError *error = nil;
    NSArray *rows = [services.database query:@"SELECT must_change_password AS flag FROM users WHERE username = ?"
                                      params:@[username] error:&error];
    NSNumber *flag = [rows.firstObject objectForKey:@"flag"];
    return [flag isKindOfClass:[NSNumber class]] && flag.boolValue;
}

/// Shows or hides the busy indicator and enables or disables input.
- (void)setWorking:(BOOL)working {
    self.signInButton.enabled = !working;
    self.usernameField.enabled = !working;
    self.passwordField.enabled = !working;
    if (working) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
}

/// Presents the mandatory password change form; cancelling signs the user out again.
- (void)presentPasswordChangeForContext:(PIContext *)ctx {
    PIFormField *oldField = [PIFormField fieldWithKey:@"old" title:@"Current password" kind:PIFormFieldText required:YES];
    oldField.secure = YES;
    PIFormField *newField = [PIFormField fieldWithKey:@"new" title:@"New password (12+ characters, letter and digit)" kind:PIFormFieldText required:YES];
    newField.secure = YES;
    PIFormField *confirmField = [PIFormField fieldWithKey:@"confirm" title:@"Confirm new password" kind:PIFormFieldText required:YES];
    confirmField.secure = YES;
    PIServices *services = self.services;

    PIFormCompletion work = ^BOOL(NSDictionary *values, NSError **error) {
        NSString *newPassword = values[@"new"];
        if (![newPassword isEqualToString:values[@"confirm"]]) {
            if (error) {
                *error = PIMakeError(PIErrorValidation, @"The new passwords do not match.");
            }
            return NO;
        }
        return [services.auth changePasswordForContext:ctx oldPassword:values[@"old"] newPassword:newPassword error:error];
    };
    PIFormViewController *form = [[PIFormViewController alloc] initWithFields:@[oldField, newField, confirmField]
                                                                  submitTitle:@"Change Password"
                                                                   completion:work];
    form.title = @"Change Password";
    form.cancellable = YES;
    // The form dismisses itself before either callback runs; cancelling ends the session.
    form.onCancel = ^{
        [services signOut];
        self.passwordField.text = @"";
    };
    form.onFinish = ^{
        [self showMenu];
    };
    [form presentFrom:self];
}

/// Replaces the window root with the menu inside a navigation controller.
- (void)showMenu {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    PIMenuViewController *menu = [[PIMenuViewController alloc] initWithServices:self.services];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:menu];
    window.rootViewController = nav;
}

@end
