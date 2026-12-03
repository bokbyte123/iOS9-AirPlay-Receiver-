#import "AirPlayServer.h"
#import "AirReceiverLog.h"
#import "Discovery.h"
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

static const NSUInteger AirPlayMaximumHeaderSize = 16384;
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
			if (end == value || parsed > AirPlayMaximumBodySize) {
				return NSUIntegerMax;
			}
			return (NSUInteger)parsed;
		}
		line = lineEnd + 2;
	}
	return 0;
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
		if (strncasecmp(line, "Authorization:", 14) != 0) {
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

- (void)handleClient:(int)clientSocket {
	struct timeval timeout;
	timeout.tv_sec = 3;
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
	ssize_t headerEnd = -1;
	while (received < AirPlayMaximumHeaderSize) {
		ssize_t count = recv(clientSocket, buffer + received, AirPlayMaximumHeaderSize - received, 0);
		if (count <= 0) {
			break;
		}
		received += (size_t)count;
		headerEnd = [self findHeaderEndInBuffer:buffer length:received];
		if (headerEnd >= 0) {
			break;
		}
	}

	if (headerEnd < 0 || (NSUInteger)headerEnd > AirPlayMaximumHeaderSize) {
		[self sendStatus:400 reason:@"Bad Request" body:nil toSocket:clientSocket];
		free(buffer);
		close(clientSocket);
		AirReceiverLog(@"Rejected invalid or oversized HTTP headers");
		return;
	}

	buffer[headerEnd - 2] = '\0';
	char method[16];
	char path[1024];
	if (sscanf(buffer, "%15s %1023s", method, path) != 2) {
		[self sendStatus:400 reason:@"Bad Request" body:nil toSocket:clientSocket];
		free(buffer);
		close(clientSocket);
		AirReceiverLog(@"Rejected malformed HTTP request line");
		return;
	}

	AirReceiverLog(@"HTTP request: %s %s", method, path);
	[self logHeaders:buffer];
	NSUInteger contentLength = [self contentLengthFromHeaders:buffer];
	if (contentLength == NSUIntegerMax) {
		[self sendStatus:413 reason:@"Payload Too Large" body:nil toSocket:clientSocket];
	} else if (AirPlayStringsEqual(method, "GET") &&
			   (AirPlayStringsEqual(path, "/info") || AirPlayStringsEqual(path, "/server-info"))) {
		[self sendServerInfoToSocket:clientSocket];
	} else if (AirPlayStringsEqual(path, "/pair-setup") || AirPlayStringsEqual(path, "/pair-verify") ||
			   AirPlayStringsEqual(path, "/fp-setup") || AirPlayStringsEqual(method, "SETUP") ||
			   AirPlayStringsEqual(method, "RECORD") || AirPlayStringsEqual(method, "TEARDOWN")) {
		AirReceiverLog(@"%@ %s is reserved for a later protocol phase", [NSString stringWithUTF8String:method], path);
		[self sendStatus:501 reason:@"Not Implemented" body:nil toSocket:clientSocket];
	} else {
		[self sendStatus:404 reason:@"Not Found" body:nil toSocket:clientSocket];
	}

	free(buffer);
	close(clientSocket);
}

- (void)sendServerInfoToSocket:(int)socketDescriptor {
	NSDictionary *info = @{
		@"features": @0x27F,
		@"macAddress": [Discovery deviceID],
		@"model": @"AppleTV3,2",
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
				body:body toSocket:socketDescriptor];
}

- (void)sendStatus:(NSInteger)status
			reason:(NSString *)reason
			  body:(NSData *)body
		  toSocket:(int)socketDescriptor {
	[self sendStatus:status reason:reason contentType:@"text/plain" body:body toSocket:socketDescriptor];
}

- (void)sendStatus:(NSInteger)status
			reason:(NSString *)reason
	   contentType:(NSString *)contentType
			  body:(NSData *)body
		  toSocket:(int)socketDescriptor {
	NSData *payload = body ?: [NSData data];
	NSString *headers = [NSString stringWithFormat:
						 @"HTTP/1.1 %ld %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
						 (long)status, reason, contentType, (unsigned long)payload.length];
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
