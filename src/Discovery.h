#import <Foundation/Foundation.h>

@interface Discovery : NSObject

+ (NSString *)displayName;
+ (NSString *)deviceID;
+ (NSString *)deviceIDCompact;
+ (NSString *)publicKey;
+ (NSData *)publicKeyData;
+ (NSData *)airplayTXTRecordData;
+ (NSData *)raopTXTRecordData;
+ (void)logAirPlayTXTComparisonWithInfoData:(NSData *)infoData;

- (void)start;
- (void)stop;

@end
