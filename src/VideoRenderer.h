#import <UIKit/UIKit.h>
#include <stdint.h>

FOUNDATION_EXPORT NSString * const AirPlayVideoFormatNotification;
FOUNDATION_EXPORT NSString * const AirPlayVideoFrameNotification;
FOUNDATION_EXPORT NSString * const AirPlayVideoEnqueuedNotification;
FOUNDATION_EXPORT NSString * const AirPlayVideoStateNotification;
FOUNDATION_EXPORT NSString * const AirPlayVideoResetNotification;
FOUNDATION_EXPORT NSString * const AirPlayVideoStatsNotification;

@interface VideoRenderer : UIView

- (void)setSequenceParameterSet:(NSData *)sps pictureParameterSet:(NSData *)pps;
- (void)displayAVCCData:(NSData *)data presentationTimeNanoseconds:(uint64_t)timestamp
			  receivedAt:(NSTimeInterval)receivedAt;
- (void)reset;
- (void)refreshDisplayStatus;
- (void)setAspectFillEnabled:(BOOL)enabled;

@end
