#import "PIAlert.h"
#import "../App/PIServices.h"
#import "../Core/PIContext.h"
#import "../Core/PIError.h"

@implementation PIAlert

+ (UIViewController *)frontmostControllerFrom:(UIViewController *)host {
    UIViewController *top = host ?: [UIApplication sharedApplication].keyWindow.rootViewController;
    while (top.presentedViewController != nil) {
        top = top.presentedViewController;
    }
    return top;
}

+ (NSString *)safeMessageForError:(NSError *)error {
    NSString *text = error.localizedDescription;
    if (error != nil && [error.domain isEqualToString:PIErrorDomain] && text.length > 0) {
        return text;
    }
    return @"The operation could not be completed. Please try again.";
}

+ (void)showError:(NSError *)error from:(UIViewController *)host {
    [self showTitle:@"Error" message:[self safeMessageForError:error] from:host completion:nil];
}

+ (void)showTitle:(NSString *)title message:(NSString *)message from:(UIViewController *)host {
    [self showTitle:title message:message from:host completion:nil];
}

+ (void)showTitle:(NSString *)title message:(NSString *)message from:(UIViewController *)host completion:(void (^)(void))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [PIAlert showTitle:title message:message from:host completion:completion];
        });
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        if (completion) {
            completion();
        }
    }]];
    [[self frontmostControllerFrom:host] presentViewController:alert animated:YES completion:nil];
}

+ (void)confirmTitle:(NSString *)title message:(NSString *)message confirmTitle:(NSString *)confirmTitle destructive:(BOOL)destructive from:(UIViewController *)host handler:(void (^)(void))handler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    UIAlertActionStyle style = destructive ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault;
    [alert addAction:[UIAlertAction actionWithTitle:confirmTitle style:style handler:^(UIAlertAction *action) {
        if (handler) {
            handler();
        }
    }]];
    [[self frontmostControllerFrom:host] presentViewController:alert animated:YES completion:nil];
}

+ (void)applyDynamicTypeToView:(UIView *)view textStyle:(NSString *)textStyle {
    UIFont *font = [UIFont preferredFontForTextStyle:textStyle];
    UIView *target = view;
    if ([view isKindOfClass:[UIButton class]]) {
        target = ((UIButton *)view).titleLabel;
        ((UIButton *)view).titleLabel.font = font;
    } else if ([view isKindOfClass:[UILabel class]]) {
        ((UILabel *)view).font = font;
    } else if ([view isKindOfClass:[UITextField class]]) {
        ((UITextField *)view).font = font;
    } else if ([view isKindOfClass:[UITextView class]]) {
        ((UITextView *)view).font = font;
    }
    // adjustsFontForContentSizeCategory exists from iOS 10 only; the deployment target is iOS 9.
    if ([target respondsToSelector:@selector(setAdjustsFontForContentSizeCategory:)]) {
        [target setValue:@YES forKey:@"adjustsFontForContentSizeCategory"];
    }
}

+ (void)decorateNavigationItem:(UINavigationItem *)item {
    PIContext *context = [PIServices sharedServices].context;
    if (context == nil) {
        item.prompt = nil;
        return;
    }
    item.prompt = [NSString stringWithFormat:@"Signed in: %@ (%@)", context.username, context.role];
}

+ (dispatch_queue_t)serviceQueue {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.example.pi.services", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

+ (NSError *)errorOrFallback:(NSError *)error {
    return error ?: PIMakeError(PIErrorInternal, @"The operation could not be completed.");
}

@end
