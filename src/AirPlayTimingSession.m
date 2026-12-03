#import "AirPlayTimingSession.h"
#import "AirReceiverLog.h"
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <stdint.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

static const uint32_t AirPlayNTPUnixEpoch = 2208988800U;

static void AirPlayTimingSetError(NSError **error, NSString *message, int code) {
	if (error) {
		*error = [NSError errorWithDomain:@"com.user.airreceiver9.timing"
								 code:code
							 userInfo:@{NSLocalizedDescriptionKey: message}];
	}
}

static void AirPlayTimingWriteTimestamp(uint8_t *bytes, uint64_t nanoseconds) {
	uint64_t seconds = nanoseconds / 1000000000ULL + AirPlayNTPUnixEpoch;
	uint64_t remainder = nanoseconds % 1000000000ULL;
	uint32_t fraction = (uint32_t)((remainder << 32) / 1000000000ULL);
	for (int index = 0; index < 4; index++) {
		bytes[index] = (uint8_t)(seconds >> (24 - index * 8));
		bytes[index + 4] = (uint8_t)(fraction >> (24 - index * 8));
	}
}

static uint64_t AirPlayTimingNowNanoseconds(void) {
	struct timeval currentTime;
	gettimeofday(&currentTime, NULL);
	return (uint64_t)currentTime.tv_sec * 1000000000ULL +
		(uint64_t)currentTime.tv_usec * 1000ULL;
}

@interface AirPlayTimingSession ()
@property (nonatomic, assign, readwrite) uint16_t localPort;
@end

@implementation AirPlayTimingSession {
	int _socketDescriptor;
	struct sockaddr_in _remoteAddress;
	dispatch_source_t _readSource;
	dispatch_source_t _timerSource;
	uint32_t _sentRequests;
	BOOL _stopped;
}

- (BOOL)isStopped {
	@synchronized (self) {
		return _stopped;
	}
}

- (instancetype)initWithPeerSocket:(int)peerSocket remotePort:(uint16_t)remotePort
							 error:(NSError **)error {
	self = [super init];
	if (!self) {
		return nil;
	}
	_socketDescriptor = -1;
	socklen_t addressLength = sizeof(_remoteAddress);
	memset(&_remoteAddress, 0, sizeof(_remoteAddress));
	if (getpeername(peerSocket, (struct sockaddr *)&_remoteAddress, &addressLength) < 0 ||
		_remoteAddress.sin_family != AF_INET) {
		AirPlayTimingSetError(error, @"Could not obtain an IPv4 peer address for NTP timing", errno);
		return nil;
	}
	_remoteAddress.sin_port = htons(remotePort);
	return self;
}

