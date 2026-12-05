#import "AirPlayServer.h"
#import "AirPlayPairingSession.h"
#import "AirPlayFairPlaySession.h"
#import "AirPlayMirrorReceiver.h"
#import "AirPlayAudioReceiver.h"
#import "AirPlayTimingSession.h"
#import "AirReceiverIdentity.h"
#import "AirReceiverLog.h"
#import "Discovery.h"
#import "AirPlayConfig.h"
#import "AirPlayDisplayProfile.h"
#import "AirPlayVideoDiagnostics.h"
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

static const NSUInteger AirPlayMaximumHeaderSize = 65536;
static const NSUInteger AirPlayMaximumBodySize = 1024 * 1024;
static const uint16_t AirPlayServerPort = 7000;

static BOOL AirPlayStringsEqual(const char *left, const char *right) {
	const volatile unsigned char *leftByte = (const volatile unsigned char *)left;
	const volatile unsigned char *rightByte = (const volatile unsigned char *)right;
	while (*leftByte && *leftByte == *rightByte) {
		leftByte++;
		rightByte++;
	}
	return *leftByte == *rightByte;
}

@interface AirPlayServer ()
@property (nonatomic, assign) int listeningSocket;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t acceptSource;
- (BOOL)sendServerInfoToSocket:(int)socketDescriptor
				   requestBody:(NSData *)requestBody
				   contentType:(NSString *)contentType
			  responseProtocol:(NSString *)protocol
						  cseq:(NSString *)cseq
					keepAlive:(BOOL)keepAlive;
- (BOOL)sendStatus:(NSInteger)status
			reason:(NSString *)reason
			  body:(NSData *)body
		  toSocket:(int)socketDescriptor;
- (BOOL)sendStatus:(NSInteger)status
			reason:(NSString *)reason
		  protocol:(NSString *)protocol
			   cseq:(NSString *)cseq
	   extraHeader:(NSString *)extraHeader
	   contentType:(NSString *)contentType
			  body:(NSData *)body
		  keepAlive:(BOOL)keepAlive
		   logHex:(BOOL)logHex
		  toSocket:(int)socketDescriptor;
@end

@implementation AirPlayServer

- (instancetype)init {
	self = [super init];
	if (self) {
		_listeningSocket = -1;
	}
	return self;
}

- (BOOL)start {
	if (self.acceptSource) {
		return YES;
	}

	int serverSocket = socket(AF_INET, SOCK_STREAM, 0);
	if (serverSocket < 0) {
		AirReceiverLog(@"socket() failed: %s", strerror(errno));
		return NO;
	}

	int enabled = 1;
	setsockopt(serverSocket, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));
	setsockopt(serverSocket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));

	struct sockaddr_in address;
	address.sin_len = sizeof(address);
	address.sin_family = AF_INET;
	address.sin_port = htons(AirPlayServerPort);
	address.sin_addr.s_addr = htonl(INADDR_ANY);
	for (NSUInteger index = 0; index < sizeof(address.sin_zero); index++) {
		address.sin_zero[index] = 0;
	}
	if (bind(serverSocket, (struct sockaddr *)&address, sizeof(address)) < 0 ||
		listen(serverSocket, 8) < 0) {
		int listenError = errno;
		AirReceiverLog(@"Could not listen on TCP 7000: %s; server closing listener fd=%d",
					   strerror(listenError), serverSocket);
		close(serverSocket);
		return NO;
	}

	int flags = fcntl(serverSocket, F_GETFL, 0);
	if (flags >= 0) {
		fcntl(serverSocket, F_SETFL, flags | O_NONBLOCK);
	}

	self.listeningSocket = serverSocket;
	self.queue = dispatch_queue_create("com.user.airreceiver9.http", DISPATCH_QUEUE_SERIAL);
	self.acceptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
											  (uintptr_t)serverSocket, 0, self.queue);
	if (!self.acceptSource) {
		AirReceiverLog(@"Could not create TCP accept source; server closing listener fd=%d",
					   serverSocket);
		close(serverSocket);
		self.listeningSocket = -1;
		return NO;
	}
	dispatch_source_set_event_handler(self.acceptSource, ^{
		[self acceptConnections];
	});
	dispatch_source_set_cancel_handler(self.acceptSource, ^{
		AirReceiverLog(@"Server closing listening socket fd=%d: listener stopped", serverSocket);
		close(serverSocket);
	});
	dispatch_resume(self.acceptSource);
	AirReceiverLog(@"Listening for AirPlay HTTP on TCP port 7000");
	return YES;
}

- (void)acceptConnections {
	for (;;) {
		struct sockaddr_in peerAddress;
		socklen_t peerAddressLength = sizeof(peerAddress);
		memset(&peerAddress, 0, sizeof(peerAddress));
		int clientSocket = accept(self.listeningSocket, (struct sockaddr *)&peerAddress,
								  &peerAddressLength);
		if (clientSocket < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
				AirReceiverLog(@"accept() failed: %s", strerror(errno));
			}
			return;
		}
		char peerAddressText[INET_ADDRSTRLEN] = {0};
		inet_ntop(AF_INET, &peerAddress.sin_addr, peerAddressText, sizeof(peerAddressText));
		NSString *connectionTag = [NSString stringWithFormat:@"fd=%d peer=%s:%u",
								   clientSocket, peerAddressText,
								   (unsigned int)ntohs(peerAddress.sin_port)];
		AirReceiverLog(@"Socket accept: %@ on TCP %u; awaiting request bytes",
					   connectionTag, (unsigned int)AirPlayServerPort);
		int enabled = 1;
		if (setsockopt(clientSocket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) < 0) {
			AirReceiverLog(@"Socket %@ could not set SO_NOSIGPIPE: %s",
						   connectionTag, strerror(errno));
		}
		if (setsockopt(clientSocket, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled)) < 0) {
			AirReceiverLog(@"Socket %@ could not set TCP_NODELAY: %s",
						   connectionTag, strerror(errno));
		}
		dispatch_queue_attr_t clientAttributes = dispatch_queue_attr_make_with_qos_class(
			DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
		dispatch_queue_t clientQueue = dispatch_queue_create(
			[[NSString stringWithFormat:@"com.user.airreceiver9.rtsp.%d", clientSocket] UTF8String],
			clientAttributes);
		dispatch_async(clientQueue, ^{
			[self handleClient:clientSocket connectionTag:connectionTag];
		});
	}
}

- (ssize_t)receiveFromSocket:(int)socketDescriptor
					  buffer:(void *)buffer
					  length:(size_t)length
					   phase:(NSString *)phase
				   socketErrno:(int *)socketError {
	errno = 0;
	ssize_t count = recv(socketDescriptor, buffer, length, 0);
	int savedError = count < 0 ? errno : 0;
	if (socketError) {
		*socketError = savedError;
	}
	if (count >= 0 || (savedError != EINTR && savedError != EAGAIN &&
					   savedError != EWOULDBLOCK && savedError != ETIMEDOUT)) {
		AirReceiverLog(@"Socket fd=%d recv (%@): %ld/%lu bytes, errno=%d (%s)",
					   socketDescriptor, phase, (long)count, (unsigned long)length,
					   savedError, savedError ? strerror(savedError) : "none");
	}
	return count;
}

