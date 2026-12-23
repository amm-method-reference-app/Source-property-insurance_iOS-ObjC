#import "PISecurity.h"
#import "../Core/PIError.h"
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonKeyDerivation.h>
#import <Security/Security.h>

static const NSUInteger PISecuritySaltBytes = 16;
static const NSUInteger PISecurityTokenBytes = 32;
#define PISecurityKeyBytes 32
static const NSUInteger PISecurityMinPasswordLength = 12;
static const NSUInteger PISecurityMaxPasswordLength = 128;

// Returns the value of one hex digit, or -1 when the character is not a hex digit.
static int PISecurityNibble(unichar c)
{
  if (c >= '0' && c <= '9') {
    return c - '0';
  }
  if (c >= 'a' && c <= 'f') {
    return c - 'a' + 10;
  }
  if (c >= 'A' && c <= 'F') {
    return c - 'A' + 10;
  }
  return -1;
}

// Converts hex text to bytes; returns nil for empty, odd-length or non-hex input.
static NSData *PISecurityDataFromHex(NSString *hex)
{
  if (![hex isKindOfClass:[NSString class]] || hex.length == 0 || hex.length % 2 != 0) {
    return nil;
  }
  NSMutableData *data = [NSMutableData dataWithLength:hex.length / 2];
  uint8_t *bytes = (uint8_t *)data.mutableBytes;
  for (NSUInteger i = 0; i < hex.length; i += 2) {
    int high = PISecurityNibble([hex characterAtIndex:i]);
    int low = PISecurityNibble([hex characterAtIndex:i + 1]);
    if (high < 0 || low < 0) {
      return nil;
    }
    bytes[i / 2] = (uint8_t)((high << 4) | low);
  }
  return data;
}

// Converts bytes to lowercase hex.
static NSString *PISecurityHexFromBytes(const uint8_t *bytes, NSUInteger length)
{
  NSMutableString *hex = [NSMutableString stringWithCapacity:length * 2];
  for (NSUInteger i = 0; i < length; i++) {
    [hex appendFormat:@"%02x", bytes[i]];
  }
  return hex;
}

// Fills a new NSData with cryptographically secure random bytes; returns nil on failure.
static NSData *PISecurityRandomData(NSUInteger length)
{
  NSMutableData *data = [NSMutableData dataWithLength:length];
  int rc = SecRandomCopyBytes(kSecRandomDefault, length, data.mutableBytes);
  return (rc == errSecSuccess) ? data : nil;
}

// Compares two strings in time that depends only on their length, not on where they differ.
static BOOL PISecurityConstantTimeEquals(NSString *a, NSString *b)
{
  NSData *left = [a dataUsingEncoding:NSUTF8StringEncoding];
  NSData *right = [b dataUsingEncoding:NSUTF8StringEncoding];
  if (left == nil || right == nil || left.length != right.length) {
    return NO;
  }
  const uint8_t *x = (const uint8_t *)left.bytes;
  const uint8_t *y = (const uint8_t *)right.bytes;
  uint8_t difference = 0;
  for (NSUInteger i = 0; i < left.length; i++) {
    difference |= (uint8_t)(x[i] ^ y[i]);
  }
  return difference == 0;
}

@implementation PISecurity

+ (NSString *)newSaltHex
{
  NSData *data = PISecurityRandomData(PISecuritySaltBytes);
  return data ? PISecurityHexFromBytes(data.bytes, data.length) : nil;
}

+ (NSString *)newSessionTokenHex
{
  NSData *data = PISecurityRandomData(PISecurityTokenBytes);
  return data ? PISecurityHexFromBytes(data.bytes, data.length) : nil;
}

+ (NSString *)pbkdf2HexForPassword:(NSString *)password saltHex:(NSString *)saltHex iterations:(NSUInteger)iterations
{
  NSData *salt = PISecurityDataFromHex(saltHex);
  NSData *passwordData = [password dataUsingEncoding:NSUTF8StringEncoding];
  if (salt == nil || passwordData == nil || passwordData.length == 0) {
    return nil;
  }
  if (iterations == 0 || iterations > 100000000) {
    return nil;
  }
  uint8_t derived[PISecurityKeyBytes];
  int status = CCKeyDerivationPBKDF(kCCPBKDF2,
                                    (const char *)passwordData.bytes,
                                    passwordData.length,
                                    (const uint8_t *)salt.bytes,
                                    salt.length,
                                    kCCPRFHmacAlgSHA256,
                                    (unsigned int)iterations,
                                    derived,
                                    PISecurityKeyBytes);
  if (status != kCCSuccess) {
    return nil;
  }
  return PISecurityHexFromBytes(derived, PISecurityKeyBytes);
}

+ (BOOL)password:(NSString *)password matchesHash:(NSString *)hashHex saltHex:(NSString *)saltHex iterations:(NSUInteger)iterations
{
  NSString *computed = [self pbkdf2HexForPassword:password saltHex:saltHex iterations:iterations];
  if (computed == nil || ![hashHex isKindOfClass:[NSString class]]) {
    return NO;
  }
  return PISecurityConstantTimeEquals(computed, hashHex);
}

+ (BOOL)validatePasswordPolicy:(NSString *)password error:(NSError **)error
{
  NSString *text = [password isKindOfClass:[NSString class]] ? password : @"";
  BOOL hasLetter = NO;
  BOOL hasDigit = NO;
  NSCharacterSet *letters = [NSCharacterSet letterCharacterSet];
  NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
  for (NSUInteger i = 0; i < text.length; i++) {
    unichar c = [text characterAtIndex:i];
    if ([letters characterIsMember:c]) {
      hasLetter = YES;
    }
    if ([digits characterIsMember:c]) {
      hasDigit = YES;
    }
  }
  BOOL lengthOK = text.length >= PISecurityMinPasswordLength && text.length <= PISecurityMaxPasswordLength;
  if (!lengthOK || !hasLetter || !hasDigit) {
    if (error) {
      *error = PIMakeError(PIErrorValidation,
                           @"Password must be 12 to 128 characters and include at least one letter and one digit.");
    }
    return NO;
  }
  return YES;
}

+ (NSString *)sha256HexOfData:(NSData *)data
{
  NSData *input = data ? data : [NSData data];
  uint8_t digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(input.bytes, (CC_LONG)input.length, digest);
  return PISecurityHexFromBytes(digest, CC_SHA256_DIGEST_LENGTH);
}

@end
