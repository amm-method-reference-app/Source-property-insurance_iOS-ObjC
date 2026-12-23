#import <Foundation/Foundation.h>

@class PIDatabase;
@class PIContext;

// Shared moratorium check used by quoting and underwriting: YES in *blocked when an active moratorium covers territory on date.
BOOL PIUnderwritingTerritoryBlocked(PIDatabase *db, NSString *territory, NSString *date, BOOL *blocked, NSError **error);

// Referral decisions and territory moratoriums (PI_PERM_UNDERWRITE).
@interface PIUnderwritingService : NSObject

// Designated initializer.
- (instancetype)initWithDatabase:(PIDatabase *)db;
// Lists OPEN referrals, oldest first.
- (NSArray *)openReferralsContext:(PIContext *)ctx error:(NSError **)error;
// Approves (policy -> QUOTED) or declines (policy -> DECLINED) an OPEN referral; the decider must not be the producer.
- (BOOL)decideReferralId:(int64_t)referralId approve:(BOOL)approve note:(NSString *)note context:(PIContext *)ctx error:(NSError **)error;
// Adds an active moratorium on a territory for an inclusive date range.
- (NSDictionary *)addMoratoriumTerritory:(NSString *)territory start:(NSString *)start end:(NSString *)end reason:(NSString *)reason context:(PIContext *)ctx error:(NSError **)error;
// Lists all moratoriums, newest first.
- (NSArray *)moratoriumsContext:(PIContext *)ctx error:(NSError **)error;
// YES when a moratorium covers the territory on the given date.
- (BOOL)territoryIsUnderMoratorium:(NSString *)territory onDate:(NSString *)date context:(PIContext *)ctx error:(NSError **)error;
@end
