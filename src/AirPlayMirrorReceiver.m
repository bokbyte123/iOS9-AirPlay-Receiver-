#import "AirPlayMirrorReceiver.h"
#import "AirPlayMirrorProtocol.h"
#import "AirReceiverLog.h"
#import "AirPlayVideoDiagnostics.h"
#import "AirPlayDisplayProfile.h"
#import "AirPlayH264SPSParser.h"
#import "VideoRenderer.h"
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <stdint.h>
#import <stdio.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

static const size_t AirPlayMirrorHeaderLength = 128;
static const size_t AirPlayMirrorMaximumPayloadLength = 8 * 1024 * 1024;
static const uint32_t AirPlayNTPToUnixEpoch = 2208988800U;

@interface AirPlayMirrorDecryptCandidate : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) CCCryptorRef cryptor;
@property (nonatomic, strong) NSMutableArray *pendingPackets;
@property (nonatomic, assign) NSUInteger validPacketCount;
@end

@implementation AirPlayMirrorDecryptCandidate

- (void)dealloc {
	if (_cryptor) {
		CCCryptorRelease(_cryptor);
	}
}

@end

@interface AirPlayMirrorPacketBuffer : NSObject
@property (nonatomic, strong) NSMutableData *payload;
@property (nonatomic, assign) uint8_t type;
@property (nonatomic, assign) uint64_t timestamp;
@property (nonatomic, assign) NSTimeInterval receivedAt;
@end

@implementation AirPlayMirrorPacketBuffer
- (instancetype)init {
	self = [super init];
	if (self) {
		_payload = [NSMutableData dataWithLength:64 * 1024];
	}
	return self;
}
@end

typedef struct {
	const uint8_t *bytes;
	size_t bitCount;
	size_t offset;
} AirPlayH264BitReader;

static BOOL AirPlayH264ReadBits(AirPlayH264BitReader *reader, unsigned int count, uint32_t *value) {
	if (count > 32 || reader->offset + count > reader->bitCount) {
		return NO;
	}
	uint32_t result = 0;
	for (unsigned int index = 0; index < count; index++) {
		size_t bitOffset = reader->offset++;
		result = (result << 1) | ((reader->bytes[bitOffset / 8] >> (7 - bitOffset % 8)) & 1);
	}
	*value = result;
	return YES;
}

static BOOL AirPlayH264ReadUE(AirPlayH264BitReader *reader, uint32_t *value) {
	unsigned int leadingZeroBits = 0;
	uint32_t bit = 0;
	while (leadingZeroBits < 32) {
		if (!AirPlayH264ReadBits(reader, 1, &bit)) {
			return NO;
		}
		if (bit) {
			break;
		}
		leadingZeroBits++;
	}
	if (leadingZeroBits == 32) {
		return NO;
	}
	uint32_t suffix = 0;
	if (leadingZeroBits && !AirPlayH264ReadBits(reader, leadingZeroBits, &suffix)) {
		return NO;
	}
	*value = ((1U << leadingZeroBits) - 1U) + suffix;
	return YES;
}

static BOOL AirPlayH264ReadSE(AirPlayH264BitReader *reader, int32_t *value) {
	uint32_t code = 0;
	if (!AirPlayH264ReadUE(reader, &code)) {
		return NO;
	}
	*value = (code & 1) ? (int32_t)((code + 1) / 2) : -(int32_t)(code / 2);
	return YES;
}

static BOOL AirPlayH264SkipScalingList(AirPlayH264BitReader *reader, unsigned int size) {
	int32_t lastScale = 8;
	int32_t nextScale = 8;
	for (unsigned int index = 0; index < size; index++) {
		if (nextScale != 0) {
			int32_t deltaScale = 0;
			if (!AirPlayH264ReadSE(reader, &deltaScale)) {
				return NO;
			}
			nextScale = (lastScale + deltaScale + 256) % 256;
		}
		lastScale = nextScale == 0 ? lastScale : nextScale;
	}
	return YES;
}