- (BOOL)start:(NSError **)error {
	if (_socketDescriptor >= 0) {
		return YES;
	}
	int socketDescriptor = socket(AF_INET, SOCK_DGRAM, 0);
	if (socketDescriptor < 0) {
		AirPlayTimingSetError(error,
							  [NSString stringWithFormat:@"NTP socket failed: %s", strerror(errno)],
							  errno);
		return NO;
	}
	struct sockaddr_in address;
	memset(&address, 0, sizeof(address));
	address.sin_len = sizeof(address);
	address.sin_family = AF_INET;
	address.sin_addr.s_addr = htonl(INADDR_ANY);
	address.sin_port = 0;
	if (bind(socketDescriptor, (struct sockaddr *)&address, sizeof(address)) < 0) {
		int savedError = errno;
		close(socketDescriptor);
		AirPlayTimingSetError(error,
							  [NSString stringWithFormat:@"NTP bind failed: %s", strerror(savedError)],
							  savedError);
		return NO;
	}
	socklen_t addressLength = sizeof(address);
	if (getsockname(socketDescriptor, (struct sockaddr *)&address, &addressLength) < 0) {
		int savedError = errno;
		close(socketDescriptor);
		AirPlayTimingSetError(error,
							  [NSString stringWithFormat:@"NTP getsockname failed: %s", strerror(savedError)],
							  savedError);
		return NO;
	}
	int flags = fcntl(socketDescriptor, F_GETFL, 0);
	if (flags >= 0) {
		fcntl(socketDescriptor, F_SETFL, flags | O_NONBLOCK);
	}
	_socketDescriptor = socketDescriptor;
	self.localPort = ntohs(address.sin_port);
	dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
	dispatch_source_t readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
														 (uintptr_t)socketDescriptor, 0, queue);
	dispatch_source_t timerSource = _remoteAddress.sin_port
		? dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue) : nil;
	if (!readSource || (_remoteAddress.sin_port && !timerSource)) {
		if (readSource) {
			dispatch_source_cancel(readSource);
		}
		if (timerSource) {
			dispatch_source_cancel(timerSource);
		}
		close(socketDescriptor);
		_socketDescriptor = -1;
		AirPlayTimingSetError(error, @"Could not create NTP timing sources", ENOMEM);
		return NO;
	}
	_readSource = readSource;
	_timerSource = timerSource;
	dispatch_source_set_event_handler(readSource, ^{
		[self receiveTimingPackets];
	});
	dispatch_source_set_cancel_handler(readSource, ^{
		close(socketDescriptor);
	});
	if (timerSource) {
		dispatch_source_set_event_handler(timerSource, ^{
			[self sendTimingRequest];
		});
		dispatch_source_set_timer(timerSource, DISPATCH_TIME_NOW, NSEC_PER_SEC / 4,
								  NSEC_PER_MSEC * 10);
	}
	dispatch_resume(readSource);
	if (timerSource) {
		dispatch_resume(timerSource);
		AirReceiverLog(@"NTP timing server listening on UDP %u; client port %u",
					   self.localPort, ntohs(_remoteAddress.sin_port));
	} else {
		AirReceiverLog(@"NTP timing server listening on UDP %u; no client timingPort supplied",
					   self.localPort);
	}
	return YES;
}

- (void)sendTimingRequest {
	if ([self isStopped] || _socketDescriptor < 0) {
		return;
	}
	uint8_t packet[32] = {
		0x80, 0xd2, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
	};
	AirPlayTimingWriteTimestamp(packet + 24, AirPlayTimingNowNanoseconds());
	ssize_t sent = sendto(_socketDescriptor, packet, sizeof(packet), 0,
						  (struct sockaddr *)&_remoteAddress, sizeof(_remoteAddress));
	if (sent != sizeof(packet)) {
		AirReceiverLog(@"NTP timing request send failed: %s", strerror(errno));
	} else {
		_sentRequests++;
	}
	uint64_t interval = _sentRequests < 8 ? NSEC_PER_SEC / 4 : 3 * NSEC_PER_SEC;
	if (_timerSource && !_stopped) {
		dispatch_source_set_timer(_timerSource, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
								  interval, NSEC_PER_MSEC * 10);
	}
}

- (void)receiveTimingPackets {
	for (;;) {
		if ([self isStopped] || _socketDescriptor < 0) {
			return;
		}
		uint8_t packet[128];
		ssize_t length = recvfrom(_socketDescriptor, packet, sizeof(packet), 0, NULL, NULL);
		if (length < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
				AirReceiverLog(@"NTP timing receive failed: %s", strerror(errno));
			}
			return;
		}
		AirReceiverLog(@"NTP timing response received: %ld bytes", (long)length);
	}
}

- (void)stop {
	@synchronized (self) {
		if (_stopped) {
			return;
		}
		_stopped = YES;
		if (_timerSource) {
			dispatch_source_cancel(_timerSource);
			_timerSource = nil;
		}
		if (_readSource) {
			dispatch_source_cancel(_readSource);
			_readSource = nil;
		} else if (_socketDescriptor >= 0) {
			close(_socketDescriptor);
		}
		_socketDescriptor = -1;
	}
	AirReceiverLog(@"NTP timing session stopped");
}

- (void)dealloc {
	[self stop];
}

@end
