#import "PIMoney.h"

// Half-up rounded division of numerator by a positive denominator; works for negative numerators.
static int64_t PIMoneyRoundedDivide(int64_t numerator, int64_t denominator)
{
  if (denominator <= 0) {
    return 0;
  }
  if (numerator >= 0) {
    return (numerator + denominator / 2) / denominator;
  }
  return -((-numerator + denominator / 2) / denominator);
}

// Returns YES when every character of the string is an ASCII decimal digit (empty string is YES).
static BOOL PIMoneyIsAsciiDigits(NSString *text)
{
  for (NSUInteger i = 0; i < text.length; i++) {
    unichar c = [text characterAtIndex:i];
    if (c < '0' || c > '9') {
      return NO;
    }
  }
  return YES;
}

int64_t PIMoneyParseString(NSString *text, BOOL *ok)
{
  if (ok) {
    *ok = NO;
  }
  if (![text isKindOfClass:[NSString class]]) {
    return 0;
  }
  NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  // Thousands separators typed by the user carry no meaning and are removed.
  trimmed = [trimmed stringByReplacingOccurrencesOfString:@"," withString:@""];
  if (trimmed.length == 0 || trimmed.length > 20) {
    return 0;
  }

  NSArray<NSString *> *parts = [trimmed componentsSeparatedByString:@"."];
  if (parts.count > 2) {
    return 0;
  }
  NSString *whole = parts[0];
  NSString *fraction = parts.count == 2 ? parts[1] : @"";
  if (whole.length == 0 && fraction.length == 0) {
    return 0;
  }
  if (fraction.length > 2) {
    return 0;
  }
  if (!PIMoneyIsAsciiDigits(whole) || !PIMoneyIsAsciiDigits(fraction)) {
    return 0;
  }
  if (whole.length > 16) {
    return 0;
  }

  int64_t wholeValue = 0;
  for (NSUInteger i = 0; i < whole.length; i++) {
    wholeValue = wholeValue * 10 + (int64_t)([whole characterAtIndex:i] - '0');
  }
  int64_t fractionValue = 0;
  for (NSUInteger i = 0; i < 2; i++) {
    fractionValue *= 10;
    if (i < fraction.length) {
      fractionValue += (int64_t)([fraction characterAtIndex:i] - '0');
    }
  }
  if (ok) {
    *ok = YES;
  }
  return wholeValue * 100 + fractionValue;
}

NSString *PIMoneyFormatCents(int64_t cents)
{
  BOOL negative = cents < 0;
  uint64_t magnitude = negative ? (uint64_t)(-(cents + 1)) + 1 : (uint64_t)cents;
  uint64_t whole = magnitude / 100;
  uint64_t fraction = magnitude % 100;

  NSString *digits = [NSString stringWithFormat:@"%llu", (unsigned long long)whole];
  NSMutableString *grouped = [NSMutableString string];
  NSUInteger length = digits.length;
  for (NSUInteger i = 0; i < length; i++) {
    if (i > 0 && (length - i) % 3 == 0) {
      [grouped appendString:@","];
    }
    [grouped appendFormat:@"%C", [digits characterAtIndex:i]];
  }
  return [NSString stringWithFormat:@"%@%@.%02llu",
          negative ? @"-" : @"", grouped, (unsigned long long)fraction];
}

int64_t PIMoneyApplyBps(int64_t cents, NSInteger bps)
{
  return PIMoneyRoundedDivide(cents * (int64_t)bps, 10000);
}

int64_t PIMoneyApplyPercent(int64_t cents, NSInteger percent)
{
  return PIMoneyRoundedDivide(cents * (int64_t)percent, 100);
}