- (ssize_t)findHeaderEndInBuffer:(const char *)buffer length:(size_t)length {
	if (length < 4) {
		return -1;
	}
	for (size_t index = 0; index <= length - 4; index++) {
		if (buffer[index] == '\r' && buffer[index + 1] == '\n' &&
			buffer[index + 2] == '\r' && buffer[index + 3] == '\n') {
			return (ssize_t)(index + 4);
		}
	}
	return -1;
}

- (NSUInteger)contentLengthFromHeaders:(char *)headers {
	char *line = strstr(headers, "\r\n");
	if (!line) {
		return 0;
	}
	line += 2;
	while (*line) {
		char *lineEnd = strstr(line, "\r\n");
		if (!lineEnd || lineEnd == line) {
			break;
		}
		if ((size_t)(lineEnd - line) > 15 && strncasecmp(line, "Content-Length:", 15) == 0) {
			char *value = line + 15;
			while (*value == ' ' || *value == '\t') {
				value++;
			}
			char *end = NULL;
			unsigned long parsed = strtoul(value, &end, 10);
			while (end && (*end == ' ' || *end == '\t')) {
				end++;
			}
			if (end == value || (end && *end != '\r') || parsed > AirPlayMaximumBodySize) {
				return NSUIntegerMax;
			}
			return (NSUInteger)parsed;
		}
		line = lineEnd + 2;
	}
	return 0;
}

- (NSString *)headerValue:(NSString *)name inHeaders:(char *)headers {
	char *line = strstr(headers, "\r\n");
	if (!line) {
		return nil;
	}
	line += 2;
	const char *headerName = [name UTF8String];
	size_t nameLength = strlen(headerName);
	while (*line) {
		char *lineEnd = strstr(line, "\r\n");
		if (!lineEnd || lineEnd == line) {
			break;
		}
		if ((size_t)(lineEnd - line) > nameLength &&
			strncasecmp(line, headerName, nameLength) == 0 &&
			line[nameLength] == ':') {
			char *value = line + nameLength + 1;
			while (value < lineEnd && (*value == ' ' || *value == '\t')) {
				value++;
			}
			return [[NSString alloc] initWithBytes:value
											length:(NSUInteger)(lineEnd - value)
										  encoding:NSUTF8StringEncoding];
		}
		line = lineEnd + 2;
	}
	return nil;
}

- (void)logHeaders:(char *)headers {
	char *line = strstr(headers, "\r\n");
	if (!line) {
		return;
	}
	line += 2;
	while (*line) {
		char *lineEnd = strstr(line, "\r\n");
		if (!lineEnd || lineEnd == line) {
			break;
		}
		BOOL isRelevant =
			strncasecmp(line, "CSeq:", 5) == 0 ||
			strncasecmp(line, "Content-Type:", 13) == 0 ||
			strncasecmp(line, "Content-Length:", 15) == 0 ||
			strncasecmp(line, "Transport:", 10) == 0 ||
			strncasecmp(line, "Session:", 8) == 0 ||
			strncasecmp(line, "User-Agent:", 11) == 0 ||
			strncasecmp(line, "X-Apple-Session-ID:", 19) == 0 ||
			strncasecmp(line, "X-Apple-Stream-ID:", 18) == 0;
		if (isRelevant) {
			NSString *header = [[NSString alloc] initWithBytes:line
														length:(NSUInteger)(lineEnd - line)
													  encoding:NSUTF8StringEncoding];
			if (header) {
				AirReceiverLog(@"HTTP header: %@", header);
			}
		}
		line = lineEnd + 2;
	}
}

- (void)logRejectedBuffer:(const char *)buffer length:(size_t)length reason:(NSString *)reason {
	NSMutableString *hex = [NSMutableString string];
	size_t count = MIN(length, (size_t)64);
	for (size_t index = 0; index < count; index++) {
		[hex appendFormat:@"%02X%@", (unsigned char)buffer[index],
		 (index + 1 == count) ? @"" : @" "];
	}
	AirReceiverLog(@"Rejected request (%@): %lu bytes read; first %lu bytes: %@",
				   reason, (unsigned long)length, (unsigned long)count, hex);
}

- (void)logUnknownRequestBody:(const void *)body length:(NSUInteger)length {
	const uint8_t *bytes = body;
	NSMutableString *hex = [NSMutableString string];
	size_t count = MIN(length, (NSUInteger)64);
	for (size_t index = 0; index < count; index++) {
		[hex appendFormat:@"%02X%@", bytes[index], (index + 1 == count) ? @"" : @" "];
	}
	AirReceiverLog(@"Unsupported request body: %lu bytes; first %lu bytes: %@",
				   (unsigned long)length, (unsigned long)count, hex);
}

