#import "AirPlayVideoDiagnostics.h"

static NSObject *AirPlayVideoDiagnosticsLock(void) {
	static NSObject *lock;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		lock = [[NSObject alloc] init];
	});
	return lock;
}

static uint64_t AirPlayVideoPacketCount;
static uint64_t AirPlayVideoDataPacketCount;
static uint64_t AirPlayVideoCodecPacketCount;
static uint64_t AirPlayVideoHeartbeatPacketCount;
static uint64_t AirPlayVideoOtherPacketCount;
static uint64_t AirPlayVideoDecodedPacketCount;
static uint64_t AirPlayVideoNALFailureCount;
static uint64_t AirPlayVideoEnqueuedFrameCount;
static uint64_t AirPlayVideoWindowInputCount;
static uint64_t AirPlayVideoWindowOutputCount;
static uint64_t AirPlayVideoWindowBytes;
static uint64_t AirPlayVideoWindowDrops;
static double AirPlayVideoWindowLatencyTotal;
static double AirPlayVideoWindowLatencyMaximum;
static double AirPlayVideoWindowMainStallMaximum;
static NSUInteger AirPlayVideoQueueDepth;
static NSUInteger AirPlayVideoWidth;
static NSUInteger AirPlayVideoHeight;
static uint8_t AirPlayVideoProfile;
static uint8_t AirPlayVideoLevel;
static NSString *AirPlayVideoDisplayProfile = @"A";
static NSTimeInterval AirPlayVideoLastFeedback;
static NSInteger AirPlayVideoLayerStatus = -1;
static NSString *AirPlayVideoLayerError = @"none";

void AirPlayVideoDiagnosticsReset(void) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoPacketCount = 0;
		AirPlayVideoDataPacketCount = 0;
		AirPlayVideoCodecPacketCount = 0;
		AirPlayVideoHeartbeatPacketCount = 0;
		AirPlayVideoOtherPacketCount = 0;
		AirPlayVideoDecodedPacketCount = 0;
		AirPlayVideoNALFailureCount = 0;
		AirPlayVideoEnqueuedFrameCount = 0;
		AirPlayVideoWindowInputCount = 0;
		AirPlayVideoWindowOutputCount = 0;
		AirPlayVideoWindowBytes = 0;
		AirPlayVideoWindowDrops = 0;
		AirPlayVideoWindowLatencyTotal = 0;
		AirPlayVideoWindowLatencyMaximum = 0;
		AirPlayVideoWindowMainStallMaximum = 0;
		AirPlayVideoQueueDepth = 0;
		AirPlayVideoWidth = 0;
		AirPlayVideoHeight = 0;
		AirPlayVideoProfile = 0;
		AirPlayVideoLevel = 0;
		AirPlayVideoDisplayProfile = @"A";
		AirPlayVideoLastFeedback = 0;
		AirPlayVideoLayerStatus = -1;
		AirPlayVideoLayerError = @"none";
	}
}

void AirPlayVideoDiagnosticsRecordPacket(uint8_t type) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoPacketCount++;
		switch (type) {
			case 0x00: AirPlayVideoDataPacketCount++; break;
			case 0x01: AirPlayVideoCodecPacketCount++; break;
			case 0x02:
			case 0x05: AirPlayVideoHeartbeatPacketCount++; break;
			default: AirPlayVideoOtherPacketCount++; break;
		}
	}
}

void AirPlayVideoDiagnosticsRecordVideoInput(NSUInteger bytes) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoWindowInputCount++;
		AirPlayVideoWindowBytes += bytes;
	}
}

void AirPlayVideoDiagnosticsRecordDecode(BOOL valid) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		if (valid) {
			AirPlayVideoDecodedPacketCount++;
		} else {
			AirPlayVideoNALFailureCount++;
		}
	}
}

