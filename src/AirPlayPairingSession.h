#import <Foundation/Foundation.h>

@interface AirPlayPairingSession : NSObject

- (instancetype)initWithReceiverSecretKey:(NSData *)secretKey;
- (NSData *)handlePairSetup:(NSData *)body error:(NSError **)error;
- (NSData *)handlePairVerify:(NSData *)body error:(NSError **)error;
- (NSData *)sharedSecretForActiveSession;

@end