- (void)handleClient:(int)clientSocket connectionTag:(NSString *)connectionTag {
	struct timeval timeout;
	timeout.tv_sec = 30;
	timeout.tv_usec = 0;
	if (setsockopt(clientSocket, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) < 0) {
		AirReceiverLog(@"Socket %@ could not set receive timeout: %s", connectionTag, strerror(errno));
	}
	if (setsockopt(clientSocket, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) < 0) {
		AirReceiverLog(@"Socket %@ could not set send timeout: %s", connectionTag, strerror(errno));
	}
	NSError *identityError = nil;
	NSData *receiverSecretKey = [AirReceiverIdentity secretKeyData:&identityError];
	AirPlayPairingSession *pairingSession = receiverSecretKey
		? [[AirPlayPairingSession alloc] initWithReceiverSecretKey:receiverSecretKey] : nil;
	AirPlayFairPlaySession *fairPlaySession = [[AirPlayFairPlaySession alloc] init];
	AirPlayMirrorReceiver *mirrorReceiver = nil;
	AirPlayAudioReceiver *audioReceiver = nil;
	AirPlayTimingSession *timingSession = nil;
	NSData *audioKey = nil;
	NSData *audioIVData = nil;
	NSData *mirrorDecryptedKey = nil;
	NSData *mirrorECDHSecret = nil;
	if (!pairingSession) {
		AirReceiverLog(@"Pairing session unavailable: %@", identityError ?: @"invalid receiver key");
	}
	if (!fairPlaySession) {
		AirReceiverLog(@"FairPlay session allocation failed");
	}

	size_t capacity = AirPlayMaximumHeaderSize + AirPlayMaximumBodySize;
	char *buffer = calloc(1, capacity + 1);
	if (!buffer) {
		AirReceiverLog(@"Server closing socket %@: request buffer allocation failed", connectionTag);
		close(clientSocket);
		return;
	}

	size_t received = 0;
	BOOL continueConnection = YES;
	NSString *closeReason = @"request loop completed";
	NSDate *infoHoldUntil = nil;
	NSDate *lastResponseTime = nil;
	NSString *lastResponseMethod = nil;
	while (continueConnection) {
		ssize_t headerEnd = [self findHeaderEndInBuffer:buffer length:received];
		while (headerEnd < 0 && received < AirPlayMaximumHeaderSize) {
			int receiveError = 0;
			ssize_t count = [self receiveFromSocket:clientSocket buffer:buffer + received
				length:AirPlayMaximumHeaderSize - received phase:@"request headers"
				socketErrno:&receiveError];
			if (count < 0 && receiveError == EINTR) {
				continue;
			}
			if (count < 0 && (receiveError == EAGAIN || receiveError == EWOULDBLOCK ||
							  receiveError == ETIMEDOUT)) {
				continue;
			}
			if (count <= 0) {
				if (count == 0) {
					closeReason = @"peer closed connection while awaiting request headers";
				} else {
					closeReason = [NSString stringWithFormat:@"request-header receive failed: %s",
								   strerror(receiveError)];
				}
				if (count == 0) {
					if (lastResponseTime) {
						NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:lastResponseTime];
						AirReceiverLog(@"Socket %@ peer closed after %@ response; elapsed %.3f seconds",
									   connectionTag, lastResponseMethod, elapsed);
					}
					AirReceiverLog(@"Socket %@ peer closed: %@", connectionTag, closeReason);
				} else {
					AirReceiverLog(@"Socket %@ receive ended: %@", connectionTag, closeReason);
				}
				continueConnection = NO;
				break;
			}
			received += (size_t)count;
			headerEnd = [self findHeaderEndInBuffer:buffer length:received];
		}

		if (!continueConnection) {
			break;
		}
		if (headerEnd < 0 || (NSUInteger)headerEnd > AirPlayMaximumHeaderSize) {
			[self logRejectedBuffer:buffer length:received reason:@"invalid or oversized headers"];
			closeReason = @"invalid or oversized request headers";
			[self sendStatus:431 reason:@"Request Header Fields Too Large" body:nil toSocket:clientSocket];
			break;
		}

		buffer[headerEnd - 2] = '\0';
		char method[16];
		char path[1024];
		char requestVersion[16] = "HTTP/1.1";
		int requestLineFields = sscanf(buffer, "%15s %1023s %15s", method, path, requestVersion);
		if (requestLineFields < 2) {
			[self logRejectedBuffer:buffer length:received reason:@"malformed request line"];
			closeReason = @"malformed request line";
			[self sendStatus:400 reason:@"Bad Request" body:nil toSocket:clientSocket];
			break;
		}
		if (requestLineFields < 3) {
			strlcpy(requestVersion, "HTTP/1.1", sizeof(requestVersion));
		}
		NSString *responseProtocol = [NSString stringWithUTF8String:requestVersion];
		if (![responseProtocol isEqualToString:@"RTSP/1.0"] &&
			![responseProtocol isEqualToString:@"HTTP/1.1"]) {
			[self logRejectedBuffer:buffer length:received reason:@"unsupported request protocol"];
			closeReason = @"unsupported request protocol";
			[self sendStatus:400 reason:@"Bad Request" body:nil toSocket:clientSocket];
			break;
		}
		NSString *cseq = [self headerValue:@"CSeq" inHeaders:buffer];
		if (cseq.length > 0) {
			NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
			if ([cseq rangeOfCharacterFromSet:nonDigits].location != NSNotFound) {
				AirReceiverLog(@"Ignoring malformed CSeq response header");
				cseq = nil;
			}
		}

		@try {
			AirReceiverLog(@"AirPlay request: %s %s %s", method, path, requestVersion);
			[self logHeaders:buffer];
			NSUInteger contentLength = [self contentLengthFromHeaders:buffer];
			if (contentLength == NSUIntegerMax) {
				[self logRejectedBuffer:buffer length:received reason:@"invalid or oversized Content-Length"];
				closeReason = @"invalid or oversized Content-Length";
				[self sendStatus:413 reason:@"Payload Too Large" protocol:responseProtocol cseq:cseq
					 extraHeader:nil contentType:nil body:nil keepAlive:NO logHex:NO
					 toSocket:clientSocket];
				break;
			}

			size_t requestLength = (size_t)headerEnd + contentLength;
			while (received < requestLength) {
				int receiveError = 0;
				ssize_t count = [self receiveFromSocket:clientSocket buffer:buffer + received
					length:MIN(capacity - received, requestLength - received)
					phase:@"binary request body" socketErrno:&receiveError];
				if (count < 0 && receiveError == EINTR) {
					continue;
				}
				if (count < 0 && (receiveError == EAGAIN || receiveError == EWOULDBLOCK ||
								  receiveError == ETIMEDOUT)) {
					continue;
				}
				if (count <= 0) {
					AirReceiverLog(@"Incomplete binary request body: received %lu of %lu bytes",
								   (unsigned long)(received - (size_t)headerEnd),
								   (unsigned long)contentLength);
					closeReason = count == 0 ? @"peer closed during request body" :
						[NSString stringWithFormat:@"request-body receive failed: %s",
						 strerror(receiveError)];
					[self sendStatus:400 reason:@"Bad Request" protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:nil body:nil keepAlive:NO logHex:NO
						 toSocket:clientSocket];
					continueConnection = NO;
					break;
				}
				received += (size_t)count;
			}
			if (!continueConnection) {
				break;
			}

			AirReceiverLog(@"HTTP request body length: %lu", (unsigned long)contentLength);
			NSString *connectionHeader = [self headerValue:@"Connection" inHeaders:buffer];
			BOOL keepAlive = ![connectionHeader.lowercaseString containsString:@"close"];
			if (infoHoldUntil && [[NSDate date] compare:infoHoldUntil] == NSOrderedAscending) {
				keepAlive = YES;
			}
			BOOL responseWriteFailed = NO;
			if (AirPlayStringsEqual(method, "OPTIONS")) {
				[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
					 extraHeader:@"Public: OPTIONS, GET_PARAMETER, SET_PARAMETER, SETUP, RECORD, TEARDOWN, FLUSH, POST\r\n"
					contentType:nil body:nil keepAlive:keepAlive logHex:NO toSocket:clientSocket];
			} else if (AirPlayStringsEqual(method, "GET") &&
					   (AirPlayStringsEqual(path, "/info") || AirPlayStringsEqual(path, "/server-info"))) {
				NSData *requestBody = [NSData dataWithBytes:buffer + headerEnd length:contentLength];
				keepAlive = YES;
				BOOL responseSent = [self sendServerInfoToSocket:clientSocket requestBody:requestBody
							 contentType:[self headerValue:@"Content-Type" inHeaders:buffer]
							responseProtocol:responseProtocol cseq:cseq keepAlive:YES];
				if (responseSent && !infoHoldUntil) {
					infoHoldUntil = [NSDate dateWithTimeIntervalSinceNow:60.0];
					struct timeval diagnosticTimeout = {5, 0};
					if (setsockopt(clientSocket, SOL_SOCKET, SO_RCVTIMEO,
								   &diagnosticTimeout, sizeof(diagnosticTimeout)) < 0) {
						AirReceiverLog(@"Socket %@ could not set diagnostic receive timeout: %s",
									   connectionTag, strerror(errno));
					}
					AirReceiverLog(@"Socket %@ /info response complete; server will not close it before %@",
								   connectionTag, infoHoldUntil);
				} else if (!responseSent) {
					closeReason = @"failed to send /info response";
					responseWriteFailed = YES;
				}
			} else if (AirPlayStringsEqual(path, "/pair-setup")) {
				NSData *requestBody = [NSData dataWithBytes:buffer + headerEnd length:contentLength];
				NSError *pairingError = nil;
				NSData *responseBody = [pairingSession handlePairSetup:requestBody error:&pairingError];
				if (responseBody) {
					AirReceiverLog(@"pair-setup success: returned %lu-byte Ed25519 public key",
								   (unsigned long)responseBody.length);
					[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:@"application/octet-stream" body:responseBody
						 keepAlive:keepAlive logHex:NO toSocket:clientSocket];
				} else {
					NSInteger status = pairingError.code >= 400 && pairingError.code <= 599
						? pairingError.code : 500;
					NSString *reason = status == 400 ? @"Bad Request" : @"Internal Server Error";
					AirReceiverLog(@"pair-setup failed (%ld): %@", (long)status,
								   pairingError.localizedDescription ?: @"unknown pairing error");
					[self sendStatus:status reason:reason protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:nil body:nil keepAlive:keepAlive
						 logHex:NO toSocket:clientSocket];
				}
			} else if (AirPlayStringsEqual(path, "/pair-verify")) {
				NSData *requestBody = [NSData dataWithBytes:buffer + headerEnd length:contentLength];
				uint8_t phase = requestBody.length > 0 ? ((const uint8_t *)requestBody.bytes)[0] : 0xff;
				AirReceiverLog(@"pair-verify step %u: request body %lu bytes",
							   (unsigned int)phase, (unsigned long)requestBody.length);
				NSError *pairingError = nil;
				NSData *responseBody = [pairingSession handlePairVerify:requestBody error:&pairingError];
				if (responseBody) {
					AirReceiverLog(@"pair-verify step %u success: response body %lu bytes",
								   (unsigned int)phase, (unsigned long)responseBody.length);
					[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:@"application/octet-stream" body:responseBody
						 keepAlive:keepAlive logHex:NO toSocket:clientSocket];
				} else {
					NSInteger status = pairingError.code >= 400 && pairingError.code <= 599
						? pairingError.code : 500;
					NSString *reason = status == 470 ? @"Client Authentication Failure" :
						(status == 400 ? @"Bad Request" : @"Internal Server Error");
					BOOL closeConnection = status == 470;
					AirReceiverLog(@"pair-verify step %u failed (%ld): %@", (unsigned int)phase,
								   (long)status, pairingError.localizedDescription ?: @"unknown pairing error");
					if (closeConnection) {
						keepAlive = NO;
						closeReason = @"pair-verify client authentication failure";
					}
					[self sendStatus:status reason:reason protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:nil body:nil
						 keepAlive:keepAlive logHex:NO toSocket:clientSocket];
				}
			} else if (AirPlayStringsEqual(path, "/fp-setup")) {
				NSData *requestBody = [NSData dataWithBytes:buffer + headerEnd length:contentLength];
				NSError *fairPlayError = nil;
				NSData *responseBody = nil;
				if (requestBody.length == 16) {
					AirReceiverLog(@"fp-setup phase 1: request body %lu bytes",
								   (unsigned long)requestBody.length);
					responseBody = [fairPlaySession handleSetup:requestBody error:&fairPlayError];
				} else if (requestBody.length == 164) {
					AirReceiverLog(@"fp-setup phase 2: request body %lu bytes",
								   (unsigned long)requestBody.length);
					responseBody = [fairPlaySession handleHandshake:requestBody error:&fairPlayError];
				} else {
					fairPlayError = [NSError errorWithDomain:@"com.user.airreceiver9.fairplay"
														 code:400
													 userInfo:@{NSLocalizedDescriptionKey:
														 @"fp-setup body must be 16 or 164 bytes"}];
				}
				if (responseBody) {
					AirReceiverLog(@"fp-setup success: sent %lu-byte FairPlay response",
								   (unsigned long)responseBody.length);
					[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:@"application/octet-stream" body:responseBody
						 keepAlive:keepAlive logHex:NO toSocket:clientSocket];
				} else {
					NSInteger status = fairPlayError.code >= 400 && fairPlayError.code <= 599
						? fairPlayError.code : 500;
					NSString *reason = status == 400 ? @"Bad Request" : @"Internal Server Error";
					AirReceiverLog(@"fp-setup failed (%ld): %@", (long)status,
								   fairPlayError.localizedDescription ?: @"unknown FairPlay error");
					[self sendStatus:status reason:reason protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:nil body:nil keepAlive:keepAlive
						 logHex:NO toSocket:clientSocket];
				}
			} else if (AirPlayStringsEqual(method, "SETUP")) {
				NSData *requestBody = [NSData dataWithBytes:buffer + headerEnd length:contentLength];
				NSError *plistError = nil;
				id parsedRequest = [NSPropertyListSerialization propertyListWithData:requestBody
					options:NSPropertyListImmutable format:nil error:&plistError];
				if (![parsedRequest isKindOfClass:[NSDictionary class]]) {
					AirReceiverLog(@"SETUP rejected: binary plist parse failed: %@",
								   plistError.localizedDescription ?: @"root is not a dictionary");
					[self sendStatus:400 reason:@"Bad Request" protocol:responseProtocol cseq:cseq
						 extraHeader:nil contentType:nil body:nil keepAlive:keepAlive
						 logHex:NO toSocket:clientSocket];
				} else {
					NSDictionary *setupRequest = parsedRequest;
					NSData *encryptedKey = setupRequest[@"ekey"];
					NSData *audioIV = setupRequest[@"eiv"];
					NSError *setupError = nil;
					NSInteger setupStatus = 400;
					if (encryptedKey || audioIV) {
						audioKey = nil;
						audioIVData = nil;
						mirrorDecryptedKey = nil;
						mirrorECDHSecret = nil;
						if (![encryptedKey isKindOfClass:[NSData class]] || encryptedKey.length != 72 ||
							![audioIV isKindOfClass:[NSData class]] || audioIV.length != 16) {
							setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:400
								userInfo:@{NSLocalizedDescriptionKey:
									@"SETUP requires a 72-byte ekey and 16-byte eiv"}];
						} else {
							NSError *fairPlayError = nil;
							NSData *decryptedKey = [fairPlaySession decryptEncryptedKey:encryptedKey
								error:&fairPlayError];
							if (!decryptedKey) {
								setupError = fairPlayError ?: [NSError errorWithDomain:@"com.user.airreceiver9.setup"
									code:500 userInfo:@{NSLocalizedDescriptionKey:
										@"FairPlay session is unavailable for SETUP"}];
								if (setupError.code == 500) {
									setupStatus = 500;
								}
							} else {
								audioIVData = audioIV;
								NSData *sharedSecret = [pairingSession sharedSecretForActiveSession];
								mirrorDecryptedKey = decryptedKey;
								mirrorECDHSecret = sharedSecret.length == 32 ? sharedSecret : nil;
								if (sharedSecret.length == 32) {
									NSMutableData *keyMaterial = [NSMutableData dataWithData:decryptedKey];
									[keyMaterial appendData:sharedSecret];
									uint8_t digest[CC_SHA512_DIGEST_LENGTH] = {0};
									if (!CC_SHA512(keyMaterial.bytes, (CC_LONG)keyMaterial.length, digest)) {
										setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup"
											code:500 userInfo:@{NSLocalizedDescriptionKey:
												@"AES key session hash failed"}];
										setupStatus = 500;
									} else {
										audioKey = [NSData dataWithBytes:digest length:kCCKeySizeAES128];
									}
									memset(digest, 0, sizeof(digest));
								} else {
									audioKey = decryptedKey;
								}
								AirReceiverLog(@"SETUP FairPlay key ready: %lu bytes; EIV %lu bytes",
									(unsigned long)audioKey.length, (unsigned long)audioIV.length);
							}
						}
					}

					NSMutableArray *responseStreams = [NSMutableArray array];
					id streamsValue = setupRequest[@"streams"];
					NSArray *requestStreams = [streamsValue isKindOfClass:[NSArray class]]
						? streamsValue : nil;
					if (!setupError && streamsValue && !requestStreams) {
						setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:400
							userInfo:@{NSLocalizedDescriptionKey:@"SETUP streams is not an array"}];
					}
					NSNumber *remoteTimingPort = setupRequest[@"timingPort"];
					BOOL hasRemoteTimingPort = [remoteTimingPort isKindOfClass:[NSNumber class]] &&
						remoteTimingPort.unsignedIntegerValue > 0;
					if (!setupError && [remoteTimingPort isKindOfClass:[NSNumber class]] &&
						remoteTimingPort.unsignedLongLongValue > UINT16_MAX) {
						setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:400
							userInfo:@{NSLocalizedDescriptionKey:@"SETUP timingPort is out of range"}];
					}
					BOOL sessionSetupRequest = requestStreams.count == 0;
					if (!setupError && !timingSession &&
						(sessionSetupRequest || hasRemoteTimingPort)) {
						NSError *timingError = nil;
						timingSession = [[AirPlayTimingSession alloc]
							initWithPeerSocket:clientSocket
							remotePort:(uint16_t)(hasRemoteTimingPort
								? remoteTimingPort.unsignedIntegerValue : 0)
							error:&timingError];
						if (!timingSession || ![timingSession start:&timingError]) {
							setupError = timingError ?: [NSError errorWithDomain:@"com.user.airreceiver9.setup"
								code:500 userInfo:@{NSLocalizedDescriptionKey:
									@"Could not start NTP timing session"}];
							setupStatus = 500;
						}
					}
					for (id streamValue in requestStreams) {
						if (setupError) {
							break;
						}
						if (![streamValue isKindOfClass:[NSDictionary class]]) {
							setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:400
								userInfo:@{NSLocalizedDescriptionKey:@"SETUP stream entry is not a dictionary"}];
							break;
						}
						NSDictionary *stream = streamValue;
						NSNumber *type = stream[@"type"];
						if (![type isKindOfClass:[NSNumber class]]) {
							setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:400
								userInfo:@{NSLocalizedDescriptionKey:@"SETUP stream type is missing"}];
							break;
						}
						if (type.unsignedIntegerValue == 110) {
							NSNumber *connectionID = stream[@"streamConnectionID"];
							if (![connectionID isKindOfClass:[NSNumber class]] || audioKey.length != 16) {
								setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:400
									userInfo:@{NSLocalizedDescriptionKey:
										@"Mirroring SETUP requires streamConnectionID and a decoded FairPlay key"}];
								break;
							}
							if (mirrorReceiver) {
								[mirrorReceiver stop];
								mirrorReceiver = nil;
							}
							AirPlayMirrorReceiver *newMirrorReceiver = [[AirPlayMirrorReceiver alloc]
								initWithDecryptedAESKey:mirrorDecryptedKey ?: audioKey
								ecdhSecret:mirrorECDHSecret
								streamConnectionID:connectionID.unsignedLongLongValue];
							if (!newMirrorReceiver) {
								setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:500
									userInfo:@{NSLocalizedDescriptionKey:
										@"Could not initialize the mirror AES-CTR receiver"}];
								setupStatus = 500;
								break;
							}
							if (![newMirrorReceiver start:&setupError]) {
								setupStatus = 500;
								break;
							}
							mirrorReceiver = newMirrorReceiver;
							[responseStreams addObject:@{
								@"type": @110,
								@"dataPort": @(mirrorReceiver.dataPort)
							}];
							AirReceiverLog(@"SETUP streams: type=110; connection ID %llu, data port %u",
								connectionID.unsignedLongLongValue, mirrorReceiver.dataPort);
						} else if (type.unsignedIntegerValue == 96) {
							NSNumber *codec = stream[@"ct"];
							if (![codec isKindOfClass:[NSNumber class]] ||
								(codec.unsignedIntegerValue != 2 && codec.unsignedIntegerValue != 8) ||
								audioKey.length != 16 || audioIVData.length != 16) {
								AirReceiverLog(@"ERR | Audio SETUP skipped: codec/key/IV is unavailable; keeping video session");
								continue;
							}
							[audioReceiver stop];
							audioReceiver = nil;
							AirPlayAudioReceiver *newAudioReceiver = [[AirPlayAudioReceiver alloc]
								initWithAESKey:audioKey initializationVector:audioIVData
								codec:(uint8_t)codec.unsignedIntegerValue];
							if (!newAudioReceiver || ![newAudioReceiver start:&setupError]) {
								AirReceiverLog(@"ERR | Audio SETUP failed; preserving mirror/video session: %@",
											   setupError.localizedDescription ?: @"could not initialize AudioToolbox receiver");
								[newAudioReceiver stop];
								audioReceiver = nil;
								setupError = nil;
								continue;
							}
							audioReceiver = newAudioReceiver;
							[responseStreams addObject:@{
								@"type": @96,
								@"dataPort": @(audioReceiver.dataPort),
								@"controlPort": @(audioReceiver.controlPort)
							}];
							AirReceiverLog(@"SETUP streams: type=96, codec %lu, data port %u, control port %u",
								(unsigned long)codec.unsignedIntegerValue, audioReceiver.dataPort,
								audioReceiver.controlPort);
						} else {
							setupError = [NSError errorWithDomain:@"com.user.airreceiver9.setup" code:400
								userInfo:@{NSLocalizedDescriptionKey:
									[NSString stringWithFormat:@"Unsupported SETUP stream type %@",
									 type]}];
							break;
						}
					}

					if (setupError) {
						[mirrorReceiver stop];
						mirrorReceiver = nil;
						[audioReceiver stop];
						audioReceiver = nil;
						[timingSession stop];
						timingSession = nil;
						audioKey = nil;
						audioIVData = nil;
						mirrorDecryptedKey = nil;
						mirrorECDHSecret = nil;
						NSInteger status = setupError.code >= 400 && setupError.code <= 599
							? setupError.code : setupStatus;
						NSString *reason = status == 501 ? @"Not Implemented" :
							(status == 500 ? @"Internal Server Error" : @"Bad Request");
						AirReceiverLog(@"SETUP failed (%ld): %@", (long)status,
									   setupError.localizedDescription ?: @"unknown setup error");
						[self sendStatus:status reason:reason protocol:responseProtocol cseq:cseq
							 extraHeader:nil contentType:nil body:nil keepAlive:keepAlive
							 logHex:NO toSocket:clientSocket];
					} else {
						NSMutableDictionary *setupResponse = [NSMutableDictionary dictionary];
						if (responseStreams.count == 0 && timingSession) {
							setupResponse[@"timingPort"] = @(timingSession.localPort);
							setupResponse[@"eventPort"] = @(AirPlayServerPort);
						}
						if (requestStreams.count > 0) {
							setupResponse[@"streams"] = responseStreams;
						}
						NSError *serializationError = nil;
						NSData *responseBody = [NSPropertyListSerialization
							dataWithPropertyList:setupResponse
							format:NSPropertyListBinaryFormat_v1_0 options:0 error:&serializationError];
						if (!responseBody) {
							[mirrorReceiver stop];
							mirrorReceiver = nil;
							[audioReceiver stop];
							audioReceiver = nil;
							[timingSession stop];
							timingSession = nil;
							AirReceiverLog(@"SETUP response plist serialization failed: %@",
										   serializationError.localizedDescription ?: @"unknown error");
							[self sendStatus:500 reason:@"Internal Server Error" protocol:responseProtocol cseq:cseq
								 extraHeader:nil contentType:nil body:nil keepAlive:keepAlive
								 logHex:NO toSocket:clientSocket];
						} else {
							AirReceiverLog(@"SETUP success: %lu streams in binary plist response",
										   (unsigned long)responseStreams.count);
							[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
								 extraHeader:nil contentType:@"application/x-apple-binary-plist"
								 body:responseBody keepAlive:keepAlive logHex:NO toSocket:clientSocket];
						}
					}
				}
			} else if (AirPlayStringsEqual(method, "RECORD")) {
				AirReceiverLog(@"RECORD success: accepted independently of stream setup");
				[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
					extraHeader:@"Audio-Latency: 11025\r\n" contentType:nil body:nil
					keepAlive:keepAlive logHex:NO toSocket:clientSocket];
			} else if (AirPlayStringsEqual(method, "TEARDOWN")) {
				BOOL stopMirror = YES;
				BOOL stopAudio = YES;
				NSData *requestBody = [NSData dataWithBytes:buffer + headerEnd length:contentLength];
				if (requestBody.length > 0) {
					NSError *plistError = nil;
					id teardownRequest = [NSPropertyListSerialization propertyListWithData:requestBody
						options:NSPropertyListImmutable format:nil error:&plistError];
					if ([teardownRequest isKindOfClass:[NSDictionary class]]) {
						NSArray *streams = teardownRequest[@"streams"];
						if ([streams isKindOfClass:[NSArray class]] && streams.count > 0) {
							stopMirror = NO;
							stopAudio = NO;
							for (NSDictionary *stream in streams) {
								if ([stream isKindOfClass:[NSDictionary class]] &&
									[stream[@"type"] respondsToSelector:@selector(unsignedIntegerValue)] &&
									[stream[@"type"] unsignedIntegerValue] == 110) {
									stopMirror = YES;
								} else if ([stream isKindOfClass:[NSDictionary class]] &&
									[stream[@"type"] respondsToSelector:@selector(unsignedIntegerValue)] &&
									[stream[@"type"] unsignedIntegerValue] == 96) {
									stopAudio = YES;
								}
							}
						}
					} else {
						AirReceiverLog(@"TEARDOWN body plist parse failed: %@",
									   plistError.localizedDescription ?: @"invalid root");
					}
				}
				if (stopMirror && mirrorReceiver) {
					[mirrorReceiver stop];
					[timingSession stop];
					mirrorReceiver = nil;
				}
				if (stopAudio && audioReceiver) {
					[audioReceiver stop];
					audioReceiver = nil;
				}
				AirReceiverLog(@"TEARDOWN success: mirror stopped=%@, audio stopped=%@",
					stopMirror ? @"yes" : @"no", stopAudio ? @"yes" : @"no");
				keepAlive = !stopMirror;
				if (keepAlive) {
					AirReceiverLog(@"TEARDOWN partial: session kept");
				}
				[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
					extraHeader:nil contentType:nil body:nil keepAlive:keepAlive logHex:NO
					toSocket:clientSocket];
			} else if (AirPlayStringsEqual(method, "GET_PARAMETER") ||
					   AirPlayStringsEqual(method, "SET_PARAMETER") ||
					   AirPlayStringsEqual(method, "FLUSH")) {
				if (AirPlayStringsEqual(method, "SET_PARAMETER") && audioReceiver && contentLength > 0) {
					NSString *parameters = [[NSString alloc] initWithBytes:buffer + headerEnd
						length:contentLength encoding:NSUTF8StringEncoding];
					NSRange volumeRange = parameters
						? [parameters.lowercaseString rangeOfString:@"volume:"]
						: NSMakeRange(NSNotFound, 0);
					if (parameters && volumeRange.location != NSNotFound) {
						NSString *value = [parameters substringFromIndex:NSMaxRange(volumeRange)];
						NSScanner *scanner = [NSScanner scannerWithString:value];
						double volume = 0;
						if ([scanner scanDouble:&volume]) {
							[audioReceiver setVolumeDecibels:(float)volume];
							AirReceiverLog(@"audio: SET_PARAMETER volume %.3f dB", volume);
						}
					}
				}
				AirReceiverLog(@"%@ success: %lu-byte body accepted",
							   [NSString stringWithUTF8String:method], (unsigned long)contentLength);
				[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
					extraHeader:nil contentType:nil body:nil keepAlive:keepAlive logHex:NO
					toSocket:clientSocket];
			} else if (AirPlayStringsEqual(method, "POST") &&
					   (AirPlayStringsEqual(path, "/feedback") ||
						AirPlayStringsEqual(path, "/command") ||
						AirPlayStringsEqual(path, "/event"))) {
				if (AirPlayStringsEqual(path, "/feedback")) {
					AirPlayVideoDiagnosticsRecordFeedback();
				}
				AirReceiverLog(@"POST %s success: %lu-byte body accepted",
							   path, (unsigned long)contentLength);
				[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
					extraHeader:nil contentType:nil body:nil keepAlive:keepAlive logHex:NO
					toSocket:clientSocket];
			} else if (AirPlayStringsEqual(method, "POST") || AirPlayStringsEqual(method, "GET")) {
				AirReceiverLog(@"Unhandled RTSP %s %s accepted with 200 OK",
					method, path);
				keepAlive = YES;
				[self sendStatus:200 reason:@"OK" protocol:responseProtocol cseq:cseq
					extraHeader:nil contentType:nil body:nil keepAlive:YES logHex:NO
					toSocket:clientSocket];
			} else {
				AirReceiverLog(@"Unsupported RTSP request: method=%s path=%s", method, path);
				[self logUnknownRequestBody:buffer + headerEnd length:contentLength];
				keepAlive = YES;
				[self sendStatus:501 reason:@"Not Implemented" protocol:responseProtocol cseq:cseq
					 extraHeader:nil contentType:nil body:nil keepAlive:keepAlive logHex:NO
					 toSocket:clientSocket];
			}

			lastResponseTime = [NSDate date];
			lastResponseMethod = [NSString stringWithFormat:@"%s %s", method, path];
			size_t consumed = requestLength;
			if (received > consumed) {
				memmove(buffer, buffer + consumed, received - consumed);
			}
			received -= consumed;
			continueConnection = keepAlive && !responseWriteFailed;
			if (!keepAlive && [closeReason isEqualToString:@"request loop completed"]) {
				closeReason = AirPlayStringsEqual(method, "TEARDOWN")
					? @"TEARDOWN completed" : @"request/handler selected Connection: close";
			}
			if (responseWriteFailed) {
				continueConnection = NO;
			}
		} @catch (NSException *exception) {
			AirReceiverLog(@"HTTP/RTSP request exception: %@: %@", exception.name, exception.reason);
			closeReason = [NSString stringWithFormat:@"request exception: %@", exception.name];
			[self sendStatus:500 reason:@"Internal Server Error" protocol:responseProtocol cseq:cseq
				 extraHeader:nil contentType:nil body:nil keepAlive:NO logHex:NO
				 toSocket:clientSocket];
			break;
		}
	}

	[mirrorReceiver stop];
	[audioReceiver stop];
	[timingSession stop];
	free(buffer);
	AirReceiverLog(@"Server closing socket %@: %@", connectionTag, closeReason);
	close(clientSocket);
}