static BOOL AirPlayH264ParseSPS(NSData *sps, NSUInteger *width, NSUInteger *height,
								uint8_t *profile, uint8_t *level) {
	if (sps.length < 4) {
		return NO;
	}
	const uint8_t *source = sps.bytes;
	*profile = source[1];
	*level = source[3];
	NSMutableData *rbsp = [NSMutableData dataWithCapacity:sps.length - 1];
	NSUInteger zeroCount = 0;
	for (NSUInteger index = 1; index < sps.length; index++) {
		uint8_t byte = source[index];
		if (zeroCount >= 2 && byte == 3) {
			zeroCount = 0;
			continue;
		}
		[rbsp appendBytes:&byte length:1];
		zeroCount = byte == 0 ? zeroCount + 1 : 0;
	}
	AirPlayH264BitReader reader = { rbsp.bytes, rbsp.length * 8, 0 };
	uint32_t ignored = 0;
	uint32_t chromaFormat = 1;
	BOOL separateColourPlane = NO;
	if (!AirPlayH264ReadBits(&reader, 8, &ignored) ||
		!AirPlayH264ReadBits(&reader, 8, &ignored) ||
		!AirPlayH264ReadBits(&reader, 8, &ignored) ||
		!AirPlayH264ReadUE(&reader, &ignored)) {
		return NO;
	}
	switch (*profile) {
		case 100: case 110: case 122: case 244: case 44: case 83: case 86:
		case 118: case 128: case 138: case 139: case 134: case 135:
			if (!AirPlayH264ReadUE(&reader, &chromaFormat) || chromaFormat > 3) return NO;
			if (chromaFormat == 3) {
				if (!AirPlayH264ReadBits(&reader, 1, &ignored)) return NO;
				separateColourPlane = ignored != 0;
			}
			if (!AirPlayH264ReadUE(&reader, &ignored) || !AirPlayH264ReadUE(&reader, &ignored) ||
				!AirPlayH264ReadBits(&reader, 1, &ignored) || !AirPlayH264ReadBits(&reader, 1, &ignored)) return NO;
			if (ignored) {
				unsigned int listCount = chromaFormat == 3 ? 12 : 8;
				for (unsigned int index = 0; index < listCount; index++) {
					uint32_t present = 0;
					if (!AirPlayH264ReadBits(&reader, 1, &present)) return NO;
					if (present && !AirPlayH264SkipScalingList(&reader, index < 6 ? 16 : 64)) return NO;
				}
			}
			break;
	}
	if (!AirPlayH264ReadUE(&reader, &ignored) || !AirPlayH264ReadUE(&reader, &ignored)) return NO;
	uint32_t picOrderCountType = 0;
	if (!AirPlayH264ReadUE(&reader, &picOrderCountType)) return NO;
	if (picOrderCountType == 0) {
		if (!AirPlayH264ReadUE(&reader, &ignored)) return NO;
	} else if (picOrderCountType == 1) {
		int32_t signedValue = 0;
		uint32_t cycleCount = 0;
		if (!AirPlayH264ReadBits(&reader, 1, &ignored) ||
			!AirPlayH264ReadSE(&reader, &signedValue) || !AirPlayH264ReadSE(&reader, &signedValue) ||
			!AirPlayH264ReadUE(&reader, &cycleCount) || cycleCount > 255) return NO;
		for (uint32_t index = 0; index < cycleCount; index++) {
			if (!AirPlayH264ReadSE(&reader, &signedValue)) return NO;
		}
	} else if (picOrderCountType > 2) {
		return NO;
	}
	uint32_t widthInMbsMinus1 = 0, heightInMapUnitsMinus1 = 0;
	uint32_t frameMbsOnly = 0, cropping = 0;
	if (!AirPlayH264ReadUE(&reader, &ignored) || !AirPlayH264ReadBits(&reader, 1, &ignored) ||
		!AirPlayH264ReadUE(&reader, &widthInMbsMinus1) ||
		!AirPlayH264ReadUE(&reader, &heightInMapUnitsMinus1) ||
		!AirPlayH264ReadBits(&reader, 1, &frameMbsOnly)) return NO;
	if (!frameMbsOnly && !AirPlayH264ReadBits(&reader, 1, &ignored)) return NO;
	if (!AirPlayH264ReadBits(&reader, 1, &ignored) || !AirPlayH264ReadBits(&reader, 1, &cropping)) return NO;
	uint32_t cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0;
	if (cropping && (!AirPlayH264ReadUE(&reader, &cropLeft) ||
		!AirPlayH264ReadUE(&reader, &cropRight) || !AirPlayH264ReadUE(&reader, &cropTop) ||
		!AirPlayH264ReadUE(&reader, &cropBottom))) return NO;
	uint32_t chromaArrayType = separateColourPlane ? 0 : chromaFormat;
	uint32_t cropUnitX = chromaArrayType == 0 || chromaArrayType == 3 ? 1 : 2;
	uint32_t cropUnitY = (chromaArrayType == 0 ? 2 : (chromaArrayType == 1 ? 2 : 1)) *
		(2 - frameMbsOnly);
	uint64_t codedWidth = ((uint64_t)widthInMbsMinus1 + 1) * 16;
	uint64_t codedHeight = (2 - frameMbsOnly) * ((uint64_t)heightInMapUnitsMinus1 + 1) * 16;
	uint64_t horizontalCrop = (uint64_t)(cropLeft + cropRight) * cropUnitX;
	uint64_t verticalCrop = (uint64_t)(cropTop + cropBottom) * cropUnitY;
	if (codedWidth <= horizontalCrop || codedHeight <= verticalCrop) return NO;
	*width = (NSUInteger)(codedWidth - horizontalCrop);
	*height = (NSUInteger)(codedHeight - verticalCrop);
	return YES;
}

static uint64_t AirPlayMirrorTimestampNanoseconds(uint64_t timestamp) {
	uint64_t seconds = timestamp >> 32;
	if (seconds >= AirPlayNTPToUnixEpoch) {
		seconds -= AirPlayNTPToUnixEpoch;
	}
	uint64_t fraction = timestamp & 0xffffffffU;
	return seconds * 1000000000ULL + ((fraction * 1000000000ULL) >> 32);
}

