#import <Foundation/Foundation.h>

/// Password hashing, random tokens and password policy (PBKDF2-HMAC-SHA256 via CommonCrypto).
@interface PISecurity : NSObject
/// Returns 16 random bytes as lowercase hex, or nil if the system random source fails.
+ (NSString *)newSaltHex;
/// Returns 32 random bytes as lowercase hex (session token), or nil if the random source fails.
+ (NSString *)newSessionTokenHex;
/// Derives a 32-byte PBKDF2-HMAC-SHA256 key from the UTF-8 password and hex salt; returns lowercase hex or nil.
+ (NSString *)pbkdf2HexForPassword:(NSString *)password saltHex:(NSString *)saltHex iterations:(NSUInteger)iterations;
/// Returns YES when the password derives to hashHex; comparison is constant time.
+ (BOOL)password:(NSString *)password matchesHash:(NSString *)hashHex saltHex:(NSString *)saltHex iterations:(NSUInteger)iterations;
/// Returns YES when the password has 12-128 characters with at least one letter and one digit; else sets error.
+ (BOOL)validatePasswordPolicy:(NSString *)password error:(NSError **)error;
/// Returns the lowercase hex SHA-256 digest of the data (empty data hashes to the empty-input digest).
+ (NSString *)sha256HexOfData:(NSData *)data;
@end
