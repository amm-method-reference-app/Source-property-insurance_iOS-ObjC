#import "PIConfig.h"

@interface PIConfig ()
@property (nonatomic, readwrite) NSInteger lockoutThreshold;
@property (nonatomic, readwrite) NSInteger lockoutMinutes;
@property (nonatomic, readwrite) NSInteger sessionMinutes;
@property (nonatomic, readwrite) NSInteger passwordHashIterations;
@property (nonatomic, readwrite) NSInteger searchLimit;
@property (nonatomic, readwrite) int64_t highValuePaymentCents;
@property (nonatomic, readwrite) int64_t maxUnderwriteLimitCents;
- (instancetype)initWithDictionary:(NSDictionary *)dict;
@end

// Reads an integer from a plist dictionary; returns the fallback when absent or not a number.
static NSInteger PIConfigInteger(NSDictionary *dict, NSString *key, NSInteger fallback)
{
  id value = dict[key];
  if ([value isKindOfClass:[NSNumber class]]) {
    return [value integerValue];
  }
  return fallback;
}

@implementation PIConfig

+ (instancetype)defaultConfig
{
  return [[PIConfig alloc] initWithDictionary:@{}];
}

+ (instancetype)configFromPlistAtPath:(NSString *)path
{
  NSDictionary *dict = nil;
  if (path.length > 0) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data) {
      id parsed = [NSPropertyListSerialization propertyListWithData:data
                                                            options:NSPropertyListImmutable
                                                             format:NULL
                                                              error:NULL];
      if ([parsed isKindOfClass:[NSDictionary class]]) {
        dict = parsed;
      }
    }
  }
  return [[PIConfig alloc] initWithDictionary:(dict ? dict : @{})];
}

// Designated initializer: applies each key from the dictionary, using defaults for the rest.
- (instancetype)initWithDictionary:(NSDictionary *)dict
{
  self = [super init];
  if (self) {
    _lockoutThreshold = PIConfigInteger(dict, @"lockoutThreshold", 5);
    _lockoutMinutes = PIConfigInteger(dict, @"lockoutMinutes", 15);
    _sessionMinutes = PIConfigInteger(dict, @"sessionMinutes", 30);
    _passwordHashIterations = PIConfigInteger(dict, @"passwordHashIterations", 20000);
    _searchLimit = PIConfigInteger(dict, @"searchLimit", 200);
    _highValuePaymentCents = PIConfigInteger(dict, @"highValuePaymentCents", 500000);
    _maxUnderwriteLimitCents = PIConfigInteger(dict, @"maxUnderwriteLimitCents", 1000000000);
    // Guard rails: values outside sane ranges fall back to defaults.
    if (_lockoutThreshold < 1 || _lockoutThreshold > 100) { _lockoutThreshold = 5; }
    if (_lockoutMinutes < 1 || _lockoutMinutes > 1440) { _lockoutMinutes = 15; }
    if (_sessionMinutes < 1 || _sessionMinutes > 1440) { _sessionMinutes = 30; }
    if (_passwordHashIterations < 10000 || _passwordHashIterations > 10000000) { _passwordHashIterations = 20000; }
    if (_searchLimit < 1 || _searchLimit > 1000) { _searchLimit = 200; }
    if (_highValuePaymentCents < 1) { _highValuePaymentCents = 500000; }
    if (_maxUnderwriteLimitCents < 1) { _maxUnderwriteLimitCents = 1000000000; }
  }
  return self;
}

@end
