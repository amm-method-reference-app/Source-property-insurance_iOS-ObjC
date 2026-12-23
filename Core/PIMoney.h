#import <Foundation/Foundation.h>

/// Parses "1234.5" into cents (123450). Rejects more than 2 decimals, negatives, letters and empty input.
int64_t PIMoneyParseString(NSString *text, BOOL *ok);

/// Formats cents as "1,234.50".
NSString *PIMoneyFormatCents(int64_t cents);

/// Applies basis points to cents with half-up rounding: round(cents * bps / 10000).
int64_t PIMoneyApplyBps(int64_t cents, NSInteger bps);

/// Applies an integer percentage to cents with half-up rounding.
int64_t PIMoneyApplyPercent(int64_t cents, NSInteger percent);
