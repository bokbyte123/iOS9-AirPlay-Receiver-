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

void AirPlayVideoDiagnosticsRecordDecode(BOOL valid) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		if (valid) {
			AirPlayVideoDecodedPacketCount++;
		} else {
			AirPlayVideoNALFailureCount++;
		}
	}
}

void AirPlayVideoDiagnosticsRecordEnqueued(NSInteger layerStatus) {
	@synchronized (AirPlayVideoDiagnosticsLock()) {
		AirPlayVideoEnqueuedFrameCount++;
		AirPlayVideoLayerStatus = layerStatus;
		AirPlayVideoLayerError = @"none";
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
		return @{
			@"pkts": @(AirPlayVideoPacketCount),
			@"video": @(AirPlayVideoDataPacketCount),
			@"codec": @(AirPlayVideoCodecPacketCount),
			@"heartbeat": @(AirPlayVideoHeartbeatPacketCount),
			@"other": @(AirPlayVideoOtherPacketCount),
			@"decOK": @(AirPlayVideoDecodedPacketCount),
			@"nalErr": @(AirPlayVideoNALFailureCount),
			@"enq": @(AirPlayVideoEnqueuedFrameCount),
			@"layerStatus": @(AirPlayVideoLayerStatus),
			@"err": AirPlayVideoLayerError ?: @"none"
		};
	}
}
