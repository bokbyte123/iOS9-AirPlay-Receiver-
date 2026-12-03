#import "AirPlayAudioReceiver.h"
#import "AirReceiverLog.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CommonCrypto/CommonCryptor.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <stdint.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

static const NSUInteger AirPlayAudioMaximumPacketLength = 65536;
static const UInt32 AirPlayAudioQueueBufferCapacity = 32768;
enum { AirPlayAudioQueueBufferCount = 3 };
static const uint8_t AirPlayALACMagicCookie[] = {
	0x00, 0x00, 0x00, 0x24, 0x61, 0x6c, 0x61, 0x63,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x60,
	0x00, 0x10, 0x28, 0x0a, 0x0e, 0x02, 0x00, 0xff,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
	0x00, 0x00, 0xac, 0x44
};
static const uint8_t AirPlayAACELDMagicCookie[] = { 0xf8, 0xe8, 0x50, 0x00 };
static const uint8_t AirPlayAACNoDataMarker[] = { 0x00, 0x68, 0x34, 0x00 };
static void *AirPlayAudioQueueKey = &AirPlayAudioQueueKey;

typedef struct {
	const uint8_t *bytes;
	UInt32 length;
	BOOL delivered;
	AudioStreamPacketDescription description;
} AirPlayAudioPacketContext;

static uint16_t AirPlayAudioReadUInt16BE(const uint8_t *bytes) {
	return (uint16_t)(((uint16_t)bytes[0] << 8) | bytes[1]);
}

