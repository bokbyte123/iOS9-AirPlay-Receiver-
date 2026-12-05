#import "AirPlayAudioReceiver.h"
#import "AirReceiverLog.h"
#import "AirPlayVideoDiagnostics.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CommonCrypto/CommonCryptor.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <netinet/in.h>
#import <stdint.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

static const NSUInteger AirPlayAudioMaximumPacketLength = 65536;
static const UInt32 AirPlayAudioQueueBufferCapacity = 32768;
static const UInt64 AirPlayAudioPrebufferBytes = 44100ULL * 4ULL * 120ULL / 1000ULL;
static const UInt32 AirPlayAudioQueueChunkSize = 4096;
enum { AirPlayAudioQueueBufferCount = 16 };
static const uint8_t AirPlayALACMagicCookie[] = {
	0x00, 0x00, 0x00, 0x24, 0x61, 0x6c, 0x61, 0x63,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x60,
	0x00, 0x10, 0x28, 0x0a, 0x0e, 0x02, 0x00, 0xff,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
	0x00, 0x00, 0xac, 0x44
};
static const uint8_t AirPlayAACELDMagicCookie[] = { 0xf8, 0xe8, 0x50, 0x00 };
static const uint8_t AirPlayAACELDESDSCookie[] = {
	0x03, 0x1b, 0x00, 0x01, 0x00, 0x04, 0x13, 0x40, 0x15,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
	0x05, 0x04, 0xf8, 0xe8, 0x50, 0x00, 0x06, 0x01, 0x02
};
static const uint8_t AirPlayAACNoDataMarker[] = { 0x00, 0x68, 0x34, 0x00 };
static const OSStatus kAirPlayNoMoreData = (OSStatus)0x6e6d6474;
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
		return kAirPlayNoMoreData;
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
- (BOOL)createAudioCryptor:(NSError **)error;
- (BOOL)createConverterForAACELDVariant:(NSUInteger)variant error:(NSError **)error;
- (BOOL)decryptAudioPayload:(const uint8_t *)input length:(size_t)length
					 output:(uint8_t *)output outputLength:(size_t *)outputLength;
- (void)convertAndQueueAudioBytes:(const uint8_t *)compressedData length:(size_t)compressedLength;
- (void)recordAudioDrop;
- (void)recordAudioUnderrun;
- (void)logAudioStatistics;
- (void)tryNextAACELDConverterVariant;
- (void)enqueuePCMChunk:(const uint8_t *)pcmBytes length:(UInt32)outputLength;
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
	UInt32 _audioBufferEnqueuedSizes[AirPlayAudioQueueBufferCount];
	CCCryptorRef _audioCryptor;
	uint8_t *_audioDecryptBuffer;
	uint8_t *_converterOutputBuffer;
	uint8_t *_pcmAccumulator;
	UInt32 _pcmAccumulatorLength;
	dispatch_source_t _noPacketTimer;
	dispatch_source_t _statsTimer;
	UInt64 _queuedAudioBytes;
	NSUInteger _queuedAudioBufferCount;
	BOOL _audioQueueStarted;
	BOOL _didLogFirstRTPPacket;
	uint32_t _recentAACRTPTimestamps[3];
	NSUInteger _recentAACRTimestampCount;
	NSUInteger _recentAACRTimestampIndex;
	uint64_t _audioPacketCount;
	uint64_t _audioDecodedCount;
	uint64_t _audioPCMFrameCount;
	uint64_t _audioEnqueuedCount;
	uint64_t _audioUnderrunCount;
	uint64_t _audioDropCount;
	NSUInteger _converterCallCount;
	NSUInteger _aacFramesWithoutPCM;
	NSUInteger _converterVariant;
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
	return [self createConverterForAACELDVariant:0 error:error];
}