static NSData *AirPlayMirrorDigest(NSData *data, BOOL useSHA512) {
	if (useSHA512) {
		uint8_t digest[CC_SHA512_DIGEST_LENGTH] = {0};
		if (!CC_SHA512(data.bytes, (CC_LONG)data.length, digest)) {
			return nil;
		}
		return [NSData dataWithBytes:digest length:sizeof(digest)];
	}
	uint8_t digest[CC_SHA256_DIGEST_LENGTH] = {0};
	if (!CC_SHA256(data.bytes, (CC_LONG)data.length, digest)) {
		return nil;
	}
	return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static NSData *AirPlayMirrorFirstAESBlock(NSData *digest) {
	if (digest.length < kCCKeySizeAES128) {
		return nil;
	}
	return [digest subdataWithRange:NSMakeRange(0, kCCKeySizeAES128)];
}

static AirPlayMirrorDecryptCandidate *AirPlayMirrorCreateCandidate(
	NSData *rawAESKey, NSData *ecdhSecret, uint64_t streamConnectionID,
	BOOL useSHA512, BOOL mixECDH) {
	NSMutableData *audioKeyMaterial = [NSMutableData dataWithData:rawAESKey];
	if (mixECDH) {
		[audioKeyMaterial appendData:ecdhSecret];
	}
	NSData *audioDigest = mixECDH ? AirPlayMirrorDigest(audioKeyMaterial, useSHA512) : rawAESKey;
	NSData *audioKey = AirPlayMirrorFirstAESBlock(audioDigest);
	if (!audioKey) {
		return nil;
	}

	char keyLabel[64] = {0};
	char ivLabel[64] = {0};
	snprintf(keyLabel, sizeof(keyLabel), "AirPlayStreamKey%llu",
			 (unsigned long long)streamConnectionID);
	snprintf(ivLabel, sizeof(ivLabel), "AirPlayStreamIV%llu",
			 (unsigned long long)streamConnectionID);
	NSMutableData *keyMaterial = [NSMutableData dataWithBytes:keyLabel length:strlen(keyLabel)];
	[keyMaterial appendData:audioKey];
	NSMutableData *ivMaterial = [NSMutableData dataWithBytes:ivLabel length:strlen(ivLabel)];
	[ivMaterial appendData:audioKey];
	NSData *keyDigest = AirPlayMirrorDigest(keyMaterial, useSHA512);
	NSData *ivDigest = AirPlayMirrorDigest(ivMaterial, useSHA512);
	NSData *aesKey = AirPlayMirrorFirstAESBlock(keyDigest);
	NSData *aesIV = AirPlayMirrorFirstAESBlock(ivDigest);
	if (!aesKey || !aesIV) {
		return nil;
	}

	AirPlayMirrorDecryptCandidate *candidate = [[AirPlayMirrorDecryptCandidate alloc] init];
	candidate.name = [NSString stringWithFormat:@"%@%@", useSHA512 ? @"SHA-512" : @"SHA-256",
		mixECDH ? @"+ecdh_secret" : @" (raw key)"];
	candidate.pendingPackets = [NSMutableArray arrayWithCapacity:3];
	CCCryptorRef cryptor = NULL;
	CCCryptorStatus status = CCCryptorCreateWithMode(
		kCCDecrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, aesIV.bytes,
		aesKey.bytes, kCCKeySizeAES128, NULL, 0, 0, kCCModeOptionCTR_BE,
		&cryptor);
	if (status != kCCSuccess) {
		AirReceiverLog(@"ERR | Mirror %@ AES-CTR setup failed: %d", candidate.name, (int)status);
		return nil;
	}
	candidate.cryptor = cryptor;
	return candidate;
}

static BOOL AirPlayMirrorIsValidAVCCVideoPacket(NSData *packet) {
	const uint8_t *bytes = packet.bytes;
	size_t offset = 0;
	NSUInteger nalCount = 0;
	while (offset < packet.length) {
		if (packet.length - offset < 4) {
			return NO;
		}
		uint32_t nalLength = AirPlayMirrorReadUInt32BE(bytes + offset);
		offset += 4;
		if (nalLength == 0 || nalLength > packet.length - offset) {
			return NO;
		}
		uint8_t nalHeader = bytes[offset];
		uint8_t nalType = nalHeader & 0x1f;
		if ((nalHeader & 0x80) != 0 || nalType < 1 || nalType > 5) {
			return NO;
		}
		offset += nalLength;
		nalCount++;
	}
	return nalCount > 0;
}

static NSString *AirPlayMirrorHexPrefix(NSData *data) {
	const uint8_t *bytes = data.bytes;
	NSUInteger count = MIN(data.length, (NSUInteger)32);
	NSMutableString *hex = [NSMutableString stringWithCapacity:count * 3];
	for (NSUInteger index = 0; index < count; index++) {
		[hex appendFormat:@"%02X%@", bytes[index], index + 1 == count ? @"" : @" "];
	}
	return hex;
}

static NSString *AirPlayMirrorHex(NSData *data) {
	const uint8_t *bytes = data.bytes;
	NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 3];
	for (NSUInteger index = 0; index < data.length; index++) {
		[hex appendFormat:@"%02X%@", bytes[index], index + 1 == data.length ? @"" : @" "];
	}
	return hex;
}

