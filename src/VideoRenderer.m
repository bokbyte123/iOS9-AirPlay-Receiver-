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
@property (nonatomic, strong) dispatch_queue_t enqueueQueue;
@property (nonatomic, strong) NSMutableArray *pendingFrames;
@property (nonatomic, strong) NSData *latestSPS;
@property (nonatomic, strong) NSData *latestPPS;
@property (nonatomic, assign) BOOL waitingForMediaReady;
@property (nonatomic, assign) BOOL needsIDR;
@property (nonatomic, assign) BOOL layerWasFailed;
@property (nonatomic, assign) NSTimeInterval dropStartTime;
- (void)enqueueReadyFrames;
- (void)requestMediaWhenReady;
- (void)discardStaleFramesUntilIDR;
- (void)handleLayerFailure;
- (void)markNeedsIDRAfterDrop:(NSUInteger)count reason:(NSString *)reason;
@end

@interface VideoRendererFrame : NSObject
@property (nonatomic, strong) NSData *data;
@property (nonatomic, assign) uint64_t timestamp;
@property (nonatomic, assign) NSTimeInterval receivedAt;
@property (nonatomic, assign) BOOL isIDR;
@end

@implementation VideoRendererFrame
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
	BOOL _didPostFirstEnqueued;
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
		dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(
			DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
		_enqueueQueue = dispatch_queue_create("com.user.airreceiver9.video.enqueue", attributes);
		_pendingFrames = [NSMutableArray arrayWithCapacity:3];
		_needsIDR = YES;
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
	dispatch_async(self.enqueueQueue, ^{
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
		self.latestSPS = spsCopy;
		self.latestPPS = ppsCopy;
		self.layerWasFailed = NO;
		AirReceiverLog(@"H.264 format ready: SPS %lu bytes, PPS %lu bytes",
					   (unsigned long)spsCopy.length, (unsigned long)ppsCopy.length);
		[self requestMediaWhenReady];
	});
}

- (void)displayAVCCData:(NSData *)data presentationTimeNanoseconds:(uint64_t)timestamp
			  receivedAt:(NSTimeInterval)receivedAt {
	NSData *sampleData = [data copy];
	BOOL isIDR = VideoRendererDataContainsIDR(sampleData);
	dispatch_async(self.enqueueQueue, ^{
		if (!self->_formatDescription) {
			AirPlayVideoDiagnosticsRecordDrop(1);
			AirReceiverLog(@"Video frame dropped: H.264 format is not ready");
			return;
		}
		if (self.needsIDR && !isIDR) {
			AirPlayVideoDiagnosticsRecordDrop(1);
			AirPlayVideoDiagnosticsSetQueueDepth(self.pendingFrames.count);
			return;
		}
		if (isIDR && self.needsIDR) {
			NSTimeInterval recovery = self.dropStartTime > 0
				? NSProcessInfo.processInfo.systemUptime - self.dropStartTime : 0;
			AirReceiverLog(@"Video recovered at IDR after %.3f s", recovery);
			self.needsIDR = NO;
			self.dropStartTime = 0;
		}
		VideoRendererFrame *frame = [[VideoRendererFrame alloc] init];
		frame.data = sampleData;
		frame.timestamp = timestamp;
		frame.receivedAt = receivedAt;
		frame.isIDR = isIDR;
		[self.pendingFrames addObject:frame];
		if (self.pendingFrames.count > 3) {
			[self discardStaleFramesUntilIDR];
		}
		AirPlayVideoDiagnosticsSetQueueDepth(self.pendingFrames.count);
		[self requestMediaWhenReady];
	});
}

- (void)discardStaleFramesUntilIDR {
	NSInteger newestIDR = -1;
	for (NSUInteger index = 0; index < self.pendingFrames.count; index++) {
		if (((VideoRendererFrame *)self.pendingFrames[index]).isIDR) {
			newestIDR = (NSInteger)index;
		}
	}
	NSUInteger dropped = self.pendingFrames.count;
	if (newestIDR >= 0 && self.pendingFrames.count - (NSUInteger)newestIDR <= 3) {
		[self.pendingFrames removeObjectsInRange:NSMakeRange(0, (NSUInteger)newestIDR)];
		dropped = (NSUInteger)newestIDR;
		self.needsIDR = NO;
	} else {
		[self.pendingFrames removeAllObjects];
		self.needsIDR = YES;
		self.dropStartTime = NSProcessInfo.processInfo.systemUptime;
	}
	if (dropped) {
		AirPlayVideoDiagnosticsRecordDrop(dropped);
		AirReceiverLog(@"drop until IDR: discarded %lu queued frames", (unsigned long)dropped);
	}
	AirPlayVideoDiagnosticsSetQueueDepth(self.pendingFrames.count);
}

