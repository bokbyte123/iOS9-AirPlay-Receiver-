#import <Foundation/Foundation.h>
#import <stdint.h>

@interface AirPlayMirrorReceiver : NSObject

@property (nonatomic, assign, readonly) uint16_t dataPort;

- (instancetype)initWithDecryptedAESKey:(NSData *)decryptedAESKey
						 ecdhSecret:(NSData *)ecdhSecret
				   streamConnectionID:(uint64_t)streamConnectionID;
- (BOOL)start:(NSError **)error;
- (void)stop;

@end
