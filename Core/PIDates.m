#import "PIDates.h"
#import "PIClock.h"

// Returns YES when the year, month and day form a real calendar date.
static BOOL PIDateComponentsValid(NSInteger year, NSInteger month, NSInteger day)
{
  if (year < 1 || year > 9999 || month < 1 || month > 12 || day < 1) {
    return NO;
  }
  static const NSInteger monthLengths[12] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
  NSInteger maxDay = monthLengths[month - 1];
  BOOL leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
  if (month == 2 && leap) {
    maxDay = 29;
  }
  return day <= maxDay;
}

// Parses YYYY-MM-DD into components; returns NO unless the text is strictly valid.
static BOOL PIDateParse(NSString *text, NSInteger *year, NSInteger *month, NSInteger *day)
{
  if (![text isKindOfClass:[NSString class]] || text.length != 10) {
    return NO;
  }
  for (NSUInteger i = 0; i < 10; i++) {
    unichar c = [text characterAtIndex:i];
    if (i == 4 || i == 7) {
      if (c != '-') {
        return NO;
      }
    } else if (c < '0' || c > '9') {
      return NO;
    }
  }
  NSInteger y = [[text substringWithRange:NSMakeRange(0, 4)] integerValue];
  NSInteger m = [[text substringWithRange:NSMakeRange(5, 2)] integerValue];
  NSInteger d = [[text substringWithRange:NSMakeRange(8, 2)] integerValue];
  if (!PIDateComponentsValid(y, m, d)) {
    return NO;
  }
  if (year) { *year = y; }
  if (month) { *month = m; }
  if (day) { *day = d; }
  return YES;
}

// Days since 1970-01-01 for a civil date (Howard Hinnant's algorithm, proleptic Gregorian).
static int64_t PIDateDaysFromCivil(int64_t y, int64_t m, int64_t d)
{
  y -= (m <= 2) ? 1 : 0;
  int64_t era = (y >= 0 ? y : y - 399) / 400;
  int64_t yoe = y - era * 400;
  int64_t mp = (m > 2) ? m - 3 : m + 9;
  int64_t doy = (153 * mp + 2) / 5 + d - 1;
  int64_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
  return era * 146097 + doe - 719468;
}

// Civil date for a day count since 1970-01-01 (inverse of PIDateDaysFromCivil).
static void PIDateCivilFromDays(int64_t z, int64_t *year, int64_t *month, int64_t *day)
{
  z += 719468;
  int64_t era = (z >= 0 ? z : z - 146096) / 146097;
  int64_t doe = z - era * 146097;
  int64_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
  int64_t y = yoe + era * 400;
  int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
  int64_t mp = (5 * doy + 2) / 153;
  int64_t d = doy - (153 * mp + 2) / 5 + 1;
  int64_t m = (mp < 10) ? mp + 3 : mp - 9;
  *year = y + (m <= 2 ? 1 : 0);
  *month = m;
  *day = d;
}

// Formats components as YYYY-MM-DD.
static NSString *PIDateFormat(int64_t year, int64_t month, int64_t day)
{
  return [NSString stringWithFormat:@"%04lld-%02lld-%02lld",
          (long long)year, (long long)month, (long long)day];
}

NSString *PIDateTodayString(void)
{
  return [PITimestampNowString() substringToIndex:10];
}

NSString *PITimestampNowString(void)
{
  NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
  formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
  formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
  return [formatter stringFromDate:[PIClock now]];
}

BOOL PIDateIsValid(NSString *text)
{
  return PIDateParse(text, NULL, NULL, NULL);
}

NSString *PIDateAddDays(NSString *date, NSInteger days)
{
  NSInteger y = 0, m = 0, d = 0;
  if (!PIDateParse(date, &y, &m, &d)) {
    return nil;
  }
  int64_t serial = PIDateDaysFromCivil(y, m, d) + (int64_t)days;
  int64_t ny = 0, nm = 0, nd = 0;
  PIDateCivilFromDays(serial, &ny, &nm, &nd);
  if (ny < 1 || ny > 9999) {
    return nil;
  }
  return PIDateFormat(ny, nm, nd);
}

NSString *PIDateAddMonths(NSString *date, NSInteger months)
{
  NSInteger y = 0, m = 0, d = 0;
  if (!PIDateParse(date, &y, &m, &d)) {
    return nil;
  }
  int64_t total = (int64_t)y * 12 + (m - 1) + (int64_t)months;
  int64_t ny = total >= 0 ? total / 12 : (total - 11) / 12;
  int64_t nm = total - ny * 12 + 1;
  if (ny < 1 || ny > 9999) {
    return nil;
  }
  // Clamp the day to the last day of the target month.
  int64_t nd = d;
  while (!PIDateComponentsValid((NSInteger)ny, (NSInteger)nm, (NSInteger)nd)) {
    nd--;
  }
  return PIDateFormat(ny, nm, nd);
}

NSInteger PIDateDaysBetween(NSString *from, NSString *to)
{
  NSInteger y1 = 0, m1 = 0, d1 = 0, y2 = 0, m2 = 0, d2 = 0;
  if (!PIDateParse(from, &y1, &m1, &d1) || !PIDateParse(to, &y2, &m2, &d2)) {
    return 0;
  }
  int64_t a = PIDateDaysFromCivil(y1, m1, d1);
  int64_t b = PIDateDaysFromCivil(y2, m2, d2);
  return (NSInteger)(b - a);
}