- (void)requestMediaWhenReady {
	if (self.waitingForMediaReady) {
		return;
	}
	self.waitingForMediaReady = YES;
	__weak VideoRenderer *weakSelf = self;
	[self.displayLayer requestMediaDataWhenReadyOnQueue:self.enqueueQueue usingBlock:^{
		[weakSelf enqueueReadyFrames];
	}];
}

- (void)enqueueReadyFrames {
	while (self.displayLayer.readyForMoreMediaData && self.pendingFrames.count > 0 &&
		   self->_formatDescription) {
		VideoRendererFrame *frame = self.pendingFrames.firstObject;
		[self.pendingFrames removeObjectAtIndex:0];
		AirPlayVideoDiagnosticsSetQueueDepth(self.pendingFrames.count);
		[self enqueueFrame:frame];
	}
	if (self.pendingFrames.count == 0) {
		[self.displayLayer stopRequestingMediaData];
		self.waitingForMediaReady = NO;
	}
}

- (void)enqueueFrame:(VideoRendererFrame *)frame {
	NSData *sampleData = frame.data;
	CMBlockBufferRef blockBuffer = NULL;
	OSStatus status = CMBlockBufferCreateWithMemoryBlock(
		kCFAllocatorDefault, NULL, sampleData.length, kCFAllocatorDefault, NULL,
		0, sampleData.length, 0, &blockBuffer);
	if (status == noErr) {
		status = CMBlockBufferReplaceDataBytes(sampleData.bytes, blockBuffer, 0, sampleData.length);
	}
	if (status != noErr) {
		AirReceiverLog(@"ERR | Video block buffer creation failed: OSStatus=%d", (int)status);
		[self markNeedsIDRAfterDrop:1 reason:@"block buffer creation failed"];
		if (blockBuffer) {
			CFRelease(blockBuffer);
		}
		return;
	}

	CMTime presentationTime = CMTimeMake((int64_t)frame.timestamp, 1000000000);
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
	CFRelease(blockBuffer);
	if (status != noErr || !sampleBuffer) {
		AirReceiverLog(@"ERR | CMSampleBufferCreate failed: OSStatus=%d", (int)status);
		[self markNeedsIDRAfterDrop:1 reason:@"sample buffer creation failed"];
		return;
	}
	status = CMSampleBufferMakeDataReady(sampleBuffer);
	if (status != noErr) {
		AirReceiverLog(@"ERR | CMSampleBufferMakeDataReady failed: OSStatus=%d", (int)status);
		[self markNeedsIDRAfterDrop:1 reason:@"sample data readiness failed"];
		CFRelease(sampleBuffer);
		return;
	}

	CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
	if (attachments && CFArrayGetCount(attachments) > 0) {
		CFMutableDictionaryRef attachment =
			(CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
		CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
		if (frame.isIDR) {
			CFDictionaryRemoveValue(attachment, kCMSampleAttachmentKey_NotSync);
			CFDictionaryRemoveValue(attachment, kCMSampleAttachmentKey_DependsOnOthers);
		} else {
			CFDictionarySetValue(attachment, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
			CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanTrue);
		}
	}
	if (self.displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
		[self handleLayerFailure];
		AirPlayVideoDiagnosticsRecordDrop(1);
		CFRelease(sampleBuffer);
		return;
	}
	[self.displayLayer enqueueSampleBuffer:sampleBuffer];
	AirPlayVideoDiagnosticsRecordEnqueued(self.displayLayer.status, frame.receivedAt);
	CFRelease(sampleBuffer);
	if (!_didPostFirstEnqueued) {
		_didPostFirstEnqueued = YES;
		[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoEnqueuedNotification
																object:self];
	}
	if (self.displayLayer.status == AVQueuedSampleBufferRenderingStatusRendering &&
		!_didLogFirstFrameDisplayed) {
		_didLogFirstFrameDisplayed = YES;
		AirReceiverLog(@"video: first frame displayed (layer status=Rendering)");
	}
}

- (void)refreshDisplayStatus {
	dispatch_async(self.enqueueQueue, ^{
		AVQueuedSampleBufferRenderingStatus status = self.displayLayer.status;
		NSError *layerError = self.displayLayer.error;
		AirPlayVideoDiagnosticsSetLayerStatus(status, layerError);
		if (status == AVQueuedSampleBufferRenderingStatusFailed) {
			[self handleLayerFailure];
		} else if (status == AVQueuedSampleBufferRenderingStatusRendering &&
				   !self->_didLogFirstFrameDisplayed) {
			self->_didLogFirstFrameDisplayed = YES;
			AirReceiverLog(@"video: first frame displayed (layer status=Rendering)");
		}
		[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoStatsNotification
																object:self
																userInfo:AirPlayVideoDiagnosticsSnapshot()];
	});
}

- (void)handleLayerFailure {
	NSError *layerError = self.displayLayer.error;
	AirPlayVideoDiagnosticsSetLayerStatus(self.displayLayer.status, layerError);
	if (self.layerWasFailed) {
		return;
	}
	self.layerWasFailed = YES;
	AirReceiverLog(@"ERR | AVSampleBufferDisplayLayer failed: status=%ld error=%@ userInfo=%@",
				   (long)self.displayLayer.status,
				   layerError.description ?: @"(no NSError)",
				   layerError.userInfo ?: @{});
	[self.displayLayer flushAndRemoveImage];
	AirReceiverLog(@"drop until IDR: layer failed; waiting for a clean reference chain");
	AirPlayVideoDiagnosticsRecordDrop(self.pendingFrames.count);
	[self.pendingFrames removeAllObjects];
	AirPlayVideoDiagnosticsSetQueueDepth(0);
	self.needsIDR = YES;
	self.dropStartTime = NSProcessInfo.processInfo.systemUptime;
	if (self.latestSPS.length && self.latestPPS.length) {
		const uint8_t *parameterSets[] = { self.latestSPS.bytes, self.latestPPS.bytes };
		size_t parameterSetSizes[] = { self.latestSPS.length, self.latestPPS.length };
		CMVideoFormatDescriptionRef description = NULL;
		OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
			kCFAllocatorDefault, 2, parameterSets, parameterSetSizes, 4, &description);
		AirReceiverLog(@"Layer recovery format recreation OSStatus=%d", (int)status);
		if (status == noErr && description) {
			if (self->_formatDescription) CFRelease(self->_formatDescription);
			self->_formatDescription = description;
		}
	}
}