- (BOOL)sendServerInfoToSocket:(int)socketDescriptor
				   requestBody:(NSData *)requestBody
				   contentType:(NSString *)contentType
			  responseProtocol:(NSString *)protocol
						  cseq:(NSString *)cseq
					keepAlive:(BOOL)keepAlive {
	NSDictionary *responseInfo = nil;
	BOOL qualifierRequest = [contentType.lowercaseString containsString:@"application/x-apple-binary-plist"];
	if (qualifierRequest) {
		responseInfo = @{};
	}
	if (qualifierRequest && requestBody.length > 0) {
		NSError *parseError = nil;
		id request = [NSPropertyListSerialization propertyListWithData:requestBody
															  options:NSPropertyListImmutable
															   format:NULL
																error:&parseError];
		if (![request isKindOfClass:[NSDictionary class]]) {
			AirReceiverLog(@"Could not parse /info binary plist request: %@", parseError);
		} else {
			id qualifiers = request[@"qualifier"];
			NSString *qualifier = [qualifiers isKindOfClass:[NSArray class]] && [qualifiers count] > 0
				? ([qualifiers[0] isKindOfClass:[NSString class]] ? qualifiers[0] : nil) : nil;
			AirReceiverLog(@"/info binary-plist qualifier=%@ (%lu request bytes)",
						   qualifier ?: @"(none)", (unsigned long)requestBody.length);
			NSData *txtData = nil;
			NSString *responseKey = nil;
			if ([qualifier isEqualToString:@"txtAirPlay"]) {
				responseKey = @"txtAirPlay";
				txtData = [Discovery airplayTXTRecordData];
			} else if ([qualifier isEqualToString:@"txtRAOP"]) {
				responseKey = @"txtRAOP";
				txtData = [Discovery raopTXTRecordData];
			}
			if (responseKey && txtData) {
				responseInfo = @{responseKey: txtData};
			}
		}
	}

	if (!responseInfo) {
		NSString *featureText = @AIRPLAY_CONFIG_FEATURES_PRIMARY;
		NSArray<NSString *> *featureParts = [featureText componentsSeparatedByString:@","];
		unsigned long long featureLow = featureParts.count > 0
			? strtoull([featureParts[0] UTF8String], NULL, 0) : 0;
		unsigned long long featureHigh = featureParts.count > 1
			? strtoull([featureParts[1] UTF8String], NULL, 0) : 0;
		unsigned long long featureValue = (featureHigh << 32) | (featureLow & 0xffffffffULL);
		NSData *publicKey = [Discovery publicKeyData];
		if (!publicKey || publicKey.length != 32) {
			AirReceiverLog(@"Cannot construct /info response without a 32-byte Ed25519 public key");
			return [self sendStatus:500 reason:@"Internal Server Error" protocol:protocol cseq:cseq
				 extraHeader:nil contentType:nil body:nil keepAlive:NO logHex:NO
				 toSocket:socketDescriptor];
		}
		NSMutableDictionary *info = [@{
			@"deviceID": [Discovery deviceID],
			@"deviceid": [Discovery deviceID],
			@"macAddress": [Discovery deviceID],
			@"features": [NSNumber numberWithUnsignedLongLong:featureValue],
			@"model": @AIRPLAY_CONFIG_MODEL,
			@"osBuildVersion": @"12B435",
			@"protovers": @"1.0",
			@"protocolVersion": @"1.0",
			@"sourceVersion": @AIRPLAY_CONFIG_SOURCE_VERSION,
			@"srcvers": @AIRPLAY_CONFIG_SOURCE_VERSION,
			@"name": [Discovery displayName],
			@"pk": publicKey,
			@"pi": @"2e388006-13ba-4041-9a67-25dd4a43d536",
			@"vv": @2,
			@"statusFlags": @68,
			@"keepAliveLowPower": @YES,
			@"keepAliveSendStatsAsBody": @YES
		} mutableCopy];
		if (cseq.length > 0) {
			NSDictionary *audioLatency = @{
			@"type": @100, @"inputLatencyMicros": @0, @"outputLatencyMicros": @NO,
			@"audioType": @"default"
			};
			NSDictionary *audioLatencyAlt = @{
			@"type": @101, @"inputLatencyMicros": @0, @"outputLatencyMicros": @NO,
			@"audioType": @"default"
			};
			NSDictionary *audioFormat = @{
			@"type": @100, @"audioInputFormats": @0x3fffffc, @"audioOutputFormats": @0x3fffffc
			};
			NSDictionary *audioFormatAlt = @{
			@"type": @101, @"audioInputFormats": @0x3fffffc, @"audioOutputFormats": @0x3fffffc
			};
			NSDictionary<NSString *, id> *profile = AirPlayDisplayProfileInfo();
			NSDictionary *display = @{
			@"uuid": @"e0ff8a27-6738-3d56-8a16-cc53aacee925",
			@"widthPhysical": @0, @"heightPhysical": @0,
			@"width": profile[@"width"], @"height": profile[@"height"],
			@"widthPixels": profile[@"width"], @"heightPixels": profile[@"height"], @"rotation": @NO,
			@"refreshRate": @(1.0 / 60.0), @"maxFPS": @30,
			@"overscanned": @NO, @"features": @14
			};
			AirReceiverLog(@"/info display profile %@: %@x%@ @30",
						   profile[@"name"], profile[@"width"], profile[@"height"]);
			info[@"initialVolume"] = @0.0;
			info[@"audioLatencies"] = @[audioLatency, audioLatencyAlt];
			info[@"audioFormats"] = @[audioFormat, audioFormatAlt];
			info[@"displays"] = @[display];
		}
		responseInfo = info;
	}

	NSError *error = nil;
	NSData *body = [NSPropertyListSerialization dataWithPropertyList:responseInfo
															 format:NSPropertyListBinaryFormat_v1_0
															options:0
															  error:&error];
	if (!body) {
		AirReceiverLog(@"Could not serialize /info plist: %@", error);
		return [self sendStatus:500 reason:@"Internal Server Error" protocol:protocol cseq:cseq
			 extraHeader:nil contentType:nil body:nil keepAlive:NO logHex:NO
			 toSocket:socketDescriptor];
	}
	if (qualifierRequest && [responseInfo[@"txtAirPlay"] isKindOfClass:[NSData class]]) {
		[Discovery logAirPlayTXTComparisonWithInfoData:responseInfo[@"txtAirPlay"]];
	}
	return [self sendStatus:200 reason:@"OK" protocol:protocol cseq:cseq extraHeader:nil
		  contentType:@"application/x-apple-binary-plist" body:body
		  keepAlive:keepAlive logHex:YES toSocket:socketDescriptor];
}

