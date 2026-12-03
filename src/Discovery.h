#import <Foundation/Foundation.h>

@interface Discovery : NSObject

+ (NSString *)displayName;
+ (NSString *)deviceID;
+ (NSString *)deviceIDCompact;
+ (NSString *)publicKey;

- (void)start;
- (void)stop;

@end
