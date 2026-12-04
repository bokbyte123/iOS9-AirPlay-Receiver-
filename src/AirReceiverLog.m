#import "AirReceiverLog.h"
#import <stdio.h>
#import <errno.h>
#import <string.h>

NSString * const AirReceiverLogDidWriteNotification = @"AirReceiverLogDidWriteNotification";

static BOOL AirReceiverLogLineIsImportant(NSString *line) {
	NSString *lowercaseLine = line.lowercaseString;
	if ([lowercaseLine containsString:@"err |"] || [lowercaseLine hasPrefix:@"err|"]) {
		return YES;
	}
	NSArray<NSString *> *markers = @[
		@"airplay request:",
		@" response:",
		@"unsupported rtsp request",
		@"unsupported request body",
		@" failed",
		@" failure",
		@" error",
		@" rejected",
		@"peer closed",
		@"closing socket",
		@"pair-setup",
		@"pair-verify",
		@"fp-setup",
		@"record success",
		@"setup streams:",
		@"mirror: first packet",
		@"video: first frame"
	];
	for (NSString *marker in markers) {
		if ([lowercaseLine containsString:marker]) {
			return YES;
		}
	}
	return NO;
}

static NSObject *AirReceiverLogLock(void) {
	static NSObject *lock;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		lock = [[NSObject alloc] init];
	});
	return lock;
}

NSArray<NSString *> *AirReceiverLogRecentLines(NSUInteger limit) {
	NSString *path = @"/var/mobile/airreceiver.log";
	NSData *data = [NSData dataWithContentsOfFile:path];
	if (!data) {
		return @[];
	}

	NSString *contents = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
	if (!contents) {
		return @[@"[Log file is not valid UTF-8]"];
	}
	NSArray<NSString *> *lines = [contents componentsSeparatedByCharactersInSet:
								  [NSCharacterSet newlineCharacterSet]];
	NSMutableArray<NSString *> *nonemptyLines = [NSMutableArray arrayWithCapacity:lines.count];
	for (NSString *line in lines) {
		if (line.length > 0 && AirReceiverLogLineIsImportant(line)) {
			[nonemptyLines addObject:line];
		}
	}
	NSUInteger start = nonemptyLines.count > limit ? nonemptyLines.count - limit : 0;
	return [nonemptyLines subarrayWithRange:NSMakeRange(start, nonemptyLines.count - start)];
}

BOOL AirReceiverLogClear(NSError **error) {
	@synchronized (AirReceiverLogLock()) {
		NSString *path = @"/var/mobile/airreceiver.log";
		NSFileManager *fileManager = [NSFileManager defaultManager];
		if (![fileManager fileExistsAtPath:path]) {
			return YES;
		}
		return [fileManager removeItemAtPath:path error:error];
	}
}

void AirReceiverLog(NSString *format, ...) {
	va_list arguments;
	va_start(arguments, format);
	NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
	va_end(arguments);
	NSString *lowercaseMessage = message.lowercaseString;
	if (![lowercaseMessage containsString:@"err |"] &&
		([lowercaseMessage containsString:@" failed"] ||
		[lowercaseMessage containsString:@" failure"] ||
		[lowercaseMessage containsString:@" error"] ||
		[lowercaseMessage containsString:@" rejected"] ||
		[lowercaseMessage containsString:@" invalid"])) {
		message = [@"ERR | " stringByAppendingString:message];
	}

	NSString *line = [NSString stringWithFormat:@"%@ %@", [NSDate date], message];
	const char *path = "/var/mobile/airreceiver.log";
	const char *text = [[line stringByAppendingString:@"\n"] UTF8String];

	@synchronized (AirReceiverLogLock()) {
		FILE *file = fopen(path, "a");
		if (file) {
			fputs(text, file);
			fflush(file);
			fclose(file);
		} else {
			NSLog(@"AirReceiver9: cannot append %@: %s", [NSString stringWithUTF8String:path], strerror(errno));
		}
	}

	NSLog(@"AirReceiver9: %@", message);
	[[NSNotificationCenter defaultCenter] postNotificationName:AirReceiverLogDidWriteNotification
														object:nil
													  userInfo:@{ @"message": message }];
}
