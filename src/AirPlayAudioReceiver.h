#import <Foundation/Foundation.h>
#include <stdint.h>

@interface AirPlayAudioReceiver : NSObject

@property (nonatomic, assign, readonly) uint16_t dataPort;
@property (nonatomic, assign, readonly) uint16_t controlPort;

- (instancetype)initWithAESKey:(NSData *)key initializationVector:(NSData *)iv
						 codec:(uint8_t)codec;
- (BOOL)start:(NSError **)error;
- (void)setVolumeDecibels:(float)volume;
- (void)stop;

@end
