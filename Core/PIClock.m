#import "PIClock.h"

static NSDate *PIClockOverride = nil;

@implementation PIClock

+ (NSDate *)now
{
  @synchronized (self) {
    return (PIClockOverride != nil) ? PIClockOverride : [NSDate date];
  }
}

+ (void)setNowForTesting:(NSDate *)date
{
  @synchronized (self) {
    PIClockOverride = date;
  }
}

@end
