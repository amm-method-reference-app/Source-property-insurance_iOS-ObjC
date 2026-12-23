#import <Foundation/Foundation.h>

/// Injectable clock; all "now" logic in the app goes through this class.
@interface PIClock : NSObject
/// Returns the current date, or the date set with setNowForTesting:.
+ (NSDate *)now;
/// Replaces the clock for tests; nil restores the real clock.
+ (void)setNowForTesting:(NSDate *)date;
@end
