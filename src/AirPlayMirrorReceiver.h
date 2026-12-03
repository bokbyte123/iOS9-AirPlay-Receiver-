#import <Foundation/Foundation.h>
#import <stdint.h>

@interface AirPlayMirrorReceiver : NSObject

@property (nonatomic, assign, readonly) uint16_t dataPort;

- (instancetype)initWithAudioKey:(NSData *)audioKey streamConnectionID:(uint64_t)streamConnectionID;
- (BOOL)start:(NSError **)error;
- (void)stop;

@end
