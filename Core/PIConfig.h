#import <Foundation/Foundation.h>

/// Non-secret application configuration with safe defaults.
@interface PIConfig : NSObject
/// Failed sign-in attempts before the account is locked (default 5).
@property (nonatomic, readonly) NSInteger lockoutThreshold;
/// Minutes an account stays locked after reaching the threshold (default 15).
@property (nonatomic, readonly) NSInteger lockoutMinutes;
/// Minutes a session stays valid without logout (default 30).
@property (nonatomic, readonly) NSInteger sessionMinutes;
/// PBKDF2 iterations for new password hashes, stored per user (default 20000).
@property (nonatomic, readonly) NSInteger passwordHashIterations;
/// Maximum rows returned by search methods (default 200).
@property (nonatomic, readonly) NSInteger searchLimit;
/// Payments at or above this many cents need a second approver with ADMIN role (default 500000).
@property (nonatomic, readonly) int64_t highValuePaymentCents;
/// Building limits above this many cents need underwriting referral (default 1000000000).
@property (nonatomic, readonly) int64_t maxUnderwriteLimitCents;
/// Returns a configuration with all default values.
+ (instancetype)defaultConfig;
/// Loads values from an XML plist at path; missing or invalid keys fall back to defaults.
+ (instancetype)configFromPlistAtPath:(NSString *)path;
@end
