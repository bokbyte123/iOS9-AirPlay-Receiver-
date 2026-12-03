#import "AirPlayMirrorReceiver.h"
#import "AirPlayMirrorProtocol.h"
#import "AirReceiverLog.h"
#import "AirPlayVideoDiagnostics.h"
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
	NSArray<AirPlayMirrorDecryptCandidate *> *_decryptCandidates;
	AirPlayMirrorDecryptCandidate *_selectedDecryptCandidate;
	NSMutableArray<NSNumber *> *_pendingVideoTimestamps;
	NSMutableArray<NSData *> *_pendingEncryptedVideoPackets;
	NSUInteger _calibrationVideoPacketCount;
	NSUInteger _mirrorPacketCount;
	NSData *_sequenceParameterSet;
	NSData *_pictureParameterSet;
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
	_pendingEncryptedVideoPackets = [NSMutableArray arrayWithCapacity:3];
	AirReceiverLog(@"Mirror AES-CTR calibration candidates: %@", [_decryptCandidates valueForKey:@"name"]);
	return self;
}

- (BOOL)start:(NSError **)error {
	if (_listenerSocket >= 0) {
		return YES;
	}
	AirPlayVideoDiagnosticsReset();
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
		NSMutableData *payload = [NSMutableData dataWithLength:payloadLength];
		if (payloadLength > 0 &&
			![self receiveExactly:payload.mutableBytes length:payloadLength fromSocket:socketDescriptor]) {
			AirReceiverLog(@"Mirror packet body incomplete: received fewer than %u bytes", payloadLength);
			break;
		}
		uint8_t packetType = packetHeader[4];
		uint64_t rawTimestamp = AirPlayMirrorReadUInt64BE(packetHeader + 8);
		AirPlayVideoDiagnosticsRecordPacket(packetType);
		_mirrorPacketCount++;
		if (!_didLogFirstMirrorPacket) {
			_didLogFirstMirrorPacket = YES;
			AirReceiverLog(@"mirror: first packet received (%u-byte payload, type 0x%02x)",
						   payloadLength, packetType);
		}
		if (_mirrorPacketCount <= 40) {
			AirReceiverLog(@"mirror packet %lu: type=0x%02x size=%u timestamp=%llu",
						   (unsigned long)_mirrorPacketCount, packetType, payloadLength,
						   (unsigned long long)rawTimestamp);
		}
		if (packetType == 0x01) {
			[self processCodecPacket:payload timestamp:rawTimestamp];
		} else if (packetType == 0x00) {
			[self processVideoPacket:payload timestamp:rawTimestamp];
		} else if (packetType == 0x02 || packetType == 0x05) {
			AirReceiverLog(@"Mirror control/report packet type 0x%02x", packetType);
		} else {
			AirReceiverLog(@"Unsupported mirror packet type 0x%02x", packetType);
		}
	}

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
	_sequenceParameterSet = [payload subdataWithRange:NSMakeRange(8, spsLength)];
	_pictureParameterSet = [payload subdataWithRange:NSMakeRange(ppsOffset, ppsLength)];
	_formatTimestamp = timestamp;
	_hasPendingParameterSets = YES;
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

- (void)processDecryptedVideoPacket:(NSData *)decryptedPayload timestamp:(uint64_t)timestamp {
	if (!AirPlayMirrorIsValidAVCCVideoPacket(decryptedPayload)) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | H.264 NAL packet invalid: %lu bytes, prefix=%@",
					   (unsigned long)decryptedPayload.length,
					   AirPlayMirrorHexPrefix(decryptedPayload));
		return;
	}
	NSMutableData *decrypted = [decryptedPayload mutableCopy];
	if (_hasPendingParameterSets && timestamp == _formatTimestamp &&
		_sequenceParameterSet && _pictureParameterSet) {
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
	} else if (_hasPendingParameterSets && timestamp != _formatTimestamp) {
		AirReceiverLog(@"ERR | SPS/PPS timestamp %llu did not match video packet %llu; not prepending",
					   (unsigned long long)_formatTimestamp, (unsigned long long)timestamp);
		_hasPendingParameterSets = NO;
	}

	const uint8_t *bytes = decrypted.bytes;
	size_t offset = 0;
	NSUInteger nalCount = 0;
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
	(void)bytes;
	(void)offset;
	(void)nalCount;
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoFrameNotification
														object:self
													  userInfo:@{
														  @"data": decrypted,
														  @"timestamp": @(AirPlayMirrorTimestampNanoseconds(timestamp))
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
								   timestamp:_pendingVideoTimestamps[index].unsignedLongLongValue];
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
	_pendingEncryptedVideoPackets = [NSMutableArray array];
}

- (void)processVideoPacket:(NSData *)payload timestamp:(uint64_t)timestamp {
	if (payload.length == 0 || _decryptCandidates.count == 0) {
		AirPlayVideoDiagnosticsRecordDecode(NO);
		AirReceiverLog(@"ERR | Encrypted video packet rejected: missing payload or AES candidates");
		return;
	}
	if (!_selectedDecryptCandidate && _calibrationVideoPacketCount < 3) {
		_calibrationVideoPacketCount++;
		[_pendingVideoTimestamps addObject:@(timestamp)];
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
	NSData *decrypted = [self decryptVideoPacket:payload withCandidate:_selectedDecryptCandidate];
	if (!decrypted) {
		return;
	}
	[self processDecryptedVideoPacket:decrypted timestamp:timestamp];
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
