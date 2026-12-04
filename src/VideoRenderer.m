#import "VideoRenderer.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import "AirPlayVideoDiagnostics.h"
#import "AirReceiverLog.h"

NSString * const AirPlayVideoFormatNotification = @"com.user.airreceiver9.video.format";
NSString * const AirPlayVideoFrameNotification = @"com.user.airreceiver9.video.frame";
NSString * const AirPlayVideoEnqueuedNotification = @"com.user.airreceiver9.video.enqueued";
NSString * const AirPlayVideoStateNotification = @"com.user.airreceiver9.video.state";
NSString * const AirPlayVideoResetNotification = @"com.user.airreceiver9.video.reset";
NSString * const AirPlayVideoStatsNotification = @"com.user.airreceiver9.video.stats";

@interface VideoRenderer ()
@property (nonatomic, strong) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, strong) NSData *pendingIDRData;
@property (nonatomic, assign) uint64_t pendingIDRTimestamp;
@property (nonatomic, assign) BOOL waitingForMediaReady;
@end

static BOOL VideoRendererDataContainsIDR(NSData *data) {
	const uint8_t *bytes = data.bytes;
	size_t offset = 0;
	while (offset + 4 <= data.length) {
		uint32_t nalLength = ((uint32_t)bytes[offset] << 24) |
			((uint32_t)bytes[offset + 1] << 16) |
			((uint32_t)bytes[offset + 2] << 8) | bytes[offset + 3];
		offset += 4;
		if (nalLength == 0 || nalLength > data.length - offset) {
			return NO;
		}
		uint8_t type = bytes[offset] & 0x1f;
		if ((bytes[offset] & 0x80) != 0) {
			return NO;
		}
		if (type == 5) {
			return YES;
		}
		offset += nalLength;
	}
	return NO;
}

@implementation VideoRenderer {
	CMVideoFormatDescriptionRef _formatDescription;
	BOOL _didLogFirstFrameDisplayed;
}

- (instancetype)initWithFrame:(CGRect)frame {
	self = [super initWithFrame:frame];
	if (self) {
		self.backgroundColor = [UIColor blackColor];
		self.layer.zPosition = 10.0;
		_displayLayer = [[AVSampleBufferDisplayLayer alloc] init];
		_displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
		_displayLayer.backgroundColor = [UIColor blackColor].CGColor;
		_displayLayer.zPosition = 1000.0;
		[self.layer addSublayer:_displayLayer];
	}
	return self;
}

- (void)layoutSubviews {
	[super layoutSubviews];
	self.displayLayer.frame = self.bounds;
}

- (void)setSequenceParameterSet:(NSData *)sps pictureParameterSet:(NSData *)pps {
	NSData *spsCopy = [sps copy];
	NSData *ppsCopy = [pps copy];
	dispatch_async(dispatch_get_main_queue(), ^{
		if (spsCopy.length == 0 || ppsCopy.length == 0) {
			AirReceiverLog(@"ERR | Video format rejected: empty SPS/PPS");
			return;
		}
		const uint8_t *parameterSets[] = { spsCopy.bytes, ppsCopy.bytes };
		size_t parameterSetSizes[] = { spsCopy.length, ppsCopy.length };
		CMVideoFormatDescriptionRef description = NULL;
		OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
			kCFAllocatorDefault, 2, parameterSets, parameterSetSizes, 4, &description);
		AirReceiverLog(@"CMVideoFormatDescriptionCreateFromH264ParameterSets OSStatus=%d",
					   (int)status);
		if (status != noErr) {
			AirReceiverLog(@"ERR | H.264 format creation failed: OSStatus=%d", (int)status);
			return;
		}
		if (self->_formatDescription) {
			CFRelease(self->_formatDescription);
		}
		self->_formatDescription = description;
		AirReceiverLog(@"H.264 format ready: SPS %lu bytes, PPS %lu bytes",
					   (unsigned long)spsCopy.length, (unsigned long)ppsCopy.length);
		if (self.pendingIDRData) {
			NSData *data = self.pendingIDRData;
			uint64_t timestamp = self.pendingIDRTimestamp;
			self.pendingIDRData = nil;
			[self enqueueAVCCData:data timestamp:timestamp isIDR:YES];
		}
	});
}

- (void)displayAVCCData:(NSData *)data presentationTimeNanoseconds:(uint64_t)timestamp {
	NSData *sampleData = [data copy];
	dispatch_async(dispatch_get_main_queue(), ^{
		BOOL isIDR = VideoRendererDataContainsIDR(sampleData);
		if (!self->_formatDescription) {
			if (isIDR) {
				self.pendingIDRData = sampleData;
				self.pendingIDRTimestamp = timestamp;
				AirReceiverLog(@"Video IDR held until SPS/PPS format is ready");
			} else {
				AirReceiverLog(@"Video P frame dropped: H.264 format is not ready");
			}
			return;
		}
		if (!self.displayLayer.readyForMoreMediaData) {
			if (isIDR) {
				self.pendingIDRData = sampleData;
				self.pendingIDRTimestamp = timestamp;
				[self requestMediaReadyForPendingIDR];
			} else {
				AirReceiverLog(@"Video P frame dropped: AVSampleBufferDisplayLayer is not ready");
			}
			return;
		}
		[self enqueueAVCCData:sampleData timestamp:timestamp isIDR:isIDR];
	});
}