- (BOOL)createConverterForAACELDVariant:(NSUInteger)variant error:(NSError **)error {
	AudioStreamBasicDescription inputFormat;
	memset(&inputFormat, 0, sizeof(inputFormat));
	inputFormat.mSampleRate = 44100.0;
	inputFormat.mFormatID = _codec == 2 ? kAudioFormatAppleLossless : kAudioFormatMPEG4AAC_ELD;
	inputFormat.mFormatFlags = (_codec == 8 && variant == 2) ? 39 : 0;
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

	AudioConverterRef newConverter = NULL;
	OSStatus status = AudioConverterNew(&inputFormat, &outputFormat, &newConverter);
	AirReceiverLog(@"AudioConverterNew variant=%lu OSStatus=%d",
		(unsigned long)variant, (int)status);
	if (status != noErr) {
		AirPlayAudioSetError(error, [NSString stringWithFormat:@"AudioConverterNew failed: %d",
									 (int)status], status);
		return NO;
	}
	const void *cookie = _codec == 2 ? AirPlayALACMagicCookie :
		(variant == 1 ? AirPlayAACELDESDSCookie : AirPlayAACELDMagicCookie);
	UInt32 cookieLength = _codec == 2 ? (UInt32)sizeof(AirPlayALACMagicCookie) :
		(variant == 1 ? (UInt32)sizeof(AirPlayAACELDESDSCookie) :
		 (UInt32)sizeof(AirPlayAACELDMagicCookie));
	status = AudioConverterSetProperty(newConverter, kAudioConverterDecompressionMagicCookie,
									   cookieLength, cookie);
	AirReceiverLog(@"AudioConverterSetProperty variant=%lu magic cookie OSStatus=%d",
		(unsigned long)variant, (int)status);
	if (status != noErr) {
		AudioConverterDispose(newConverter);
		AirPlayAudioSetError(error,
							 [NSString stringWithFormat:@"AudioConverter codec cookie rejected: %d",
							  (int)status], status);
		return NO;
	}
	if (_converter) {
		AudioConverterDispose(_converter);
	}
	_converter = newConverter;
	_converterVariant = variant;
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
	AirReceiverLog(@"AudioQueueNewOutput OSStatus=%d", (int)status);
	if (status != noErr) {
		AirPlayAudioSetError(error, [NSString stringWithFormat:@"AudioQueueNewOutput failed: %d",
									 (int)status], status);
		return NO;
	}
	for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
		status = AudioQueueAllocateBuffer(_audioQueue, AirPlayAudioQueueBufferCapacity,
										  &_audioBuffers[index]);
		AirReceiverLog(@"AudioQueueAllocateBuffer[%u] OSStatus=%d", (unsigned int)index, (int)status);
		if (status != noErr) {
			AirPlayAudioSetError(error,
								 [NSString stringWithFormat:@"AudioQueueAllocateBuffer failed: %d",
								  (int)status], status);
			return NO;
		}
	}
	return YES;
}