- (BOOL)sendStatus:(NSInteger)status
			reason:(NSString *)reason
			  body:(NSData *)body
		  toSocket:(int)socketDescriptor {
	return [self sendStatus:status reason:reason protocol:@"HTTP/1.1" cseq:nil extraHeader:nil
		  contentType:@"text/plain" body:body keepAlive:NO logHex:NO
		  toSocket:socketDescriptor];
}

- (BOOL)sendStatus:(NSInteger)status
			reason:(NSString *)reason
		  protocol:(NSString *)protocol
			   cseq:(NSString *)cseq
	   extraHeader:(NSString *)extraHeader
	   contentType:(NSString *)contentType
			  body:(NSData *)body
		  keepAlive:(BOOL)keepAlive
		  logHex:(BOOL)logHex
		  toSocket:(int)socketDescriptor {
	NSData *payload = body ?: [NSData data];
	NSMutableString *headers = [NSMutableString stringWithFormat:
								@"%@ %ld %@\r\n", protocol, (long)status, reason];
	if (cseq.length > 0) {
		[headers appendFormat:@"CSeq: %@\r\n", cseq];
	}
	if (extraHeader.length > 0) {
		[headers appendString:extraHeader];
	}
	if (contentType.length > 0) {
		[headers appendFormat:@"Content-Type: %@\r\n", contentType];
	}
	[headers appendString:@"Server: AirTunes/220.68\r\n"];
	[headers appendFormat:@"Content-Length: %lu\r\nConnection: %@\r\n\r\n",
	 (unsigned long)payload.length, keepAlive ? @"keep-alive" : @"close"];
	NSMutableData *response = [NSMutableData dataWithData:[headers dataUsingEncoding:NSUTF8StringEncoding]];
	[response appendData:payload];
	const uint8_t *bytes = response.bytes;
	size_t remaining = response.length;
	size_t totalSent = 0;
	while (remaining > 0) {
		errno = 0;
		ssize_t sent = send(socketDescriptor, bytes, remaining, 0);
		int sendError = sent < 0 ? errno : 0;
		AirReceiverLog(@"Socket fd=%d send: %ld/%lu bytes, errno=%d (%s)",
					   socketDescriptor, (long)sent, (unsigned long)remaining,
					   sendError, sendError ? strerror(sendError) : "none");
		if (sent <= 0) {
			AirReceiverLog(@"Socket fd=%d response send failed after %lu/%lu bytes",
						   socketDescriptor, (unsigned long)totalSent,
						   (unsigned long)response.length);
			return NO;
		}
		bytes += sent;
		remaining -= (size_t)sent;
		totalSent += (size_t)sent;
	}
	AirReceiverLog(@"Socket fd=%d response sent completely: %lu/%lu bytes",
				   socketDescriptor, (unsigned long)totalSent, (unsigned long)response.length);
	AirReceiverLog(@"%@ response: %ld %@", protocol, (long)status, reason);
	if (logHex) {
		NSMutableString *hex = [NSMutableString stringWithCapacity:response.length * 2];
		const uint8_t *responseBytes = response.bytes;
		for (NSUInteger index = 0; index < response.length; index++) {
			[hex appendFormat:@"%02x", responseBytes[index]];
		}
		AirReceiverLog(@"Full /info response hex (%lu bytes): %@",
					   (unsigned long)response.length, hex);
	}
	return YES;
}

- (void)stop {
	if (!self.acceptSource) {
		return;
	}
	dispatch_source_cancel(self.acceptSource);
	self.acceptSource = nil;
	self.listeningSocket = -1;
	AirReceiverLog(@"Server requested TCP listener shutdown");
}

@end