static void AirPlayMirrorSetError(NSError **error, NSString *message, int code) {
	if (error) {
		*error = [NSError errorWithDomain:@"com.user.airreceiver9.mirror"
								 code:code
							 userInfo:@{NSLocalizedDescriptionKey: message}];
	}
}

@interface AirPlayMirrorReceiver ()
@property (nonatomic, assign, readwrite) uint16_t dataPort;
@end

@implementation AirPlayMirrorReceiver {
	int _listenerSocket;
	int _clientSocket;
	BOOL _stopped;
	dispatch_source_t _acceptSource;
	dispatch_queue_t _workerQueue;
	dispatch_queue_t _decodeQueue;
	dispatch_semaphore_t _packetBufferAvailable;
	NSMutableArray<AirPlayMirrorPacketBuffer *> *_freePacketBuffers;
	NSArray<AirPlayMirrorDecryptCandidate *> *_decryptCandidates;
	AirPlayMirrorDecryptCandidate *_selectedDecryptCandidate;
	NSMutableArray<NSNumber *> *_pendingVideoTimestamps;
	NSMutableArray<NSNumber *> *_pendingVideoArrivalTimes;
	NSMutableArray<NSData *> *_pendingEncryptedVideoPackets;
	NSUInteger _calibrationVideoPacketCount;
	NSData *_sequenceParameterSet;
	NSData *_pictureParameterSet;
	NSString *_advertisedProfileName;
	uint64_t _formatTimestamp;
	BOOL _hasPendingParameterSets;
	BOOL _didLogFirstMirrorPacket;
}

- (BOOL)isStopped {
	@synchronized (self) {
		return _stopped;
	}
}

- (instancetype)initWithDecryptedAESKey:(NSData *)decryptedAESKey
						 ecdhSecret:(NSData *)ecdhSecret
				   streamConnectionID:(uint64_t)streamConnectionID {
	if (decryptedAESKey.length != kCCKeySizeAES128 ||
		(ecdhSecret.length != 0 && ecdhSecret.length != 32)) {
		return nil;
	}
	self = [super init];
	if (!self) {
		return nil;
	}
	_listenerSocket = -1;
	_clientSocket = -1;
	_workerQueue = dispatch_queue_create("com.user.airreceiver9.mirror", DISPATCH_QUEUE_SERIAL);
	_advertisedProfileName = [AirPlayDisplayProfileName() copy];
	dispatch_queue_attr_t decodeAttributes = dispatch_queue_attr_make_with_qos_class(
		DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
	_decodeQueue = dispatch_queue_create("com.user.airreceiver9.mirror.decode", decodeAttributes);
	_packetBufferAvailable = dispatch_semaphore_create(4);
	_freePacketBuffers = [NSMutableArray arrayWithCapacity:4];
	for (NSUInteger index = 0; index < 4; index++) {
		[_freePacketBuffers addObject:[[AirPlayMirrorPacketBuffer alloc] init]];
	}
	NSMutableArray<AirPlayMirrorDecryptCandidate *> *candidates = [NSMutableArray array];
	BOOL hasECDHSecret = ecdhSecret.length == 32;
	NSArray<NSNumber *> *hashOptions = @[@YES, @NO];
	NSArray<NSNumber *> *mixOptions = hasECDHSecret ? @[@YES, @NO] : @[@NO];
	for (NSNumber *mixOption in mixOptions) {
		for (NSNumber *hashOption in hashOptions) {
			AirPlayMirrorDecryptCandidate *candidate = AirPlayMirrorCreateCandidate(
				decryptedAESKey, ecdhSecret, streamConnectionID,
				hashOption.boolValue, mixOption.boolValue);
			if (!candidate) {
				return nil;
			}
			[candidates addObject:candidate];
		}
	}
	_decryptCandidates = [candidates copy];
	_pendingVideoTimestamps = [NSMutableArray arrayWithCapacity:3];
	_pendingVideoArrivalTimes = [NSMutableArray arrayWithCapacity:3];
	_pendingEncryptedVideoPackets = [NSMutableArray arrayWithCapacity:3];
	AirReceiverLog(@"Mirror AES-CTR calibration candidates: %@", [_decryptCandidates valueForKey:@"name"]);
	return self;
}

- (BOOL)start:(NSError **)error {
	if (_listenerSocket >= 0) {
		return YES;
	}
	AirPlayVideoDiagnosticsReset();
	AirPlayVideoDiagnosticsSetDisplayProfile(_advertisedProfileName);
	int listener = socket(AF_INET, SOCK_STREAM, 0);
	if (listener < 0) {
		AirPlayMirrorSetError(error, [NSString stringWithFormat:@"mirror socket failed: %s", strerror(errno)], errno);
		return NO;
	}
	int enabled = 1;
	setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));
	setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));

	struct sockaddr_in address;
	memset(&address, 0, sizeof(address));
	address.sin_len = sizeof(address);
	address.sin_family = AF_INET;
	address.sin_addr.s_addr = htonl(INADDR_ANY);
	address.sin_port = 0;
	if (bind(listener, (struct sockaddr *)&address, sizeof(address)) < 0 ||
		listen(listener, 2) < 0) {
		int savedError = errno;
		close(listener);
		AirPlayMirrorSetError(error,
							  [NSString stringWithFormat:@"mirror bind/listen failed: %s", strerror(savedError)],
							  savedError);
		return NO;
	}
	socklen_t addressLength = sizeof(address);
	if (getsockname(listener, (struct sockaddr *)&address, &addressLength) < 0) {
		int savedError = errno;
		close(listener);
		AirPlayMirrorSetError(error, [NSString stringWithFormat:@"mirror getsockname failed: %s",
									 strerror(savedError)], savedError);
		return NO;
	}
	int flags = fcntl(listener, F_GETFL, 0);
	if (flags >= 0) {
		fcntl(listener, F_SETFL, flags | O_NONBLOCK);
	}
	_listenerSocket = listener;
	self.dataPort = ntohs(address.sin_port);
	_stopped = NO;
	dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
													  (uintptr_t)listener, 0,
													  dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
	if (!source) {
		close(listener);
		_listenerSocket = -1;
		AirPlayMirrorSetError(error, @"Could not create mirror accept source", ENOMEM);
		return NO;
	}
	_acceptSource = source;
	dispatch_source_set_event_handler(source, ^{
		[self acceptMirrorConnections];
	});
	dispatch_source_set_cancel_handler(source, ^{
		close(listener);
	});
	dispatch_resume(source);
	AirReceiverLog(@"Mirror data listener started on TCP %u", self.dataPort);
	return YES;
}