- (BOOL)createAudioCryptor:(NSError **)error {
	CCCryptorStatus status = CCCryptorCreateWithMode(kCCDecrypt, kCCModeCBC,
		kCCAlgorithmAES, ccNoPadding, _initializationVector.bytes, _key.bytes, _key.length,
		NULL, 0, 0, 0, &_audioCryptor);
	AirReceiverLog(@"Audio AES-CBC cryptor create status=%d", (int)status);
	if (status != kCCSuccess) {
		AirPlayAudioSetError(error, [NSString stringWithFormat:@"Audio AES-CBC cryptor setup failed: %d",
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
	if (![self createConverter:error] || ![self createAudioQueue:error] ||
		![self createAudioCryptor:error]) {
		[self stop];
		return NO;
	}
	_audioDecryptBuffer = malloc(AirPlayAudioMaximumPacketLength);
	_converterOutputBuffer = malloc(AirPlayAudioQueueBufferCapacity);
	_pcmAccumulator = malloc(AirPlayAudioQueueBufferCapacity);
	if (!_audioDecryptBuffer || !_converterOutputBuffer || !_pcmAccumulator) {
		AirPlayAudioSetError(error, @"Could not allocate reusable audio buffers", ENOMEM);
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
	_noPacketTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _ioQueue);
	dispatch_source_set_timer(_noPacketTimer, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
		DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(_noPacketTimer, ^{
		if (self->_audioPacketCount == 0) {
			AirReceiverLog(@"audio: no RTP packets from peer after 3s; advertised data port %u, control port %u",
				self.dataPort, self.controlPort);
		}
		dispatch_source_cancel(self->_noPacketTimer);
		self->_noPacketTimer = nil;
	});
	dispatch_resume(_noPacketTimer);
	_statsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _ioQueue);
	dispatch_source_set_timer(_statsTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
		NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(_statsTimer, ^{
		[self logAudioStatistics];
	});
	dispatch_resume(_statsTimer);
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
		struct sockaddr_in peerAddress;
		socklen_t peerLength = sizeof(peerAddress);
		memset(&peerAddress, 0, sizeof(peerAddress));
		ssize_t packetLength = recvfrom(_dataSocket, packet, sizeof(packet), 0,
			(struct sockaddr *)&peerAddress, &peerLength);
		if (packetLength < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
				AirReceiverLog(@"Audio RTP recvfrom failed: %s", strerror(errno));
			}
			return;
		}
		_audioPacketCount++;
		AirPlayVideoDiagnosticsRecordAudioReceive();
		uint8_t payloadType = packetLength >= 2 ? packet[1] & 0x7f : 0xff;
		if (!_didLogFirstRTPPacket) {
			char peerText[INET_ADDRSTRLEN] = {0};
			inet_ntop(AF_INET, &peerAddress.sin_addr, peerText, sizeof(peerText));
			_didLogFirstRTPPacket = YES;
			AirReceiverLog(@"audio: first RTP packet (payload type %u, size %ld, peer %s:%u)",
				payloadType, (long)packetLength, peerText,
				(unsigned int)ntohs(peerAddress.sin_port));
		}
		if (packetLength < 12 || packetLength > (ssize_t)sizeof(packet)) {
			AirReceiverLog(@"audio: RTP packet rejected: %ld bytes", (long)packetLength);
			[self recordAudioDrop];
			continue;
		}
		if (payloadType != 96) {
			AirReceiverLog(@"Unsupported audio RTP payload type 0x%02x", payloadType);
			[self recordAudioDrop];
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
				[self recordAudioDrop];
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
			[self recordAudioDrop];
			continue;
		}
		if (_codec == 2 && payloadLength == 32) {
			AirReceiverLog(@"audio: ignoring ALAC setup-only packet");
			[self recordAudioDrop];
			continue;
		}
		size_t decryptedLength = 0;
		if (![self decryptAudioPayload:packet + 12 length:payloadLength
			output:_audioDecryptBuffer outputLength:&decryptedLength] || decryptedLength == 0) {
			[self recordAudioDrop];
			continue;
		}
		uint8_t firstByte = _audioDecryptBuffer[0];
		BOOL validFrame = _codec == 2 ? firstByte == 0x20 :
			(firstByte == 0x8c || firstByte == 0x8d || firstByte == 0x8e ||
			 firstByte == 0x80 || firstByte == 0x81 || firstByte == 0x82);
		if (!validFrame) {
			AirReceiverLog(@"audio: invalid codec %u frame prefix 0x%02x",
						   _codec, firstByte);
			[self recordAudioDrop];
			continue;
		}
		if ((_audioPacketCount % 100) == 1) {
			AirReceiverLog(@"audio: RTP packet seq %u timestamp %u size %lu",
						   AirPlayAudioReadUInt16BE(packet + 2), timestamp,
						   (unsigned long)decryptedLength);
		}
		[self convertAndQueueAudioBytes:_audioDecryptBuffer length:decryptedLength];
	}
}

- (BOOL)decryptAudioPayload:(const uint8_t *)input length:(size_t)length
					 output:(uint8_t *)output outputLength:(size_t *)outputLength {
	if (length > AirPlayAudioMaximumPacketLength || !_audioCryptor || !output || !outputLength) {
		return NO;
	}
	size_t encryptedLength = length & ~(size_t)0x0f;
	if (encryptedLength == 0) {
		if (length > 0) memcpy(output, input, length);
		*outputLength = length;
		return YES;
	}
	CCCryptorStatus status = CCCryptorReset(_audioCryptor, _initializationVector.bytes);
	if (status != kCCSuccess) {
		AirReceiverLog(@"ERR | audio AES-CBC reset failed: %d", (int)status);
		return NO;
	}
	size_t moved = 0;
	status = CCCryptorUpdate(_audioCryptor, input, encryptedLength, output,
							 encryptedLength, &moved);
	if (status == kCCSuccess && moved == encryptedLength && length > encryptedLength) {
		memcpy(output + encryptedLength, input + encryptedLength, length - encryptedLength);
	}
	if (status != kCCSuccess || moved != encryptedLength) {
		AirReceiverLog(@"ERR | audio AES-CBC decrypt failed: %d, output %lu/%lu",
					   (int)status, (unsigned long)moved, (unsigned long)encryptedLength);
		return NO;
	}
	*outputLength = length;
	return YES;
}

- (void)convertAndQueueAudioBytes:(const uint8_t *)compressedData length:(size_t)compressedLength {
	if (!_converter || !_audioQueue || compressedLength == 0 || _stopped) {
		return;
	}
	AirPlayAudioPacketContext inputContext = {
		.bytes = compressedData,
		.length = (UInt32)compressedLength,
		.delivered = NO
	};
	UInt32 outputPacketCount = _codec == 2 ? 352 : 480;
	UInt32 outputCapacity = outputPacketCount * 4;
	AudioBufferList outputBuffers;
	outputBuffers.mNumberBuffers = 1;
	outputBuffers.mBuffers[0].mNumberChannels = 2;
	outputBuffers.mBuffers[0].mDataByteSize = outputCapacity;
	outputBuffers.mBuffers[0].mData = _converterOutputBuffer;
	OSStatus status = AudioConverterFillComplexBuffer(_converter, AirPlayAudioInputProc,
													  &inputContext, &outputPacketCount,
													  &outputBuffers, NULL);
	_converterCallCount++;
	if (status != noErr && status != kAirPlayNoMoreData) {
		AirReceiverLog(@"AudioConverterFillComplexBuffer OSStatus=%d", (int)status);
		AirReceiverLog(@"ERR | AudioConverterFillComplexBuffer failed: %d", (int)status);
		[self recordAudioDrop];
		return;
	}
	if (_converterCallCount <= 3) {
		AirReceiverLog(@"AudioConverterFillComplexBuffer OSStatus=%d", (int)status);
	}
	UInt32 outputLength = outputPacketCount * 4;
	if (outputPacketCount == 0) {
		if (_codec == 8 && ++_aacFramesWithoutPCM >= 20) {
			[self tryNextAACELDConverterVariant];
		}
		return;
	}
	_aacFramesWithoutPCM = 0;
	AirPlayVideoDiagnosticsRecordAudioDecode();
	@synchronized (self) {
		_audioDecodedCount++;
		_audioPCMFrameCount += outputPacketCount;
	}
	if (_codec == 8 && _converterVariant > 0) {
		AirReceiverLog(@"AAC-ELD converter variant %lu produced PCM",
			(unsigned long)_converterVariant);
	}
	if (outputLength > AirPlayAudioQueueBufferCapacity - _pcmAccumulatorLength) {
		if (_pcmAccumulatorLength) [self enqueuePCMChunk:_pcmAccumulator length:_pcmAccumulatorLength];
		_pcmAccumulatorLength = 0;
	}
	memcpy(_pcmAccumulator + _pcmAccumulatorLength, _converterOutputBuffer, outputLength);
	_pcmAccumulatorLength += outputLength;
	while (_pcmAccumulatorLength >= AirPlayAudioQueueChunkSize) {
		[self enqueuePCMChunk:_pcmAccumulator length:AirPlayAudioQueueChunkSize];
		_pcmAccumulatorLength -= AirPlayAudioQueueChunkSize;
		if (_pcmAccumulatorLength) {
			memmove(_pcmAccumulator, _pcmAccumulator + AirPlayAudioQueueChunkSize, _pcmAccumulatorLength);
		}
	}
}

- (void)tryNextAACELDConverterVariant {
	NSUInteger variant = _converterVariant + 1;
	while (variant <= 2) {
		NSError *error = nil;
		if ([self createConverterForAACELDVariant:variant error:&error]) {
			_aacFramesWithoutPCM = 0;
			AirReceiverLog(@"AAC-ELD converter variant %lu selected",
				(unsigned long)variant);
			return;
		}
		AirReceiverLog(@"ERR | AAC-ELD converter variant %lu failed: %@",
			(unsigned long)variant, error.localizedDescription ?: @"unknown error");
		variant++;
	}
	_aacFramesWithoutPCM = 0;
	_converterVariant = 2;
}

- (void)enqueuePCMChunk:(const uint8_t *)pcmBytes length:(UInt32)outputLength {
	AudioQueueBufferRef queueBuffer = NULL;
	OSStatus status = noErr;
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
		AirReceiverLog(@"Audio underrun: all AudioQueue buffers are busy");
		[self recordAudioUnderrun];
		[self recordAudioDrop];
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
		[self recordAudioDrop];
		return;
	}
	memcpy(queueBuffer->mAudioData, pcmBytes, outputLength);
	queueBuffer->mAudioDataByteSize = outputLength;
	NSUInteger bufferIndex = 0;
	@synchronized (self) {
		for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
			if (_audioBuffers[index] == queueBuffer) {
				bufferIndex = index;
				break;
			}
		}
		_audioBufferEnqueuedSizes[bufferIndex] = outputLength;
		_queuedAudioBufferCount++;
		_queuedAudioBytes += outputLength;
	}
	status = AudioQueueEnqueueBuffer(_audioQueue, queueBuffer, 0, NULL);
	AirReceiverLog(@"AudioQueueEnqueueBuffer OSStatus=%d", (int)status);
	if (status != noErr) {
		AirReceiverLog(@"ERR | AudioQueueEnqueueBuffer failed: %d", (int)status);
		@synchronized (self) {
			_audioBufferInUse[bufferIndex] = NO;
			_audioBufferEnqueuedSizes[bufferIndex] = 0;
			if (_queuedAudioBufferCount) _queuedAudioBufferCount--;
			if (_queuedAudioBytes >= outputLength) _queuedAudioBytes -= outputLength;
		}
		[self recordAudioDrop];
		return;
	}
	AirPlayVideoDiagnosticsRecordAudioEnqueued();
	@synchronized (self) {
		_audioEnqueuedCount++;
	}
	BOOL shouldStart = NO;
	UInt64 queuedBytes = 0;
	@synchronized (self) {
		shouldStart = !_audioQueueStarted && _queuedAudioBytes >= AirPlayAudioPrebufferBytes;
		queuedBytes = _queuedAudioBytes;
	}
	if (shouldStart) {
		NSError *audioSessionError = nil;
		AVAudioSession *audioSession = [AVAudioSession sharedInstance];
		if (![audioSession setCategory:AVAudioSessionCategoryPlayback error:&audioSessionError] ||
			![audioSession setActive:YES error:&audioSessionError]) {
			AirReceiverLog(@"ERR | AVAudioSession activation before AudioQueueStart failed: %@",
				audioSessionError.localizedDescription ?: @"unknown error");
			return;
		}
		status = AudioQueueStart(_audioQueue, NULL);
		AirReceiverLog(@"AudioQueueStart after %.0fms prebuffer OSStatus=%d",
			(double)queuedBytes * 1000.0 / (44100.0 * 4.0), (int)status);
		if (status == noErr) {
			@synchronized (self) { _audioQueueStarted = YES; }
		} else {
			AirReceiverLog(@"ERR | AudioQueueStart failed: %d", (int)status);
		}
	}
}

