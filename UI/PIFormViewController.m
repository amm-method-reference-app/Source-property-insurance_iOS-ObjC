#import "PIFormViewController.h"
#import "PIAlert.h"
#import "../Core/PIError.h"
#import "../Core/PIMoney.h"
#import "../Core/PIDates.h"
#import <limits.h>

@implementation PIFormField

+ (instancetype)fieldWithKey:(NSString *)key title:(NSString *)title kind:(PIFormFieldKind)kind required:(BOOL)required {
    PIFormField *field = [[PIFormField alloc] init];
    field.key = key;
    field.title = title;
    field.kind = kind;
    field.required = required;
    field.minimum = 0;
    field.maximum = LLONG_MAX;
    return field;
}

+ (instancetype)choiceWithKey:(NSString *)key title:(NSString *)title choices:(NSArray<NSString *> *)choices {
    PIFormField *field = [self fieldWithKey:key title:title kind:PIFormFieldChoice required:YES];
    field.choices = choices;
    return field;
}

+ (instancetype)integerWithKey:(NSString *)key title:(NSString *)title minimum:(long long)minimum maximum:(long long)maximum {
    PIFormField *field = [self fieldWithKey:key title:title kind:PIFormFieldInteger required:YES];
    field.minimum = minimum;
    field.maximum = maximum;
    return field;
}

@end

@interface PIFormViewController () <UITextFieldDelegate>
@property (nonatomic, copy) NSArray<PIFormField *> *fields;
@property (nonatomic, copy) NSString *submitTitle;
@property (nonatomic, copy) PIFormCompletion completion;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) UIButton *submitButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIView *> *inputs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *choiceValues;
@end

@implementation PIFormViewController

- (instancetype)initWithFields:(NSArray<PIFormField *> *)fields submitTitle:(NSString *)submitTitle completion:(PIFormCompletion)completion {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _fields = [fields copy];
        _submitTitle = [submitTitle copy] ?: @"Submit";
        _completion = [completion copy];
        _inputs = [NSMutableDictionary dictionary];
        _choiceValues = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor groupTableViewBackgroundColor];
    [PIAlert decorateNavigationItem:self.navigationItem];
    if (self.cancellable) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                                                               target:self action:@selector(cancelTapped)];
    }

    self.scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:self.scrollView];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 6.0;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    // The content view fixes the scrollable width (= scroll view width) so the centred stack is unambiguous.
    UIView *content = [[UIView alloc] init];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:content];
    [content addSubview:self.stack];
    // Stack is at most 560pt wide so a 1024pt iPad layout stays readable.
    NSLayoutConstraint *fill = [self.stack.widthAnchor constraintEqualToAnchor:content.widthAnchor constant:-32.0];
    fill.priority = 750;
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:self.scrollView.widthAnchor],
        [self.stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:16.0],
        [self.stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16.0],
        [self.stack.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [self.stack.widthAnchor constraintLessThanOrEqualToConstant:560.0],
        fill,
    ]];

    for (PIFormField *field in self.fields) {
        [self addRowForField:field];
    }
    [self addSubmitRow];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(keyboardChanged:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [center addObserver:self selector:@selector(keyboardHidden:) name:UIKeyboardWillHideNotification object:nil];
}

/// Builds the caption plus input control for one descriptor.
- (void)addRowForField:(PIFormField *)field {
    UILabel *caption = [[UILabel alloc] init];
    caption.numberOfLines = 0;
    caption.text = field.required ? [field.title stringByAppendingString:@" *"] : field.title;
    [PIAlert applyDynamicTypeToView:caption textStyle:UIFontTextStyleCaption1];
    [self.stack addArrangedSubview:caption];

    id initial = self.initialValues[field.key];
    NSString *initialText = [self displayTextForInitialValue:initial kind:field.kind];
    UIView *input = nil;
    if (field.kind == PIFormFieldMultiline) {
        UITextView *view = [[UITextView alloc] init];
        view.layer.borderWidth = 0.5;
        view.layer.borderColor = [UIColor lightGrayColor].CGColor;
        view.layer.cornerRadius = 6.0;
        view.text = initialText;
        [PIAlert applyDynamicTypeToView:view textStyle:UIFontTextStyleBody];
        [view.heightAnchor constraintGreaterThanOrEqualToConstant:100.0].active = YES;
        input = view;
    } else if (field.kind == PIFormFieldChoice) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        button.backgroundColor = [UIColor whiteColor];
        button.layer.cornerRadius = 6.0;
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 8, 0, 8);
        button.accessibilityIdentifier = field.key;
        [PIAlert applyDynamicTypeToView:button textStyle:UIFontTextStyleBody];
        [button addTarget:self action:@selector(choiceTapped:) forControlEvents:UIControlEventTouchUpInside];
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        if (initialText.length > 0) {
            self.choiceValues[field.key] = initialText;
        }
        [self refreshChoiceButton:button field:field];
        input = button;
    } else {
        UITextField *view = [[UITextField alloc] init];
        view.borderStyle = UITextBorderStyleRoundedRect;
        view.delegate = self;
        view.text = initialText;
        view.secureTextEntry = field.secure;
        view.autocorrectionType = UITextAutocorrectionTypeNo;
        if (field.kind == PIFormFieldMoney) {
            view.keyboardType = UIKeyboardTypeDecimalPad;
            view.placeholder = @"0.00";
        } else if (field.kind == PIFormFieldDate) {
            view.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
            view.placeholder = @"YYYY-MM-DD";
        } else if (field.kind == PIFormFieldInteger) {
            view.keyboardType = UIKeyboardTypeNumberPad;
        }
        [PIAlert applyDynamicTypeToView:view textStyle:UIFontTextStyleBody];
        [view.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        input = view;
    }
    self.inputs[field.key] = input;
    [self.stack addArrangedSubview:input];
}