static uint32_t AirPlayAudioReadUInt32BE(const uint8_t *bytes) {
	return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
		((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
}

static void AirPlayAudioSetError(NSError **error, NSString *message, OSStatus status) {
	if (error) {
		*error = [NSError errorWithDomain:@"com.user.airreceiver9.audio"
								 code:status
							 userInfo:@{NSLocalizedDescriptionKey: message}];
	}
}

static OSStatus AirPlayAudioInputProc(AudioConverterRef converter, UInt32 *packetCount,
									  AudioBufferList *inputData,
									  AudioStreamPacketDescription **packetDescriptions,
									  void *userData) {
	(void)converter;
	AirPlayAudioPacketContext *context = (AirPlayAudioPacketContext *)userData;
	if (context->delivered) {
		*packetCount = 0;
		return noErr;
	}
	inputData->mNumberBuffers = 1;
	inputData->mBuffers[0].mNumberChannels = 2;
	inputData->mBuffers[0].mDataByteSize = context->length;
	inputData->mBuffers[0].mData = (void *)context->bytes;
	*packetCount = 1;
	if (packetDescriptions) {
		context->description.mStartOffset = 0;
		context->description.mDataByteSize = context->length;
		context->description.mVariableFramesInPacket = 0;
		*packetDescriptions = &context->description;
	}
	context->delivered = YES;
	return noErr;
}

@interface AirPlayAudioReceiver ()
@property (nonatomic, assign, readwrite) uint16_t dataPort;
@property (nonatomic, assign, readwrite) uint16_t controlPort;
- (void)audioBufferCompleted:(AudioQueueBufferRef)buffer;
@end

static void AirPlayAudioQueueOutputCallback(void *userData, AudioQueueRef queue,
											AudioQueueBufferRef buffer) {
	(void)queue;
	AirPlayAudioReceiver *receiver = (__bridge AirPlayAudioReceiver *)userData;
	[receiver audioBufferCompleted:buffer];
}

@implementation AirPlayAudioReceiver {
	NSData *_key;
	NSData *_initializationVector;
	uint8_t _codec;
	int _dataSocket;
	int _controlSocket;
	dispatch_source_t _dataSource;
	dispatch_source_t _controlSource;
	dispatch_queue_t _ioQueue;
	AudioConverterRef _converter;
	AudioQueueRef _audioQueue;
	AudioQueueBufferRef _audioBuffers[AirPlayAudioQueueBufferCount];
	BOOL _audioBufferInUse[AirPlayAudioQueueBufferCount];
	uint32_t _recentAACRTPTimestamps[3];
	NSUInteger _recentAACRTimestampCount;
	NSUInteger _recentAACRTimestampIndex;
	uint64_t _audioPacketCount;
	BOOL _stopped;
}

- (instancetype)initWithAESKey:(NSData *)key initializationVector:(NSData *)iv
						 codec:(uint8_t)codec {
	if (key.length != kCCKeySizeAES128 || iv.length != kCCBlockSizeAES128 ||
		(codec != 2 && codec != 8)) {
		return nil;
	}
	self = [super init];
	if (self) {
		_key = [key copy];
		_initializationVector = [iv copy];
		_codec = codec;
		_dataSocket = -1;
		_controlSocket = -1;
		_ioQueue = dispatch_queue_create("com.user.airreceiver9.audio-rtp", DISPATCH_QUEUE_SERIAL);
		dispatch_queue_set_specific(_ioQueue, AirPlayAudioQueueKey, AirPlayAudioQueueKey, NULL);
	}
	return self;
}

- (BOOL)createConverter:(NSError **)error {
	AudioStreamBasicDescription inputFormat;
	memset(&inputFormat, 0, sizeof(inputFormat));
	inputFormat.mSampleRate = 44100.0;
	inputFormat.mFormatID = _codec == 2 ? kAudioFormatAppleLossless : kAudioFormatMPEG4AAC_ELD;
	inputFormat.mChannelsPerFrame = 2;
	inputFormat.mFramesPerPacket = _codec == 2 ? 352 : 480;
	inputFormat.mBitsPerChannel = _codec == 2 ? 16 : 0;

	AudioStreamBasicDescription outputFormat;
	memset(&outputFormat, 0, sizeof(outputFormat));
	outputFormat.mSampleRate = 44100.0;
	outputFormat.mFormatID = kAudioFormatLinearPCM;
	outputFormat.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
	outputFormat.mBytesPerPacket = 4;
	outputFormat.mFramesPerPacket = 1;
	outputFormat.mBytesPerFrame = 4;
	outputFormat.mChannelsPerFrame = 2;
	outputFormat.mBitsPerChannel = 16;

	OSStatus status = AudioConverterNew(&inputFormat, &outputFormat, &_converter);
	if (status != noErr) {
		AirPlayAudioSetError(error, [NSString stringWithFormat:@"AudioConverterNew failed: %d",
									 (int)status], status);
		return NO;
	}
	const void *cookie = _codec == 2 ? AirPlayALACMagicCookie : AirPlayAACELDMagicCookie;
	UInt32 cookieLength = _codec == 2 ? (UInt32)sizeof(AirPlayALACMagicCookie) :
		(UInt32)sizeof(AirPlayAACELDMagicCookie);
	status = AudioConverterSetProperty(_converter, kAudioConverterDecompressionMagicCookie,
									   cookieLength, cookie);
	if (status != noErr) {
		AirPlayAudioSetError(error,
							 [NSString stringWithFormat:@"AudioConverter codec cookie rejected: %d",
							  (int)status], status);
		return NO;
	}
	return YES;
}

- (BOOL)createAudioQueue:(NSError **)error {
	AudioStreamBasicDescription outputFormat;
	memset(&outputFormat, 0, sizeof(outputFormat));
	outputFormat.mSampleRate = 44100.0;
	outputFormat.mFormatID = kAudioFormatLinearPCM;
	outputFormat.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
	outputFormat.mBytesPerPacket = 4;
	outputFormat.mFramesPerPacket = 1;
	outputFormat.mBytesPerFrame = 4;
	outputFormat.mChannelsPerFrame = 2;
	outputFormat.mBitsPerChannel = 16;

	OSStatus status = AudioQueueNewOutput(&outputFormat, AirPlayAudioQueueOutputCallback,
										  (__bridge void *)self, NULL, NULL, 0, &_audioQueue);
	if (status != noErr) {
		AirPlayAudioSetError(error, [NSString stringWithFormat:@"AudioQueueNewOutput failed: %d",
									 (int)status], status);
		return NO;
	}
	for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
		status = AudioQueueAllocateBuffer(_audioQueue, AirPlayAudioQueueBufferCapacity,
										  &_audioBuffers[index]);
		if (status != noErr) {
			AirPlayAudioSetError(error,
								 [NSString stringWithFormat:@"AudioQueueAllocateBuffer failed: %d",
								  (int)status], status);
			return NO;
		}
	}
	status = AudioQueueStart(_audioQueue, NULL);
	if (status != noErr) {
		AirPlayAudioSetError(error, [NSString stringWithFormat:@"AudioQueueStart failed: %d",
									 (int)status], status);
		return NO;
	}
	return YES;
}

- (int)bindUDPSocketWithPort:(uint16_t *)port error:(NSError **)error {
	int descriptor = socket(AF_INET, SOCK_DGRAM, 0);
	if (descriptor < 0) {
		AirPlayAudioSetError(error,
							 [NSString stringWithFormat:@"audio UDP socket failed: %s", strerror(errno)],
							 errno);
		return -1;
	}
	struct sockaddr_in address;
	memset(&address, 0, sizeof(address));
	address.sin_len = sizeof(address);
	address.sin_family = AF_INET;
	address.sin_addr.s_addr = htonl(INADDR_ANY);
	address.sin_port = 0;
	if (bind(descriptor, (struct sockaddr *)&address, sizeof(address)) < 0) {
		int savedError = errno;
		close(descriptor);
		AirPlayAudioSetError(error,
							 [NSString stringWithFormat:@"audio UDP bind failed: %s", strerror(savedError)],
							 savedError);
		return -1;
	}
	socklen_t addressLength = sizeof(address);
	if (getsockname(descriptor, (struct sockaddr *)&address, &addressLength) < 0) {
		int savedError = errno;
		close(descriptor);
		AirPlayAudioSetError(error,
							 [NSString stringWithFormat:@"audio UDP getsockname failed: %s",
							  strerror(savedError)], savedError);
		return -1;
	}
	int flags = fcntl(descriptor, F_GETFL, 0);
	if (flags < 0 || fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) < 0) {
		int savedError = errno;
		close(descriptor);
		AirPlayAudioSetError(error,
							 [NSString stringWithFormat:@"audio UDP nonblocking setup failed: %s",
							  strerror(savedError)], savedError);
		return -1;
	}
	*port = ntohs(address.sin_port);
	return descriptor;
}

