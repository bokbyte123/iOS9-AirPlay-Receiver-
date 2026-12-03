#import "AirPlayServer.h"
#import "AirReceiverLog.h"
#import "Discovery.h"
#import "AirPlayConfig.h"
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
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
	address.sin_port = htons(7000);
	address.sin_addr.s_addr = htonl(INADDR_ANY);
	for (NSUInteger index = 0; index < sizeof(address.sin_zero); index++) {
		address.sin_zero[index] = 0;
	}
	if (bind(serverSocket, (struct sockaddr *)&address, sizeof(address)) < 0 ||
		listen(serverSocket, 8) < 0) {
		AirReceiverLog(@"Could not listen on TCP 7000: %s", strerror(errno));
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
		AirReceiverLog(@"Could not create TCP accept source");
		close(serverSocket);
		self.listeningSocket = -1;
		return NO;
	}
	dispatch_source_set_event_handler(self.acceptSource, ^{
		[self acceptConnections];
	});
	dispatch_source_set_cancel_handler(self.acceptSource, ^{
		close(serverSocket);
	});
	dispatch_resume(self.acceptSource);
	AirReceiverLog(@"Listening for AirPlay HTTP on TCP port 7000");
	return YES;
}

- (void)acceptConnections {
	for (;;) {
		int clientSocket = accept(self.listeningSocket, NULL, NULL);
		if (clientSocket < 0) {
			if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
				AirReceiverLog(@"accept() failed: %s", strerror(errno));
			}
			return;
		}
		int enabled = 1;
		setsockopt(clientSocket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
		dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
			[self handleClient:clientSocket];
		});
	}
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