- (void)acceptMirrorConnections {
	for (;;) {
		int listener = -1;
		@synchronized (self) {
			if (!_stopped) {
				listener = _listenerSocket;
			}
		}
		if (listener < 0) {
			return;
		}
		int client = accept(listener, NULL, NULL);
		if (client < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
				AirReceiverLog(@"Mirror accept failed: %s", strerror(errno));
			}
			return;
		}
		int enabled = 1;
		setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
		int receiveBufferSize = 1024 * 1024;
		if (setsockopt(client, SOL_SOCKET, SO_RCVBUF, &receiveBufferSize,
					   sizeof(receiveBufferSize)) < 0) {
			AirReceiverLog(@"Mirror socket could not set 1MB SO_RCVBUF: %s", strerror(errno));
		}
		@synchronized (self) {
			if (_stopped || _clientSocket >= 0) {
				close(client);
				continue;
			}
			_clientSocket = client;
		}
		AirReceiverLog(@"Mirror stream connected");
		[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoStateNotification
															object:self
														  userInfo:@{@"receiving": @YES}];
		dispatch_async(_workerQueue, ^{
			[self receiveMirrorStream:client];
		});
	}
}

- (BOOL)receiveExactly:(uint8_t *)buffer length:(size_t)length fromSocket:(int)socketDescriptor {
	size_t received = 0;
	while (received < length && ![self isStopped]) {
		ssize_t count = recv(socketDescriptor, buffer + received, length - received, 0);
		if (count > 0) {
			received += (size_t)count;
			continue;
		}
		if (count < 0 && errno == EINTR) {
			continue;
		}
		if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
			continue;
		}
		return NO;
	}
	return received == length;
}