- (BOOL)start:(NSError **)error {
	if (_stopped) {
		AirPlayAudioSetError(error, @"AudioToolbox receiver has already been stopped", EINVAL);
		return NO;
	}
	if (_dataSocket >= 0) {
		return YES;
	}
	NSError *audioSessionError = nil;
	AVAudioSession *audioSession = [AVAudioSession sharedInstance];
	if (![audioSession setCategory:AVAudioSessionCategoryPlayback error:&audioSessionError] ||
		![audioSession setActive:YES error:&audioSessionError]) {
		AirPlayAudioSetError(error,
							 [NSString stringWithFormat:@"AVAudioSession setup failed: %@",
							  audioSessionError.localizedDescription ?: @"unknown error"],
							 (int)audioSessionError.code);
		return NO;
	}
	if (![self createConverter:error] || ![self createAudioQueue:error]) {
		[self stop];
		return NO;
	}
	_dataSocket = [self bindUDPSocketWithPort:&_dataPort error:error];
	if (_dataSocket < 0) {
		[self stop];
		return NO;
	}
	_controlSocket = [self bindUDPSocketWithPort:&_controlPort error:error];
	if (_controlSocket < 0) {
		[self stop];
		return NO;
	}
	dispatch_queue_t queue = _ioQueue;
	_dataSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_dataSocket, 0, queue);
	_controlSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_controlSocket, 0, queue);
	if (!_dataSource || !_controlSource) {
		AirPlayAudioSetError(error, @"Could not create audio RTP dispatch sources", ENOMEM);
		[self stop];
		return NO;
	}
	dispatch_source_set_event_handler(_dataSource, ^{
		[self receiveAudioPackets];
	});
	dispatch_source_set_event_handler(_controlSource, ^{
		[self drainControlPackets];
	});
	dispatch_resume(_dataSource);
	dispatch_resume(_controlSource);
	AirReceiverLog(@"AudioToolbox receiver ready: codec %u, data UDP %u, control UDP %u",
				   _codec, self.dataPort, self.controlPort);
	return YES;
}