/// Converts a pre-fill value into field text; money cents become a plain decimal string.
- (NSString *)displayTextForInitialValue:(id)value kind:(PIFormFieldKind)kind {
    if ([value isKindOfClass:[NSNumber class]]) {
        if (kind == PIFormFieldMoney) {
            long long cents = [value longLongValue];
            return [NSString stringWithFormat:@"%lld.%02lld", cents / 100, cents % 100];
        }
        return [value stringValue];
    }
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

/// Adds the submit button and spinner at the bottom of the form.
- (void)addSubmitRow {
    self.submitButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.submitButton setTitle:self.submitTitle forState:UIControlStateNormal];
    [self.submitButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [self.submitButton setTitleColor:[UIColor lightGrayColor] forState:UIControlStateDisabled];
    self.submitButton.backgroundColor = self.view.tintColor;
    self.submitButton.layer.cornerRadius = 8.0;
    [PIAlert applyDynamicTypeToView:self.submitButton textStyle:UIFontTextStyleHeadline];
    [self.submitButton addTarget:self action:@selector(submitTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.submitButton.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    [self.stack addArrangedSubview:self.submitButton];
    self.stack.spacing = 8.0;

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleGray];
    self.spinner.hidesWhenStopped = YES;
    [self.stack addArrangedSubview:self.spinner];
}

/// Updates a choice button's title from the stored selection.
- (void)refreshChoiceButton:(UIButton *)button field:(PIFormField *)field {
    NSString *value = self.choiceValues[field.key];
    [button setTitle:(value.length > 0 ? value : @"Select...") forState:UIControlStateNormal];
}

- (PIFormField *)fieldForKey:(NSString *)key {
    for (PIFormField *field in self.fields) {
        if ([field.key isEqualToString:key]) {
            return field;
        }
    }
    return nil;
}

/// Shows an action sheet (popover on iPad) listing the field's choices.
- (void)choiceTapped:(UIButton *)button {
    PIFormField *field = [self fieldForKey:button.accessibilityIdentifier];
    if (field == nil) {
        return;
    }
    [self.view endEditing:YES];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:field.title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *choice in field.choices) {
        [sheet addAction:[UIAlertAction actionWithTitle:choice style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            self.choiceValues[field.key] = choice;
            [self refreshChoiceButton:button field:field];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = button;
    sheet.popoverPresentationController.sourceRect = button.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

#pragma mark - Validation

- (NSDictionary *)validatedValuesFromRawValues:(NSDictionary *)raw error:(NSError **)error {
    NSMutableDictionary *typed = [NSMutableDictionary dictionary];
    for (PIFormField *field in self.fields) {
        id rawValue = raw[field.key];
        NSString *text = [rawValue isKindOfClass:[NSString class]] ? rawValue : @"";
        if (!field.secure) {
            text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
        NSString *problem = nil;
        if (text.length == 0) {
            if (field.required) {
                problem = [NSString stringWithFormat:@"%@ is required.", field.title];
            }
        } else if (field.kind == PIFormFieldMoney) {
            BOOL ok = NO;
            int64_t cents = PIMoneyParseString(text, &ok);
            if (ok) {
                typed[field.key] = @(cents);
            } else {
                problem = [NSString stringWithFormat:@"%@ must be an amount such as 1234.50.", field.title];
            }
        } else if (field.kind == PIFormFieldDate) {
            if (PIDateIsValid(text)) {
                typed[field.key] = text;
            } else {
                problem = [NSString stringWithFormat:@"%@ must be a valid date (YYYY-MM-DD).", field.title];
            }
        } else if (field.kind == PIFormFieldChoice) {
            if ([field.choices containsObject:text]) {
                typed[field.key] = text;
            } else {
                problem = [NSString stringWithFormat:@"%@ must be one of the listed choices.", field.title];
            }
        } else if (field.kind == PIFormFieldInteger) {
            NSScanner *scanner = [NSScanner scannerWithString:text];
            long long number = 0;
            if ([scanner scanLongLong:&number] && scanner.isAtEnd && number >= field.minimum && number <= field.maximum) {
                typed[field.key] = @(number);
            } else {
                problem = [NSString stringWithFormat:@"%@ must be a whole number between %lld and %lld.",
                           field.title, field.minimum, field.maximum];
            }
        } else {
            typed[field.key] = text;
        }
        if (problem != nil) {
            if (error) {
                *error = PIMakeError(PIErrorValidation, problem);
            }
            return nil;
        }
    }
    return [typed copy];
}

/// Reads the current text of every input control into a raw dictionary.
- (NSDictionary *)currentRawValues {
    NSMutableDictionary *raw = [NSMutableDictionary dictionary];
    for (PIFormField *field in self.fields) {
        UIView *input = self.inputs[field.key];
        NSString *text = @"";
        if ([input isKindOfClass:[UITextField class]]) {
            text = ((UITextField *)input).text ?: @"";
        } else if ([input isKindOfClass:[UITextView class]]) {
            text = ((UITextView *)input).text ?: @"";
        } else if (field.kind == PIFormFieldChoice) {
            text = self.choiceValues[field.key] ?: @"";
        }
        raw[field.key] = text;
    }
    return raw;
}

#pragma mark - Actions

/// Validates on the main queue, then runs the completion block on the service queue.
- (void)submitTapped {
    [self.view endEditing:YES];
    NSError *error = nil;
    NSDictionary *values = [self validatedValuesFromRawValues:[self currentRawValues] error:&error];
    if (values == nil) {
        [PIAlert showError:error from:self];
        return;
    }
    [self setWorking:YES];
    PIFormCompletion work = self.completion;
    dispatch_async([PIAlert serviceQueue], ^{
        NSError *workError = nil;
        BOOL ok = work ? work(values, &workError) : YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setWorking:NO];
            if (!ok) {
                [PIAlert showError:[PIAlert errorOrFallback:workError] from:self];
                return;
            }
            [self closeWithCompletion:self.onFinish];
        });
    });
}

- (void)cancelTapped {
    [self closeWithCompletion:self.onCancel];
}

/// Disables the controls while work runs so a double tap cannot submit twice.
- (void)setWorking:(BOOL)working {
    self.submitButton.enabled = !working;
    self.submitButton.alpha = working ? 0.5 : 1.0;
    self.navigationItem.leftBarButtonItem.enabled = !working;
    if (working) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
}

/// Dismisses a modal form or pops a pushed form, then runs the block.
- (void)closeWithCompletion:(void (^)(void))block {
    UINavigationController *nav = self.navigationController;
    if (nav != nil && nav.viewControllers.firstObject != self) {
        [nav popViewControllerAnimated:YES];
        // Run the block after the pop animation so a follow-up alert is not presented mid-transition.
        id<UIViewControllerTransitionCoordinator> coordinator = nav.transitionCoordinator;
        if (coordinator != nil && block) {
            [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                block();
            }];
        } else if (block) {
            block();
        }
        return;
    }
    UIViewController *presenter = nav.presentingViewController ?: self.presentingViewController;
    [presenter dismissViewControllerAnimated:YES completion:^{
        if (block) {
            block();
        }
    }];
}

- (void)presentFrom:(UIViewController *)host {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:self];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [host presentViewController:nav animated:YES completion:nil];
}

#pragma mark - Keyboard

/// Insets the scroll view so the focused field stays above the keyboard.
- (void)keyboardChanged:(NSNotification *)note {
    CGRect frame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect local = [self.view convertRect:frame fromView:nil];
    CGFloat overlap = MAX(0.0, CGRectGetMaxY(self.view.bounds) - CGRectGetMinY(local));
    self.scrollView.contentInset = UIEdgeInsetsMake(self.scrollView.contentInset.top, 0, overlap, 0);
    self.scrollView.scrollIndicatorInsets = self.scrollView.contentInset;
}

- (void)keyboardHidden:(NSNotification *)note {
    self.scrollView.contentInset = UIEdgeInsetsMake(self.scrollView.contentInset.top, 0, 0, 0);
    self.scrollView.scrollIndicatorInsets = self.scrollView.contentInset;
}

@end