- (void)receiveMirrorStream:(int)socketDescriptor {
	uint8_t packetHeader[AirPlayMirrorHeaderLength];
	while (![self isStopped]) {
		if (![self receiveExactly:packetHeader length:sizeof(packetHeader) fromSocket:socketDescriptor]) {
			break;
		}
		uint32_t payloadLength = AirPlayMirrorReadUInt32LE(packetHeader);
		if (payloadLength > AirPlayMirrorMaximumPayloadLength) {
			AirReceiverLog(@"Mirror packet rejected: %u-byte payload exceeds limit", payloadLength);
			break;
		}
		dispatch_semaphore_wait(_packetBufferAvailable, DISPATCH_TIME_FOREVER);
		AirPlayMirrorPacketBuffer *packetBuffer = nil;
		@synchronized (self) {
			packetBuffer = _freePacketBuffers.lastObject;
			if (packetBuffer) {
				[_freePacketBuffers removeLastObject];
			}
		}
		if (!packetBuffer) {
			dispatch_semaphore_signal(_packetBufferAvailable);
			continue;
		}
		[packetBuffer.payload setLength:payloadLength];
		if (payloadLength > 0 && ![self receiveExactly:packetBuffer.payload.mutableBytes
														length:payloadLength fromSocket:socketDescriptor]) {
			@synchronized (self) {
				[_freePacketBuffers addObject:packetBuffer];
			}
			dispatch_semaphore_signal(_packetBufferAvailable);
			AirReceiverLog(@"Mirror packet body incomplete: received fewer than %u bytes", payloadLength);
			break;
		}
		packetBuffer.type = packetHeader[4];
		packetBuffer.timestamp = AirPlayMirrorReadUInt64BE(packetHeader + 8);
		packetBuffer.receivedAt = NSProcessInfo.processInfo.systemUptime;
		AirPlayVideoDiagnosticsRecordPacket(packetBuffer.type);
		if (packetBuffer.type == 0x00) {
			AirPlayVideoDiagnosticsRecordVideoInput(payloadLength);
		}
		if (!_didLogFirstMirrorPacket) {
			_didLogFirstMirrorPacket = YES;
			AirReceiverLog(@"mirror: first packet received (%u-byte payload, type 0x%02x)",
						   payloadLength, packetBuffer.type);
		}
		dispatch_async(_decodeQueue, ^{
			if (packetBuffer.type == 0x01) {
				[self processCodecPacket:packetBuffer.payload timestamp:packetBuffer.timestamp];
			} else if (packetBuffer.type == 0x00) {
				[self processVideoPacket:packetBuffer.payload timestamp:packetBuffer.timestamp
								 receivedAt:packetBuffer.receivedAt];
			}
			@synchronized (self) {
				[_freePacketBuffers addObject:packetBuffer];
			}
			dispatch_semaphore_signal(_packetBufferAvailable);
		});
	}

	dispatch_sync(_decodeQueue, ^{});

	@synchronized (self) {
		if (_clientSocket == socketDescriptor) {
			_clientSocket = -1;
		}
	}
	close(socketDescriptor);
	AirReceiverLog(@"Mirror stream disconnected");
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoResetNotification object:self];
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoStateNotification
														object:self
													  userInfo:@{@"receiving": @NO}];
}

- (void)processCodecPacket:(NSData *)payload timestamp:(uint64_t)timestamp {
	const uint8_t *bytes = payload.bytes;
	if (payload.length < 11) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | SPS/PPS packet rejected: only %lu bytes",
					   (unsigned long)payload.length);
		return;
	}
	uint16_t spsLength = (uint16_t)(((uint16_t)bytes[6] << 8) | bytes[7]);
	if (spsLength == 0 || (size_t)spsLength > payload.length - 11) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | SPS length invalid: %u bytes in %lu-byte packet",
					   spsLength, (unsigned long)payload.length);
		return;
	}
	size_t ppsLengthOffset = (size_t)spsLength + 9;
	size_t ppsOffset = (size_t)spsLength + 11;
	if (ppsLengthOffset + 2 > payload.length) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | PPS length field exceeds SPS/PPS packet");
		return;
	}
	uint16_t ppsLength = (uint16_t)(((uint16_t)bytes[ppsLengthOffset] << 8) |
									bytes[ppsLengthOffset + 1]);
	if (ppsLength == 0 || ppsOffset > payload.length ||
		(size_t)ppsLength > payload.length - ppsOffset) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | PPS length invalid: %u bytes in %lu-byte packet",
					   ppsLength, (unsigned long)payload.length);
		return;
	}
	NSData *newSPS = [payload subdataWithRange:NSMakeRange(8, spsLength)];
	_pictureParameterSet = [payload subdataWithRange:NSMakeRange(ppsOffset, ppsLength)];
	BOOL spsChanged = ![_sequenceParameterSet isEqualToData:newSPS];
	_sequenceParameterSet = newSPS;
	_formatTimestamp = timestamp;
	_hasPendingParameterSets = YES;
	if (spsChanged) {
		NSUInteger width = 0, height = 0;
		uint8_t profile = 0, level = 0;
		BOOL parsed = AirPlayH264SPSParse(_sequenceParameterSet.bytes, _sequenceParameterSet.length,
			&width, &height, &profile, &level);
		NSUInteger legacyWidth = 0, legacyHeight = 0;
		uint8_t legacyProfile = 0, legacyLevel = 0;
		BOOL legacyParsed = AirPlayH264ParseSPS(_sequenceParameterSet, &legacyWidth,
			&legacyHeight, &legacyProfile, &legacyLevel);
		if (parsed) {
			AirPlayVideoDiagnosticsSetFormat(width, height, profile, level);
			AirReceiverLog(@"SPS changed: actual %lux%lu profile_idc=%u level_idc=%u; advertised profile %@",
						   (unsigned long)width, (unsigned long)height, profile, level,
						   _advertisedProfileName);
		} else {
			AirReceiverLog(@"ERR | Could not parse changed H.264 SPS (%u bytes); SPS=%@ PPS=%@",
				spsLength, AirPlayMirrorHex(_sequenceParameterSet), AirPlayMirrorHex(_pictureParameterSet));
		}
		if (parsed != legacyParsed || (parsed && (width != legacyWidth || height != legacyHeight ||
			profile != legacyProfile || level != legacyLevel))) {
			AirReceiverLog(@"SPS parser differential: production=%@ %lux%lu p%u/l%u legacy=%@ %lux%lu p%u/l%u",
				parsed ? @"ok" : @"fail", (unsigned long)width, (unsigned long)height, profile, level,
				legacyParsed ? @"ok" : @"fail", (unsigned long)legacyWidth,
				(unsigned long)legacyHeight, legacyProfile, legacyLevel);
		}
	}
	AirReceiverLog(@"video codec update: SPS %u bytes and PPS %u bytes (timestamp %llu)",
				   spsLength, ppsLength, (unsigned long long)timestamp);
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoFormatNotification
														object:self
													  userInfo:@{
														  @"sps": _sequenceParameterSet,
														  @"pps": _pictureParameterSet
													  }];
}