- (void)receiveAudioPackets {
	uint8_t packet[AirPlayAudioMaximumPacketLength];
	for (;;) {
		if (_stopped || _dataSocket < 0) {
			return;
		}
		ssize_t packetLength = recvfrom(_dataSocket, packet, sizeof(packet), 0, NULL, NULL);
		if (packetLength < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
				AirReceiverLog(@"Audio RTP recvfrom failed: %s", strerror(errno));
			}
			return;
		}
		if (packetLength < 12 || packetLength > (ssize_t)sizeof(packet)) {
			AirReceiverLog(@"Audio RTP packet rejected: %ld bytes", (long)packetLength);
			continue;
		}
		if ((packet[1] & 0x7f) != 96) {
			AirReceiverLog(@"Unsupported audio RTP payload type 0x%02x", packet[1] & 0x7f);
			continue;
		}
		uint32_t timestamp = AirPlayAudioReadUInt32BE(packet + 4);
		if (_codec == 8) {
			BOOL duplicateTimestamp = NO;
			for (NSUInteger index = 0; index < _recentAACRTimestampCount; index++) {
				if (_recentAACRTPTimestamps[index] == timestamp) {
					duplicateTimestamp = YES;
					break;
				}
			}
			if (duplicateTimestamp) {
				continue;
			}
			_recentAACRTPTimestamps[_recentAACRTimestampIndex] = timestamp;
			_recentAACRTimestampIndex = (_recentAACRTimestampIndex + 1) % 3;
			if (_recentAACRTimestampCount < 3) {
				_recentAACRTimestampCount++;
			}
		}

		size_t payloadLength = (size_t)packetLength - 12;
		if (payloadLength == sizeof(AirPlayAACNoDataMarker) &&
			memcmp(packet + 12, AirPlayAACNoDataMarker, sizeof(AirPlayAACNoDataMarker)) == 0) {
			continue;
		}
		if (_codec == 2 && payloadLength == 32) {
			AirReceiverLog(@"Ignoring ALAC setup-only packet");
			continue;
		}
		NSData *decodedPayload = [self decryptAudioPayload:packet + 12 length:payloadLength];
		if (!decodedPayload || decodedPayload.length == 0) {
			continue;
		}
		uint8_t firstByte = ((const uint8_t *)decodedPayload.bytes)[0];
		BOOL validFrame = _codec == 2 ? firstByte == 0x20 :
			(firstByte == 0x8c || firstByte == 0x8d || firstByte == 0x8e ||
			 firstByte == 0x80 || firstByte == 0x81 || firstByte == 0x82);
		if (!validFrame) {
			AirReceiverLog(@"Audio decode error: invalid codec %u frame prefix 0x%02x",
						   _codec, firstByte);
			continue;
		}
		if ((_audioPacketCount++ % 100) == 0) {
			AirReceiverLog(@"Audio RTP packet: seq %u, timestamp %u, %lu bytes",
						   AirPlayAudioReadUInt16BE(packet + 2), timestamp,
						   (unsigned long)decodedPayload.length);
		}
		[self convertAndQueueAudio:decodedPayload];
	}
}

- (NSData *)decryptAudioPayload:(const uint8_t *)input length:(size_t)length {
	size_t encryptedLength = length & ~(size_t)0x0f;
	NSMutableData *output = [NSMutableData dataWithLength:length];
	if (encryptedLength == 0) {
		if (length > 0) {
			memcpy(output.mutableBytes, input, length);
		}
		return output;
	}
	CCCryptorRef cryptor = NULL;
	CCCryptorStatus status = CCCryptorCreateWithMode(kCCDecrypt, kCCModeCBC,
													 kCCAlgorithmAES, ccNoPadding,
													 _initializationVector.bytes,
													 _key.bytes, _key.length,
													 NULL, 0, 0, 0, &cryptor);
	if (status != kCCSuccess) {
		AirReceiverLog(@"Audio AES-CBC setup failed: %d", (int)status);
		return nil;
	}
	size_t moved = 0;
	status = CCCryptorUpdate(cryptor, input, encryptedLength, output.mutableBytes,
							 encryptedLength, &moved);
	if (status == kCCSuccess && moved == encryptedLength) {
		uint8_t finalBytes[16] = {0};
		size_t finalLength = 0;
		status = CCCryptorFinal(cryptor, finalBytes, sizeof(finalBytes), &finalLength);
		memset(finalBytes, 0, sizeof(finalBytes));
		if (status == kCCSuccess && finalLength == 0 && length > encryptedLength) {
			memcpy((uint8_t *)output.mutableBytes + encryptedLength,
				   input + encryptedLength, length - encryptedLength);
		}
	}
	CCCryptorRelease(cryptor);
	if (status != kCCSuccess || moved != encryptedLength) {
		AirReceiverLog(@"Audio AES-CBC decrypt failed: %d, output %lu/%lu",
					   (int)status, (unsigned long)moved, (unsigned long)encryptedLength);
		return nil;
	}
	return output;
}