void AirPlayVideoDiagnosticsRecordEnqueued(NSInteger layerStatus, NSTimeInterval receivedAt) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoEnqueuedFrameCount++;
		AirPlayVideoWindowOutputCount++;
		double latency = MAX(0, NSProcessInfo.processInfo.systemUptime - receivedAt) * 1000.0;
		AirPlayVideoWindowLatencyTotal += latency;
		AirPlayVideoWindowLatencyMaximum = MAX(AirPlayVideoWindowLatencyMaximum, latency);
		AirPlayVideoLayerStatus = layerStatus;
		AirPlayVideoLayerError = @"none";
	}
}

void AirPlayVideoDiagnosticsRecordDrop(NSUInteger count) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoWindowDrops += count;
	}
}

void AirPlayVideoDiagnosticsSetQueueDepth(NSUInteger count) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoQueueDepth = count;
	}
}

void AirPlayVideoDiagnosticsRecordMainStall(double milliseconds) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoWindowMainStallMaximum = MAX(AirPlayVideoWindowMainStallMaximum, milliseconds);
	}
}

void AirPlayVideoDiagnosticsRecordFeedback(void) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoLastFeedback = NSProcessInfo.processInfo.systemUptime;
	}
}

void AirPlayVideoDiagnosticsSetDisplayProfile(NSString *name) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoDisplayProfile = [name copy] ?: @"A";
	}
}

void AirPlayVideoDiagnosticsSetFormat(NSUInteger width, NSUInteger height,
										 uint8_t profile, uint8_t level) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoWidth = width;
		AirPlayVideoHeight = height;
		AirPlayVideoProfile = profile;
		AirPlayVideoLevel = level;
	}
}

void AirPlayVideoDiagnosticsSetLayerStatus(NSInteger layerStatus, NSError *error) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoLayerStatus = layerStatus;
		AirPlayVideoLayerError = error ? error.description : @"none";
	}
}

NSDictionary<NSString *, id> *AirPlayVideoDiagnosticsSnapshot(void) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
		NSDictionary *snapshot = @{
			@"pkts": @(AirPlayVideoPacketCount),
			@"video": @(AirPlayVideoDataPacketCount),
			@"codec": @(AirPlayVideoCodecPacketCount),
			@"heartbeat": @(AirPlayVideoHeartbeatPacketCount),
			@"other": @(AirPlayVideoOtherPacketCount),
			@"decOK": @(AirPlayVideoDecodedPacketCount),
			@"nalErr": @(AirPlayVideoNALFailureCount),
			@"enq": @(AirPlayVideoEnqueuedFrameCount),
			@"inFPS": @(AirPlayVideoWindowInputCount),
			@"outFPS": @(AirPlayVideoWindowOutputCount),
			@"kbps": @(AirPlayVideoWindowBytes * 8 / 1000),
			@"latAvg": @(AirPlayVideoWindowOutputCount
				? AirPlayVideoWindowLatencyTotal / AirPlayVideoWindowOutputCount : 0),
			@"latMax": @(AirPlayVideoWindowLatencyMaximum),
			@"queue": @(AirPlayVideoQueueDepth),
			@"drop": @(AirPlayVideoWindowDrops),
			@"mainStall": @(AirPlayVideoWindowMainStallMaximum),
			@"fbGap": @(AirPlayVideoLastFeedback > 0 ? now - AirPlayVideoLastFeedback : -1),
			@"width": @(AirPlayVideoWidth),
			@"height": @(AirPlayVideoHeight),
			@"profile": @(AirPlayVideoProfile),
			@"level": @(AirPlayVideoLevel),
			@"displayProfile": AirPlayVideoDisplayProfile ?: @"A",
			@"layerStatus": @(AirPlayVideoLayerStatus),
			@"err": AirPlayVideoLayerError ?: @"none"
		};
		AirPlayVideoWindowInputCount = 0;
		AirPlayVideoWindowOutputCount = 0;
		AirPlayVideoWindowBytes = 0;
		AirPlayVideoWindowDrops = 0;
		AirPlayVideoWindowLatencyTotal = 0;
		AirPlayVideoWindowLatencyMaximum = 0;
		AirPlayVideoWindowMainStallMaximum = 0;
		return snapshot;
	}
}
