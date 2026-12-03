#import "VideoRenderer.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import "AirReceiverLog.h"

NSString * const AirPlayVideoFormatNotification = @"com.user.airreceiver9.video.format";
NSString * const AirPlayVideoFrameNotification = @"com.user.airreceiver9.video.frame";
NSString * const AirPlayVideoStateNotification = @"com.user.airreceiver9.video.state";
NSString * const AirPlayVideoResetNotification = @"com.user.airreceiver9.video.reset";

@interface VideoRenderer ()
@property (nonatomic, strong) dispatch_queue_t renderingQueue;
@end

@implementation VideoRenderer {
	CMVideoFormatDescriptionRef _formatDescription;
	BOOL _didLogFirstFrameDisplayed;
}

+ (Class)layerClass {
	return [AVSampleBufferDisplayLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
	self = [super initWithFrame:frame];
	if (self) {
		self.backgroundColor = [UIColor blackColor];
		self.renderingQueue = dispatch_queue_create("com.user.airreceiver9.video-renderer", DISPATCH_QUEUE_SERIAL);
		((AVSampleBufferDisplayLayer *)self.layer).videoGravity = AVLayerVideoGravityResizeAspect;
	}
	return self;
}

- (AVSampleBufferDisplayLayer *)displayLayer {
	return (AVSampleBufferDisplayLayer *)self.layer;
}

- (void)setSequenceParameterSet:(NSData *)sps pictureParameterSet:(NSData *)pps {
	NSData *spsCopy = [sps copy];
	NSData *ppsCopy = [pps copy];
	dispatch_async(self.renderingQueue, ^{
		if (spsCopy.length == 0 || ppsCopy.length == 0) {
			AirReceiverLog(@"Video format rejected: empty SPS/PPS");
			return;
		}
		const uint8_t *parameterSets[] = { spsCopy.bytes, ppsCopy.bytes };
		size_t parameterSetSizes[] = { spsCopy.length, ppsCopy.length };
		CMVideoFormatDescriptionRef description = NULL;
		OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
			kCFAllocatorDefault, 2, parameterSets, parameterSetSizes, 4, &description);
		if (status != noErr) {
			AirReceiverLog(@"H.264 format creation failed: %d", (int)status);
			return;
		}
		if (_formatDescription) {
			CFRelease(_formatDescription);
		}
		_formatDescription = description;
		AirReceiverLog(@"H.264 format ready: SPS %lu bytes, PPS %lu bytes",
					   (unsigned long)spsCopy.length, (unsigned long)ppsCopy.length);
	});
}

- (void)displayAVCCData:(NSData *)data presentationTimeNanoseconds:(uint64_t)timestamp {
	NSData *sampleData = [data copy];
	dispatch_async(self.renderingQueue, ^{
		if (!_formatDescription || sampleData.length == 0) {
			AirReceiverLog(@"Video sample dropped: missing H.264 format or empty AVCC data");
			return;
		}

		CMBlockBufferRef blockBuffer = NULL;
		OSStatus status = CMBlockBufferCreateWithMemoryBlock(
			kCFAllocatorDefault, NULL, sampleData.length, kCFAllocatorDefault, NULL,
			0, sampleData.length, 0, &blockBuffer);
		if (status == noErr) {
			status = CMBlockBufferReplaceDataBytes(sampleData.bytes, blockBuffer, 0, sampleData.length);
		}
		if (status != noErr) {
			AirReceiverLog(@"Video block buffer creation failed: %d", (int)status);
			if (blockBuffer) {
				CFRelease(blockBuffer);
			}
			return;
		}

		CMTime presentationTime = CMTimeMake((int64_t)timestamp, 1000000000);
		CMSampleTimingInfo timing = {
			.duration = CMTimeMake(1, 60),
			.presentationTimeStamp = presentationTime,
			.decodeTimeStamp = kCMTimeInvalid
		};
		size_t sampleSize = sampleData.length;
		CMSampleBufferRef sampleBuffer = NULL;
		status = CMSampleBufferCreateReady(kCFAllocatorDefault, blockBuffer, _formatDescription,
										   1, 1, &timing, 1, &sampleSize, &sampleBuffer);
		CFRelease(blockBuffer);
		if (status != noErr || !sampleBuffer) {
			AirReceiverLog(@"CMSampleBuffer creation failed: %d", (int)status);
			return;
		}

		CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
		if (attachments && CFArrayGetCount(attachments) > 0) {
			CFMutableDictionaryRef attachment =
				(CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
			CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
		}
		AVSampleBufferDisplayLayer *layer = self.displayLayer;
		if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
			AirReceiverLog(@"Video display layer failed: %@", layer.error);
			[layer flush];
		}
		[layer enqueueSampleBuffer:sampleBuffer];
		if (!_didLogFirstFrameDisplayed) {
			_didLogFirstFrameDisplayed = YES;
			AirReceiverLog(@"video: first frame displayed (enqueued to AVSampleBufferDisplayLayer)");
		}
		CFRelease(sampleBuffer);
	});
}

- (void)reset {
	dispatch_async(self.renderingQueue, ^{
		[self.displayLayer flush];
		if (_formatDescription) {
			CFRelease(_formatDescription);
			_formatDescription = NULL;
		}
		_didLogFirstFrameDisplayed = NO;
	});
}

- (void)dealloc {
	if (_formatDescription) {
		CFRelease(_formatDescription);
	}
}

@end