- (void)convertAndQueueAudio:(NSData *)compressedData {
	if (!_converter || !_audioQueue || compressedData.length == 0 || _stopped) {
		return;
	}
	AirPlayAudioPacketContext inputContext = {
		.bytes = compressedData.bytes,
		.length = (UInt32)compressedData.length,
		.delivered = NO
	};
	UInt32 outputPacketCount = 8192;
	UInt32 outputCapacity = AirPlayAudioQueueBufferCapacity;
	void *outputBytes = malloc(outputCapacity);
	if (!outputBytes) {
		AirReceiverLog(@"Audio decode failed: could not allocate PCM output buffer");
		return;
	}
	AudioBufferList outputBuffers;
	outputBuffers.mNumberBuffers = 1;
	outputBuffers.mBuffers[0].mNumberChannels = 2;
	outputBuffers.mBuffers[0].mDataByteSize = outputCapacity;
	outputBuffers.mBuffers[0].mData = outputBytes;
	OSStatus status = AudioConverterFillComplexBuffer(_converter, AirPlayAudioInputProc,
													  &inputContext, &outputPacketCount,
													  &outputBuffers, NULL);
	if (status != noErr) {
		AirReceiverLog(@"AudioConverterFillComplexBuffer failed: %d", (int)status);
		free(outputBytes);
		return;
	}
	UInt32 outputLength = outputBuffers.mBuffers[0].mDataByteSize;
	if (outputLength == 0) {
		free(outputBytes);
		return;
	}

	AudioQueueBufferRef queueBuffer = NULL;
	@synchronized (self) {
		for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
			if (!_audioBufferInUse[index] && _audioBuffers[index]) {
				_audioBufferInUse[index] = YES;
				queueBuffer = _audioBuffers[index];
				break;
			}
		}
	}
	if (!queueBuffer) {
		AirReceiverLog(@"Audio output underrun: all AudioQueue buffers are busy");
		free(outputBytes);
		return;
	}
	if (outputLength > queueBuffer->mAudioDataBytesCapacity) {
		AirReceiverLog(@"Audio PCM output exceeds AudioQueue buffer: %u > %u",
					   (unsigned int)outputLength,
					   (unsigned int)queueBuffer->mAudioDataBytesCapacity);
		@synchronized (self) {
			for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
				if (_audioBuffers[index] == queueBuffer) {
					_audioBufferInUse[index] = NO;
					break;
				}
			}
		}
		free(outputBytes);
		return;
	}
	memcpy(queueBuffer->mAudioData, outputBytes, outputLength);
	queueBuffer->mAudioDataByteSize = outputLength;
	free(outputBytes);
	status = AudioQueueEnqueueBuffer(_audioQueue, queueBuffer, 0, NULL);
	if (status != noErr) {
		AirReceiverLog(@"AudioQueueEnqueueBuffer failed: %d", (int)status);
		@synchronized (self) {
			for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
				if (_audioBuffers[index] == queueBuffer) {
					_audioBufferInUse[index] = NO;
					break;
				}
			}
		}
	}
}

- (void)audioBufferCompleted:(AudioQueueBufferRef)buffer {
	@synchronized (self) {
		for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
			if (_audioBuffers[index] == buffer) {
				_audioBufferInUse[index] = NO;
				return;
			}
		}
	}
}

- (void)drainControlPackets {
	uint8_t packet[2048];
	for (;;) {
		if (_stopped || _controlSocket < 0) {
			return;
		}
		ssize_t length = recvfrom(_controlSocket, packet, sizeof(packet), 0, NULL, NULL);
		if (length < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
				AirReceiverLog(@"Audio RTP control recvfrom failed: %s", strerror(errno));
			}
			return;
		}
		AirReceiverLog(@"Audio RTP control packet received: %ld bytes; retransmission is not implemented",
					   (long)length);
	}
}

- (void)stop {
	void (^cleanup)(void) = ^{
		if (self->_stopped) {
			return;
		}
		self->_stopped = YES;
		if (self->_dataSource) {
			dispatch_source_cancel(self->_dataSource);
			self->_dataSource = nil;
		}
		if (self->_controlSource) {
			dispatch_source_cancel(self->_controlSource);
			self->_controlSource = nil;
		}
		if (self->_dataSocket >= 0) {
			close(self->_dataSocket);
			self->_dataSocket = -1;
		}
		if (self->_controlSocket >= 0) {
			close(self->_controlSocket);
			self->_controlSocket = -1;
		}
		if (self->_audioQueue) {
			AudioQueueStop(self->_audioQueue, true);
			AudioQueueDispose(self->_audioQueue, true);
			self->_audioQueue = NULL;
			memset(self->_audioBuffers, 0, sizeof(self->_audioBuffers));
		}
		if (self->_converter) {
			AudioConverterDispose(self->_converter);
			self->_converter = NULL;
		}
		AirReceiverLog(@"AudioToolbox receiver stopped");
	};
	if (dispatch_get_specific(AirPlayAudioQueueKey) == AirPlayAudioQueueKey) {
		cleanup();
	} else if (_ioQueue) {
		dispatch_sync(_ioQueue, cleanup);
	} else {
		cleanup();
	}
}

- (void)dealloc {
	[self stop];
}

@end