- (void)markNeedsIDRAfterDrop:(NSUInteger)count reason:(NSString *)reason {
	AirPlayVideoDiagnosticsRecordDrop(count + self.pendingFrames.count);
	[self.pendingFrames removeAllObjects];
	AirPlayVideoDiagnosticsSetQueueDepth(0);
	self.needsIDR = YES;
	self.dropStartTime = NSProcessInfo.processInfo.systemUptime;
	AirReceiverLog(@"drop until IDR: %@; waiting for a clean reference chain", reason);
}

- (void)reset {
	dispatch_async(self.enqueueQueue, ^{
		[self.displayLayer stopRequestingMediaData];
		self.waitingForMediaReady = NO;
		[self.pendingFrames removeAllObjects];
		AirPlayVideoDiagnosticsSetQueueDepth(0);
		[self.displayLayer flushAndRemoveImage];
		if (self->_formatDescription) {
			CFRelease(self->_formatDescription);
			self->_formatDescription = NULL;
		}
		self.latestSPS = nil;
		self.latestPPS = nil;
		self.needsIDR = YES;
		self.layerWasFailed = NO;
		self->_didLogFirstFrameDisplayed = NO;
		self->_didPostFirstEnqueued = NO;
		AirPlayVideoDiagnosticsSetLayerStatus(self.displayLayer.status, self.displayLayer.error);
	});
}

- (void)setAspectFillEnabled:(BOOL)enabled {
	dispatch_async(dispatch_get_main_queue(), ^{
		self.displayLayer.videoGravity = enabled
			? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;
	});
}

- (void)dealloc {
	if (_formatDescription) {
		CFRelease(_formatDescription);
	}
}

@end
