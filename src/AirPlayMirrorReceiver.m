#import "AirPlayMirrorReceiver.h"
#import "AirReceiverLog.h"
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

static uint32_t AirPlayMirrorReadUInt32BE(const uint8_t *bytes) {
	return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
		((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
}

static uint64_t AirPlayMirrorReadUInt64BE(const uint8_t *bytes) {
	return ((uint64_t)AirPlayMirrorReadUInt32BE(bytes) << 32) |
		AirPlayMirrorReadUInt32BE(bytes + 4);
}

static uint64_t AirPlayMirrorTimestampNanoseconds(uint64_t timestamp) {
	uint64_t seconds = timestamp >> 32;
	if (seconds >= AirPlayNTPToUnixEpoch) {
		seconds -= AirPlayNTPToUnixEpoch;
	}
	uint64_t fraction = timestamp & 0xffffffffU;
	return seconds * 1000000000ULL + ((fraction * 1000000000ULL) >> 32);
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
	CCCryptorRef _videoCryptor;
	NSData *_sequenceParameterSet;
	NSData *_pictureParameterSet;
	uint64_t _formatTimestamp;
	BOOL _hasPendingParameterSets;
}

- (BOOL)isStopped {
	@synchronized (self) {
		return _stopped;
	}
}

- (instancetype)initWithAudioKey:(NSData *)audioKey streamConnectionID:(uint64_t)streamConnectionID {
	if (audioKey.length != kCCKeySizeAES128) {
		return nil;
	}
	self = [super init];
	if (!self) {
		return nil;
	}
	_listenerSocket = -1;
	_clientSocket = -1;
	_workerQueue = dispatch_queue_create("com.user.airreceiver9.mirror", DISPATCH_QUEUE_SERIAL);

	char keyLabel[64] = {0};
	char ivLabel[64] = {0};
	snprintf(keyLabel, sizeof(keyLabel), "AirPlayStreamKey%llu",
			 (unsigned long long)streamConnectionID);
	snprintf(ivLabel, sizeof(ivLabel), "AirPlayStreamIV%llu",
			 (unsigned long long)streamConnectionID);
	uint8_t keyDigest[CC_SHA256_DIGEST_LENGTH] = {0};
	uint8_t ivDigest[CC_SHA256_DIGEST_LENGTH] = {0};
	CC_SHA256_CTX context;
	BOOL keyReady = CC_SHA256_Init(&context) == 1 &&
		CC_SHA256_Update(&context, keyLabel, (CC_LONG)strlen(keyLabel)) == 1 &&
		CC_SHA256_Update(&context, audioKey.bytes, (CC_LONG)audioKey.length) == 1 &&
		CC_SHA256_Final(keyDigest, &context) == 1;
	BOOL ivReady = CC_SHA256_Init(&context) == 1 &&
		CC_SHA256_Update(&context, ivLabel, (CC_LONG)strlen(ivLabel)) == 1 &&
		CC_SHA256_Update(&context, audioKey.bytes, (CC_LONG)audioKey.length) == 1 &&
		CC_SHA256_Final(ivDigest, &context) == 1;
	memset(&context, 0, sizeof(context));
	if (!keyReady || !ivReady) {
		AirReceiverLog(@"Mirror AES-CTR SHA-256 derivation failed");
		memset(keyDigest, 0, sizeof(keyDigest));
		memset(ivDigest, 0, sizeof(ivDigest));
		return nil;
	}
	CCCryptorStatus status = CCCryptorCreateWithMode(
		kCCDecrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, ivDigest,
		keyDigest, kCCKeySizeAES128, NULL, 0, 0, kCCModeOptionCTR_BE, &_videoCryptor);
	memset(keyDigest, 0, sizeof(keyDigest));
	memset(ivDigest, 0, sizeof(ivDigest));
	if (status != kCCSuccess) {
		AirReceiverLog(@"Mirror AES-CTR setup failed: %d", (int)status);
		return nil;
	}
	return self;
}

- (BOOL)start:(NSError **)error {
	if (_listenerSocket >= 0) {
		return YES;
	}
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
		uint32_t payloadLength = AirPlayMirrorReadUInt32BE(packetHeader);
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
		AirReceiverLog(@"Mirror packet type 0x%02x: %u-byte payload", packetType, payloadLength);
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
		AirReceiverLog(@"SPS/PPS packet rejected: only %lu bytes",
					   (unsigned long)payload.length);
		return;
	}
	uint16_t spsLength = (uint16_t)(((uint16_t)bytes[6] << 8) | bytes[7]);
	if (spsLength == 0 || (size_t)spsLength > payload.length - 11) {
		AirReceiverLog(@"SPS length invalid: %u bytes in %lu-byte packet",
					   spsLength, (unsigned long)payload.length);
		return;
	}
	size_t ppsLengthOffset = (size_t)spsLength + 9;
	size_t ppsOffset = (size_t)spsLength + 11;
	if (ppsLengthOffset + 2 > payload.length) {
		AirReceiverLog(@"PPS length field exceeds SPS/PPS packet");
		return;
	}
	uint16_t ppsLength = (uint16_t)(((uint16_t)bytes[ppsLengthOffset] << 8) |
									bytes[ppsLengthOffset + 1]);
	if (ppsLength == 0 || ppsOffset > payload.length ||
		(size_t)ppsLength > payload.length - ppsOffset) {
		AirReceiverLog(@"PPS length invalid: %u bytes in %lu-byte packet",
					   ppsLength, (unsigned long)payload.length);
		return;
	}
	_sequenceParameterSet = [payload subdataWithRange:NSMakeRange(8, spsLength)];
	_pictureParameterSet = [payload subdataWithRange:NSMakeRange(ppsOffset, ppsLength)];
	_formatTimestamp = timestamp;
	_hasPendingParameterSets = YES;
	AirReceiverLog(@"Received SPS %u bytes and PPS %u bytes (timestamp %llu)",
				   spsLength, ppsLength, (unsigned long long)timestamp);
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoFormatNotification
														object:self
													  userInfo:@{
														  @"sps": _sequenceParameterSet,
														  @"pps": _pictureParameterSet
													  }];
}