- (void)handleClient:(int)clientSocket {
	struct timeval timeout;
	timeout.tv_sec = 30;
	timeout.tv_usec = 0;
	setsockopt(clientSocket, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
	setsockopt(clientSocket, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

	size_t capacity = AirPlayMaximumHeaderSize + AirPlayMaximumBodySize;
	char *buffer = calloc(1, capacity + 1);
	if (!buffer) {
		close(clientSocket);
		AirReceiverLog(@"Could not allocate HTTP request buffer");
		return;
	}

	size_t received = 0;
	BOOL continueConnection = YES;
	while (continueConnection) {
		ssize_t headerEnd = [self findHeaderEndInBuffer:buffer length:received];
		while (headerEnd < 0 && received < AirPlayMaximumHeaderSize) {
			ssize_t count = recv(clientSocket, buffer + received,
								 AirPlayMaximumHeaderSize - received, 0);
			if (count <= 0) {
				continueConnection = NO;
				break;
			}
			received += (size_t)count;
			headerEnd = [self findHeaderEndInBuffer:buffer length:received];
		}

		if (!continueConnection && received == 0) {
			break;
		}
		if (headerEnd < 0 || (NSUInteger)headerEnd > AirPlayMaximumHeaderSize) {
			[self logRejectedBuffer:buffer length:received reason:@"invalid or oversized headers"];
			[self sendStatus:431 reason:@"Request Header Fields Too Large" body:nil toSocket:clientSocket];
			break;
		}

		buffer[headerEnd - 2] = '\0';
		char method[16];
		char path[1024];
		if (sscanf(buffer, "%15s %1023s", method, path) != 2) {
			[self logRejectedBuffer:buffer length:received reason:@"malformed request line"];
			[self sendStatus:400 reason:@"Bad Request" body:nil toSocket:clientSocket];
			break;
		}

		@try {
			AirReceiverLog(@"HTTP request: %s %s", method, path);
			[self logHeaders:buffer];
			NSUInteger contentLength = [self contentLengthFromHeaders:buffer];
			if (contentLength == NSUIntegerMax) {
				[self logRejectedBuffer:buffer length:received reason:@"invalid or oversized Content-Length"];
				[self sendStatus:413 reason:@"Payload Too Large" body:nil toSocket:clientSocket];
				break;
			}

			size_t requestLength = (size_t)headerEnd + contentLength;
			while (received < requestLength) {
				ssize_t count = recv(clientSocket, buffer + received,
									 MIN(capacity - received, requestLength - received), 0);
				if (count <= 0) {
					AirReceiverLog(@"Incomplete binary request body: received %lu of %lu bytes",
								   (unsigned long)(received - (size_t)headerEnd),
								   (unsigned long)contentLength);
					[self sendStatus:400 reason:@"Bad Request" body:nil toSocket:clientSocket];
					continueConnection = NO;
					break;
				}
				received += (size_t)count;
			}
			if (!continueConnection) {
				break;
			}

			AirReceiverLog(@"HTTP request body length: %lu", (unsigned long)contentLength);
			NSString *cseq = [self headerValue:@"CSeq" inHeaders:buffer];
			if (cseq.length > 0) {
				NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
				if ([cseq rangeOfCharacterFromSet:nonDigits].location != NSNotFound) {
					AirReceiverLog(@"Ignoring malformed CSeq response header");
					cseq = nil;
				}
			}
			NSString *connectionHeader = [self headerValue:@"Connection" inHeaders:buffer];
			BOOL keepAlive = ![connectionHeader.lowercaseString containsString:@"close"];
			if (AirPlayStringsEqual(method, "OPTIONS")) {
				[self sendStatus:200 reason:@"OK" protocol:@"RTSP/1.0" cseq:cseq
					 extraHeader:@"Public: OPTIONS, GET_PARAMETER, SET_PARAMETER, SETUP, RECORD, TEARDOWN, FLUSH\r\n"
						  body:nil keepAlive:keepAlive toSocket:clientSocket];
			} else if (AirPlayStringsEqual(method, "GET") &&
					   (AirPlayStringsEqual(path, "/info") || AirPlayStringsEqual(path, "/server-info"))) {
				[self sendServerInfoToSocket:clientSocket keepAlive:keepAlive];
			} else if (AirPlayStringsEqual(path, "/pair-setup") || AirPlayStringsEqual(path, "/pair-verify") ||
					   AirPlayStringsEqual(path, "/fp-setup") || AirPlayStringsEqual(method, "SETUP") ||
					   AirPlayStringsEqual(method, "RECORD") || AirPlayStringsEqual(method, "TEARDOWN")) {
				NSString *reason = @"Pairing, FairPlay, and media transport are not implemented";
				NSString *requestMethod = [NSString stringWithUTF8String:method];
				AirReceiverLog(@"Handshake failure: %@ %s: %@", requestMethod, path, reason);
				BOOL isRTSP = AirPlayStringsEqual(method, "SETUP") ||
					AirPlayStringsEqual(method, "RECORD") || AirPlayStringsEqual(method, "TEARDOWN");
				[self sendStatus:501 reason:@"Not Implemented"
					 protocol:(isRTSP ? @"RTSP/1.0" : @"HTTP/1.1")
						 cseq:(isRTSP ? cseq : nil) extraHeader:nil body:nil
					 keepAlive:keepAlive toSocket:clientSocket];
			} else {
				BOOL isRTSP = AirPlayStringsEqual(method, "FLUSH") ||
					AirPlayStringsEqual(method, "GET_PARAMETER") || AirPlayStringsEqual(method, "SET_PARAMETER");
				[self sendStatus:404 reason:@"Not Found"
					 protocol:(isRTSP ? @"RTSP/1.0" : @"HTTP/1.1")
						 cseq:(isRTSP ? cseq : nil) extraHeader:nil body:nil
					 keepAlive:keepAlive toSocket:clientSocket];
			}

			size_t consumed = requestLength;
			if (received > consumed) {
				memmove(buffer, buffer + consumed, received - consumed);
			}
			received -= consumed;
			continueConnection = keepAlive;
		} @catch (NSException *exception) {
			AirReceiverLog(@"HTTP/RTSP request exception: %@: %@", exception.name, exception.reason);
			[self sendStatus:500 reason:@"Internal Server Error" body:nil toSocket:clientSocket];
			break;
		}
	}

	free(buffer);
	close(clientSocket);
}

- (void)sendServerInfoToSocket:(int)socketDescriptor keepAlive:(BOOL)keepAlive {
	NSDictionary *info = @{
		@"features": @0x27F,
		@"macAddress": [Discovery deviceID],
		@"model": [NSString stringWithUTF8String:AIRPLAY_CONFIG_MODEL],
		@"osBuildVersion": @"12B435",
		@"protovers": @"1.0",
		@"srcvers": @"220.68",
		@"vv": @2,
		@"deviceid": [Discovery deviceID]
	};
	NSError *error = nil;
	NSData *body = [NSPropertyListSerialization dataWithPropertyList:info
															 format:NSPropertyListXMLFormat_v1_0
															options:0
															  error:&error];
	if (!body) {
		AirReceiverLog(@"Could not serialize /info plist: %@", error);
		[self sendStatus:500 reason:@"Internal Server Error" body:nil toSocket:socketDescriptor];
		return;
	}
	[self sendStatus:200 reason:@"OK" contentType:@"text/x-apple-plist+xml"
				body:body keepAlive:keepAlive toSocket:socketDescriptor];
}

- (void)sendStatus:(NSInteger)status
			reason:(NSString *)reason
			  body:(NSData *)body
		  toSocket:(int)socketDescriptor {
	[self sendStatus:status reason:reason contentType:@"text/plain" body:body
		  keepAlive:NO toSocket:socketDescriptor];
}

- (void)sendStatus:(NSInteger)status
			reason:(NSString *)reason
		  protocol:(NSString *)protocol
			   cseq:(NSString *)cseq
	   extraHeader:(NSString *)extraHeader
			  body:(NSData *)body
		  keepAlive:(BOOL)keepAlive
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
	[headers appendFormat:@"Content-Length: %lu\r\nConnection: %@\r\n\r\n",
	 (unsigned long)payload.length, keepAlive ? @"keep-alive" : @"close"];
	NSMutableData *response = [NSMutableData dataWithData:[headers dataUsingEncoding:NSUTF8StringEncoding]];
	[response appendData:payload];
	const uint8_t *bytes = response.bytes;
	size_t remaining = response.length;
	while (remaining > 0) {
		ssize_t sent = send(socketDescriptor, bytes, remaining, 0);
		if (sent <= 0) {
			AirReceiverLog(@"%@ response write failed: %s", protocol, strerror(errno));
			return;
		}
		bytes += sent;
		remaining -= (size_t)sent;
	}
	AirReceiverLog(@"%@ response: %ld %@", protocol, (long)status, reason);
}

- (void)sendStatus:(NSInteger)status
			reason:(NSString *)reason
	   contentType:(NSString *)contentType
			  body:(NSData *)body
		  keepAlive:(BOOL)keepAlive
		  toSocket:(int)socketDescriptor {
	NSData *payload = body ?: [NSData data];
	NSString *headers = [NSString stringWithFormat:
						 @"HTTP/1.1 %ld %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: %@\r\n\r\n",
						 (long)status, reason, contentType, (unsigned long)payload.length,
						 keepAlive ? @"keep-alive" : @"close"];
	NSMutableData *response = [NSMutableData dataWithData:[headers dataUsingEncoding:NSUTF8StringEncoding]];
	[response appendData:payload];

	const uint8_t *bytes = response.bytes;
	size_t remaining = response.length;
	while (remaining > 0) {
		ssize_t sent = send(socketDescriptor, bytes, remaining, 0);
		if (sent <= 0) {
			AirReceiverLog(@"HTTP response write failed: %s", strerror(errno));
			return;
		}
		bytes += sent;
		remaining -= (size_t)sent;
	}
	AirReceiverLog(@"HTTP response: %ld %@", (long)status, reason);
}

- (void)stop {
	if (!self.acceptSource) {
		return;
	}
	dispatch_source_cancel(self.acceptSource);
	self.acceptSource = nil;
	self.listeningSocket = -1;
	AirReceiverLog(@"Stopped TCP listener");
}

@end