- (NSData *)decryptVideoPacket:(NSData *)payload withCandidate:(AirPlayMirrorDecryptCandidate *)candidate {
	NSMutableData *decrypted = [NSMutableData dataWithLength:payload.length];
	size_t moved = 0;
	CCCryptorStatus status = CCCryptorUpdate(candidate.cryptor, payload.bytes, payload.length,
											 decrypted.mutableBytes, decrypted.length, &moved);
	if (status != kCCSuccess || moved != payload.length) {
		AirReceiverLog(@"ERR | Mirror %@ AES-CTR decrypt failed: status %d, output %lu/%lu",
					   candidate.name,
					   (int)status, (unsigned long)moved, (unsigned long)payload.length);
		return nil;
	}
	return decrypted;
}

- (BOOL)decryptVideoPacketInPlace:(NSMutableData *)payload
					 withCandidate:(AirPlayMirrorDecryptCandidate *)candidate {
	size_t moved = 0;
	CCCryptorStatus status = CCCryptorUpdate(candidate.cryptor, payload.bytes, payload.length,
										 payload.mutableBytes, payload.length, &moved);
	if (status != kCCSuccess || moved != payload.length) {
		AirReceiverLog(@"ERR | Mirror %@ in-place AES-CTR decrypt failed: status %d, output %lu/%lu",
					   candidate.name, (int)status, (unsigned long)moved,
					   (unsigned long)payload.length);
		return NO;
	}
	return YES;
}

- (void)processDecryptedVideoPacket:(NSData *)decryptedPayload timestamp:(uint64_t)timestamp
							 receivedAt:(NSTimeInterval)receivedAt {
	if (!AirPlayMirrorIsValidAVCCVideoPacket(decryptedPayload)) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | H.264 NAL packet invalid: %lu bytes, prefix=%@",
					   (unsigned long)decryptedPayload.length,
					   AirPlayMirrorHexPrefix(decryptedPayload));
		return;
	}
	NSData *decrypted = decryptedPayload;
	if (_hasPendingParameterSets && _sequenceParameterSet && _pictureParameterSet) {
		NSMutableData *combined = [NSMutableData data];
		uint32_t spsLength = htonl((uint32_t)_sequenceParameterSet.length);
		uint32_t ppsLength = htonl((uint32_t)_pictureParameterSet.length);
		[combined appendBytes:&spsLength length:sizeof(spsLength)];
		[combined appendData:_sequenceParameterSet];
		[combined appendBytes:&ppsLength length:sizeof(ppsLength)];
		[combined appendData:_pictureParameterSet];
		[combined appendData:decrypted];
		decrypted = combined;
		_hasPendingParameterSets = NO;
	}

	const uint8_t *bytes = decrypted.bytes;
	size_t offset = 0;
	NSUInteger nalCount = 0;
	BOOL containsIDR = NO;
	BOOL valid = YES;
	while (offset < decrypted.length) {
		if (decrypted.length - offset < 4) {
			valid = NO;
			break;
		}
		uint32_t nalLength = AirPlayMirrorReadUInt32BE(bytes + offset);
		offset += 4;
		if (nalLength == 0 || nalLength > decrypted.length - offset) {
			valid = NO;
			break;
		}
		uint8_t nalHeader = bytes[offset];
		uint8_t nalType = nalHeader & 0x1f;
		if ((nalHeader & 0x80) != 0 || nalType < 1 || nalType > 8) {
			valid = NO;
			break;
		}
		if (nalType == 5) containsIDR = YES;
		offset += nalLength;
		nalCount++;
	}
	if (!valid || nalCount == 0) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | H.264 NAL packet invalid after SPS/PPS prepend: %lu bytes, parsed %lu NAL units, prefix=%@",
					   (unsigned long)decrypted.length, (unsigned long)nalCount,
					   AirPlayMirrorHexPrefix(decrypted));
		return;
	}
	AirPlayVideoDiagnosticsRecordDecode(YES);
	if (containsIDR) AirPlayVideoDiagnosticsRecordIDR();
	(void)bytes;
	(void)offset;
	(void)nalCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoFrameNotification
														object:self
													  userInfo:@{
														  @"data": decrypted,
														  @"timestamp": @(AirPlayMirrorTimestampNanoseconds(timestamp)),
														  @"receivedAt": @(receivedAt)
													  }];
}