- (void)processVideoPacket:(NSMutableData *)payload timestamp:(uint64_t)timestamp {
	if (payload.length == 0 || !_videoCryptor) {
		AirReceiverLog(@"Encrypted video packet rejected: missing payload or AES context");
		return;
	}
	NSMutableData *decrypted = [NSMutableData dataWithLength:payload.length];
	size_t moved = 0;
	CCCryptorStatus status = CCCryptorUpdate(_videoCryptor, payload.bytes, payload.length,
											 decrypted.mutableBytes, decrypted.length, &moved);
	if (status != kCCSuccess || moved != payload.length) {
		AirReceiverLog(@"Mirror AES-CTR decrypt failed: status %d, output %lu/%lu",
					   (int)status, (unsigned long)moved, (unsigned long)payload.length);
		return;
	}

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
		AirReceiverLog(@"SPS/PPS timestamp %llu did not match video packet %llu; not prepending",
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
		uint8_t nalType = bytes[offset] & 0x1f;
		if (nalType == 7) {
			_sequenceParameterSet = [decrypted subdataWithRange:NSMakeRange(offset, nalLength)];
			AirReceiverLog(@"In-band SPS NAL: %u bytes", nalLength);
		} else if (nalType == 8) {
			_pictureParameterSet = [decrypted subdataWithRange:NSMakeRange(offset, nalLength)];
			AirReceiverLog(@"In-band PPS NAL: %u bytes", nalLength);
		}
		offset += nalLength;
		nalCount++;
	}
	if (!valid || nalCount == 0) {
		AirReceiverLog(@"H.264 NAL packet invalid: %lu bytes, parsed %lu NAL units",
					   (unsigned long)decrypted.length, (unsigned long)nalCount);
		return;
	}
	if (_sequenceParameterSet && _pictureParameterSet) {
		[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoFormatNotification
															object:self
														  userInfo:@{
															  @"sps": _sequenceParameterSet,
															  @"pps": _pictureParameterSet
														  }];
	}
	[[NSNotificationCenter defaultCenter] postNotificationName:AirPlayVideoFrameNotification
														object:self
													  userInfo:@{
														  @"data": decrypted,
														  @"timestamp": @(AirPlayMirrorTimestampNanoseconds(timestamp))
													  }];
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
	if (_videoCryptor) {
		CCCryptorRelease(_videoCryptor);
	}
}

@end