- (void)requestMediaReadyForPendingIDR {
	if (self.waitingForMediaReady) {
		return;
	}
	self.waitingForMediaReady = YES;
	[self.displayLayer requestMediaDataWhenReadyOnQueue:dispatch_get_main_queue() usingBlock:^{
		if (!self.pendingIDRData || !self.displayLayer.readyForMoreMediaData) {
			return;
		}
		[self.displayLayer stopRequestingMediaData];
		self.waitingForMediaReady = NO;
		NSData *data = self.pendingIDRData;
		uint64_t timestamp = self.pendingIDRTimestamp;
		self.pendingIDRData = nil;
		[self enqueueAVCCData:data timestamp:timestamp isIDR:YES];
	}];
}

- (void)enqueueAVCCData:(NSData *)sampleData timestamp:(uint64_t)timestamp isIDR:(BOOL)isIDR {
	if (!self.displayLayer.readyForMoreMediaData) {
		if (isIDR) {
			self.pendingIDRData = sampleData;
			self.pendingIDRTimestamp = timestamp;
			[self requestMediaReadyForPendingIDR];
		} else {
			AirReceiverLog(@"Video P frame dropped: AVSampleBufferDisplayLayer is not ready");
		}
		return;
	}

	CMBlockBufferRef blockBuffer = NULL;
	OSStatus status = CMBlockBufferCreateWithMemoryBlock(
		kCFAllocatorDefault, NULL, sampleData.length, kCFAllocatorDefault, NULL,
		0, sampleData.length, 0, &blockBuffer);
	AirReceiverLog(@"CMBlockBufferCreateWithMemoryBlock OSStatus=%d", (int)status);
	if (status == noErr) {
		status = CMBlockBufferReplaceDataBytes(sampleData.bytes, blockBuffer, 0, sampleData.length);
		AirReceiverLog(@"CMBlockBufferReplaceDataBytes OSStatus=%d", (int)status);
	}
	if (status != noErr) {
		AirReceiverLog(@"ERR | Video block buffer creation failed: OSStatus=%d", (int)status);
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
	status = CMSampleBufferCreate(kCFAllocatorDefault, blockBuffer, true,
								  NULL, NULL, self->_formatDescription,
								  1, 1, &timing, 1, &sampleSize, &sampleBuffer);
	AirReceiverLog(@"CMSampleBufferCreate OSStatus=%d", (int)status);
	CFRelease(blockBuffer);
	if (status != noErr || !sampleBuffer) {
		AirReceiverLog(@"ERR | CMSampleBufferCreate failed: OSStatus=%d", (int)status);
		return;
	}
	status = CMSampleBufferMakeDataReady(sampleBuffer);
	if (status != noErr) {
		AirReceiverLog(@"ERR | CMSampleBufferMakeDataReady failed: OSStatus=%d", (int)status);
		CFRelease(sampleBuffer);
		return;
	}

	CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
	if (attachments && CFArrayGetCount(attachments) > 0) {
		CFMutableDictionaryRef attachment =
			(CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
		CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
		CFDictionarySetValue(attachment, kCMSampleAttachmentKey_NotSync,
							 isIDR ? kCFBooleanFalse : kCFBooleanTrue);
	}
	if (self.displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
		NSError *layerError = self.displayLayer.error;
		AirPlayVideoDiagnosticsSetLayerStatus(self.displayLayer.status, layerError);
		AirReceiverLog(@"ERR | AVSampleBufferDisplayLayer failed before enqueue: status=%ld error=%@",
					   (long)self.displayLayer.status, layerError);
		[self.displayLayer flush];
	}
	[self.displayLayer enqueueSampleBuffer:sampleBuffer];
	AirPlayVideoDiagnosticsRecordEnqueued(self.displayLayer.status);
	CFRelease(sampleBuffer);
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoEnqueuedNotification
														object:self];
	[self refreshDisplayStatus];
}

- (void)refreshDisplayStatus {
	if (![NSThread isMainThread]) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self refreshDisplayStatus];
		});
		return;
	}
	AVQueuedSampleBufferRenderingStatus status = self.displayLayer.status;
	NSError *layerError = self.displayLayer.error;
	AirPlayVideoDiagnosticsSetLayerStatus(status, layerError);
	if (status == AVQueuedSampleBufferRenderingStatusFailed) {
		AirReceiverLog(@"ERR | AVSampleBufferDisplayLayer status=failed (%ld), error=%@",
					   (long)status, layerError ?: @"(no NSError)");
		[self.displayLayer flush];
		return;
	}
	if (status == AVQueuedSampleBufferRenderingStatusRendering && !_didLogFirstFrameDisplayed) {
		_didLogFirstFrameDisplayed = YES;
		AirReceiverLog(@"video: first frame displayed (layer status=Rendering)");
	}
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoStatsNotification
														object:self
													  userInfo:AirPlayVideoDiagnosticsSnapshot()];
}

- (void)reset {
	dispatch_async(dispatch_get_main_queue(), ^{
		[self.displayLayer stopRequestingMediaData];
		self.waitingForMediaReady = NO;
		self.pendingIDRData = nil;
		[self.displayLayer flush];
		if (self->_formatDescription) {
			CFRelease(self->_formatDescription);
			self->_formatDescription = NULL;
		}
		self->_didLogFirstFrameDisplayed = NO;
		AirPlayVideoDiagnosticsSetLayerStatus(self.displayLayer.status, self.displayLayer.error);
	});
}

- (void)dealloc {
	if (_formatDescription) {
		CFRelease(_formatDescription);
	}
}

@end
