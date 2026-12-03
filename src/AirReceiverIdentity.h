#import <Foundation/Foundation.h>

@interface AirReceiverIdentity : NSObject

+ (NSData *)publicKeyData:(NSError **)error;
+ (NSData *)secretKeyData:(NSError **)error;

@end