- (void)selectCalibrationCandidate {
	AirPlayMirrorDecryptCandidate *selected = nil;
	for (AirPlayMirrorDecryptCandidate *candidate in _decryptCandidates) {
		if (!selected || candidate.validPacketCount > selected.validPacketCount) {
			selected = candidate;
		}
	}
	if (selected.validPacketCount == 0 && _decryptCandidates.count > 0) {
		selected = _decryptCandidates[0];
	}
	_selectedDecryptCandidate = selected;
	AirReceiverLog(@"Mirror decrypt calibration selected %@ (%lu/3 AVCC packets valid)",
				   selected.name, (unsigned long)selected.validPacketCount);
	if (selected.validPacketCount == 0) {
		for (AirPlayMirrorDecryptCandidate *candidate in _decryptCandidates) {
			id firstPacket = candidate.pendingPackets.firstObject;
			NSData *decrypted = [firstPacket isKindOfClass:[NSData class]] ? firstPacket : nil;
			AirReceiverLog(@"ERR | Mirror variant %@ invalid; decrypted first 32 bytes: %@",
						   candidate.name, decrypted ? AirPlayMirrorHexPrefix(decrypted) : @"(none)");
		}
		AirReceiverLog(@"ERR | Mirror calibration found no valid AVCC packets; original encrypted first 32 bytes: %@",
					   _pendingEncryptedVideoPackets.count
						   ? AirPlayMirrorHexPrefix(_pendingEncryptedVideoPackets[0]) : @"(none)");
	}
	for (NSUInteger index = 0; index < _pendingVideoTimestamps.count; index++) {
		id packet = index < selected.pendingPackets.count ? selected.pendingPackets[index] : [NSNull null];
		if ([packet isKindOfClass:[NSData class]]) {
			[self processDecryptedVideoPacket:packet
								   timestamp:_pendingVideoTimestamps[index].unsignedLongLongValue
								 receivedAt:_pendingVideoArrivalTimes[index].doubleValue];
		} else {
			AirPlayVideoDiagnosticsRecordDecode(NO);
		}
	}
	for (AirPlayMirrorDecryptCandidate *candidate in _decryptCandidates) {
		if (candidate != selected) {
			if (candidate.cryptor) {
				CCCryptorRelease(candidate.cryptor);
			}
			candidate.cryptor = NULL;
		}
		candidate.pendingPackets = [NSMutableArray array];
	}
	_pendingVideoTimestamps = [NSMutableArray array];
	_pendingVideoArrivalTimes = [NSMutableArray array];
	_pendingEncryptedVideoPackets = [NSMutableArray array];
}

- (void)processVideoPacket:(NSMutableData *)payload timestamp:(uint64_t)timestamp
				  receivedAt:(NSTimeInterval)receivedAt {
	if (payload.length == 0 || _decryptCandidates.count == 0) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | Encrypted video packet rejected: missing payload or AES candidates");
		return;
	}
	if (!_selectedDecryptCandidate && _calibrationVideoPacketCount < 3) {
		_calibrationVideoPacketCount++;
		[_pendingVideoTimestamps addObject:@(timestamp)];
		[_pendingVideoArrivalTimes addObject:@(receivedAt)];
		[_pendingEncryptedVideoPackets addObject:[payload copy]];
		for (AirPlayMirrorDecryptCandidate *candidate in _decryptCandidates) {
			NSData *decrypted = [self decryptVideoPacket:payload withCandidate:candidate];
			if (!decrypted) {
				[candidate.pendingPackets addObject:[NSNull null]];
				continue;
			}
			[candidate.pendingPackets addObject:decrypted];
			if (AirPlayMirrorIsValidAVCCVideoPacket(decrypted)) {
				candidate.validPacketCount++;
			}
		}
		if (_calibrationVideoPacketCount == 3) {
			for (AirPlayMirrorDecryptCandidate *candidate in _decryptCandidates) {
				AirReceiverLog(@"Mirror decrypt candidate %@: %lu/3 valid AVCC video packets",
							   candidate.name, (unsigned long)candidate.validPacketCount);
			}
			[self selectCalibrationCandidate];
		}
		return;
	}
	if (![self decryptVideoPacketInPlace:payload withCandidate:_selectedDecryptCandidate]) {
		return;
	}
	[self processDecryptedVideoPacket:payload timestamp:timestamp receivedAt:receivedAt];
}

- (void)stop {
	@synchronized (self) {
		if (_stopped) {
			return;
		}
		_stopped = YES;
		if (_acceptSource) {
			dispatch_source_cancel(_acceptSource);
			_acceptSource = nil;
		} else if (_listenerSocket >= 0) {
			close(_listenerSocket);
		}
		_listenerSocket = -1;
		if (_clientSocket >= 0) {
			shutdown(_clientSocket, SHUT_RDWR);
		}
	}
	AirReceiverLog(@"Mirror receiver stopped");
}

- (void)dealloc {
	[self stop];
}

@end
