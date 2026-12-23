#import <UIKit/UIKit.h>

/// Input kinds for PIFormField.
typedef NS_ENUM(NSInteger, PIFormFieldKind) {
    PIFormFieldText = 0,   ///< single-line text (trimmed; secure fields are not trimmed)
    PIFormFieldMoney,      ///< decimal amount, returned as NSNumber cents
    PIFormFieldDate,       ///< YYYY-MM-DD business date
    PIFormFieldChoice,     ///< one value from `choices`
    PIFormFieldMultiline,  ///< multi-line text
    PIFormFieldInteger     ///< whole number within [minimum, maximum], returned as NSNumber
};

/// Work run on the service queue with the typed values; returns NO and sets error on failure.
typedef BOOL (^PIFormCompletion)(NSDictionary *values, NSError **error);

/// Descriptor for one form input.
@interface PIFormField : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) PIFormFieldKind kind;
@property (nonatomic, assign) BOOL required;
@property (nonatomic, assign) BOOL secure;
@property (nonatomic, copy) NSArray<NSString *> *choices;
@property (nonatomic, assign) long long minimum;   ///< integer kind only; default 0
@property (nonatomic, assign) long long maximum;   ///< integer kind only; default LLONG_MAX
/// Creates a field descriptor.
+ (instancetype)fieldWithKey:(NSString *)key title:(NSString *)title kind:(PIFormFieldKind)kind required:(BOOL)required;
/// Creates a required choice field.
+ (instancetype)choiceWithKey:(NSString *)key title:(NSString *)title choices:(NSArray<NSString *> *)choices;
/// Creates a required integer field limited to [minimum, maximum].
+ (instancetype)integerWithKey:(NSString *)key title:(NSString *)title minimum:(long long)minimum maximum:(long long)maximum;
@end

/// Generic data-entry form: validates typed input, then runs a completion block off the main thread.
@interface PIFormViewController : UIViewController
/// Shows a Cancel button when YES.
@property (nonatomic, assign) BOOL cancellable;
/// Pre-fills values: NSString for text kinds, NSNumber cents for money fields.
@property (nonatomic, copy) NSDictionary *initialValues;
/// Called on the main queue after the user cancels and the form is closed.
@property (nonatomic, copy) void (^onCancel)(void);
/// Called on the main queue after a successful submit and the form is closed.
@property (nonatomic, copy) void (^onFinish)(void);
/// Designated initializer; fields are shown in order and the completion runs on the service queue.
- (instancetype)initWithFields:(NSArray<PIFormField *> *)fields submitTitle:(NSString *)submitTitle completion:(PIFormCompletion)completion;
/// Validates raw text values keyed by field key; returns typed values or nil with a validation error.
- (NSDictionary *)validatedValuesFromRawValues:(NSDictionary *)raw error:(NSError **)error;
/// Presents the form modally inside its own navigation controller.
- (void)presentFrom:(UIViewController *)host;
@end
