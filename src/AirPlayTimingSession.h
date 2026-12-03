#import <Foundation/Foundation.h>
#include <stdint.h>

@interface AirPlayTimingSession : NSObject

@property (nonatomic, assign, readonly) uint16_t localPort;

- (instancetype)initWithPeerSocket:(int)peerSocket remotePort:(uint16_t)remotePort
							 error:(NSError **)error;
- (BOOL)start:(NSError **)error;
- (void)stop;

@end