- (void)audioBufferCompleted:(AudioQueueBufferRef)buffer {
	BOOL underrun = NO;
	@synchronized (self) {
		for (UInt32 index = 0; index < AirPlayAudioQueueBufferCount; index++) {
			if (_audioBuffers[index] == buffer) {
				_audioBufferInUse[index] = NO;
				UInt32 completedBytes = _audioBufferEnqueuedSizes[index];
				_audioBufferEnqueuedSizes[index] = 0;
				if (_queuedAudioBufferCount) _queuedAudioBufferCount--;
				if (_queuedAudioBytes >= completedBytes) _queuedAudioBytes -= completedBytes;
				underrun = _audioQueueStarted && _queuedAudioBufferCount == 0;
				break;
			}
		}
	}
	if (underrun) {
		AirReceiverLog(@"Audio underrun: AudioQueue drained before another PCM buffer was ready");
		[self recordAudioUnderrun];
	}
}

- (void)recordAudioDrop {
	@synchronized (self) {
		_audioDropCount++;
	}
	AirPlayVideoDiagnosticsRecordAudioDrop();
}

- (void)recordAudioUnderrun {
	@synchronized (self) {
		_audioUnderrunCount++;
	}
	AirPlayVideoDiagnosticsRecordAudioUnderrun();
}

