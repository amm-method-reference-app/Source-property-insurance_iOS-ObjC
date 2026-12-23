#import <Foundation/Foundation.h>

/// Today's business date as YYYY-MM-DD (UTC), using PIClock.
NSString *PIDateTodayString(void);

/// Current UTC timestamp as YYYY-MM-DDTHH:MM:SSZ, using PIClock.
NSString *PITimestampNowString(void);

/// Strict YYYY-MM-DD check including a real calendar check (leap years, month lengths).
BOOL PIDateIsValid(NSString *text);

/// Adds days to a YYYY-MM-DD date; returns nil for invalid input.
NSString *PIDateAddDays(NSString *date, NSInteger days);

/// Adds months to a YYYY-MM-DD date, clamping the day to the month end; returns nil for invalid input.
NSString *PIDateAddMonths(NSString *date, NSInteger months);

/// Number of days from one YYYY-MM-DD date to another (to - from); 0 for invalid input.
NSInteger PIDateDaysBetween(NSString *from, NSString *to);