- (void)logAudioStatistics {
	uint64_t rx = 0, decoded = 0, pcmFrames = 0, enqueued = 0, underrun = 0, drop = 0;
	@synchronized (self) {
		rx = _audioPacketCount;
		decoded = _audioDecodedCount;
		pcmFrames = _audioPCMFrameCount;
		enqueued = _audioEnqueuedCount;
		underrun = _audioUnderrunCount;
		drop = _audioDropCount;
	}
	AirReceiverLog(@"audio: rx=%llu decoded=%llu pcmFrames=%llu enqueued=%llu underrun=%llu drop=%llu",
		(unsigned long long)rx, (unsigned long long)decoded, (unsigned long long)pcmFrames,
		(unsigned long long)enqueued, (unsigned long long)underrun, (unsigned long long)drop);
}

- (void)setVolumeDecibels:(float)volume {
	volume = MIN(0.0f, MAX(-144.0f, volume));
	Float32 linearVolume = volume <= -144.0f ? 0.0f : powf(10.0f, volume / 20.0f);
	dispatch_async(_ioQueue, ^{
		if (!self->_audioQueue) return;
		OSStatus status = AudioQueueSetParameter(self->_audioQueue, kAudioQueueParam_Volume,
			linearVolume);
		AirReceiverLog(@"AudioQueueSetParameter(volume=%.6f) OSStatus=%d", linearVolume, (int)status);
		if (status != noErr) {
			AirReceiverLog(@"ERR | AudioQueueSetParameter(volume) failed: %d", (int)status);
		}
	});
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
		if (self->_noPacketTimer) {
			dispatch_source_cancel(self->_noPacketTimer);
			self->_noPacketTimer = nil;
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
		if (self->_audioCryptor) {
			CCCryptorRelease(self->_audioCryptor);
			self->_audioCryptor = NULL;
		}
		free(self->_audioDecryptBuffer);
		self->_audioDecryptBuffer = NULL;
		free(self->_converterOutputBuffer);
		self->_converterOutputBuffer = NULL;
		free(self->_pcmAccumulator);
		self->_pcmAccumulator = NULL;
		self->_pcmAccumulatorLength = 0;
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
