#import "AirReceiverLog.h"
#import <stdio.h>
#import <errno.h>
#import <string.h>
#import <dispatch/dispatch.h>

NSString * const AirReceiverLogDidWriteNotification = @"AirReceiverLogDidWriteNotification";

static const NSUInteger AirReceiverLogRingCapacity = 2000;
static NSMutableArray<NSString *> *AirReceiverLogRing;
static NSMutableArray<NSString *> *AirReceiverLogPending;
static dispatch_queue_t AirReceiverLogDiskQueue;
static dispatch_source_t AirReceiverLogFlushTimer;
static dispatch_once_t AirReceiverLogSetupToken;

static BOOL AirReceiverLogLineIsImportant(NSString *line) {
	NSString *lowercaseLine = line.lowercaseString;
	if ([lowercaseLine containsString:@"err |"] || [lowercaseLine hasPrefix:@"err|"]) {
		return YES;
	}
	NSArray<NSString *> *markers = @[
		@"audio",
		@"stats",
		@"sps",
		@"idr",
		@"watchdog",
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

static void AirReceiverLogFlushPending(void) {
	NSArray<NSString *> *pending = nil;
	@synchronized (AirReceiverLogLock()) {
		if (AirReceiverLogPending.count == 0) {
			return;
		}
		pending = [AirReceiverLogPending copy];
		[AirReceiverLogPending removeAllObjects];
	}
	NSMutableString *batch = [NSMutableString string];
	for (NSString *line in pending) {
		[batch appendString:line];
		[batch appendString:@"\n"];
	}
	const char *bytes = batch.UTF8String;
	FILE *file = fopen("/var/mobile/airreceiver.log", "a");
	if (file) {
		fwrite(bytes, 1, strlen(bytes), file);
		fflush(file);
		fclose(file);
	} else {
		NSLog(@"AirReceiver9: cannot append /var/mobile/airreceiver.log: %s", strerror(errno));
	}
}

static void AirReceiverLogSetup(void) {
	dispatch_once(&AirReceiverLogSetupToken, ^{
		AirReceiverLogRing = [NSMutableArray arrayWithCapacity:AirReceiverLogRingCapacity];
		AirReceiverLogPending = [NSMutableArray array];
		AirReceiverLogDiskQueue = dispatch_queue_create("com.user.airreceiver9.log.disk",
			dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0));
		AirReceiverLogFlushTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
			AirReceiverLogDiskQueue);
		dispatch_source_set_timer(AirReceiverLogFlushTimer,
			dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
		dispatch_source_set_event_handler(AirReceiverLogFlushTimer, ^{
			AirReceiverLogFlushPending();
		});
		dispatch_resume(AirReceiverLogFlushTimer);
	});
}

NSArray<NSString *> *AirReceiverLogRecentLines(NSUInteger limit) {
	AirReceiverLogSetup();
	NSMutableArray<NSString *> *importantLines = [NSMutableArray array];
	@synchronized (AirReceiverLogLock()) {
		for (NSString *line in AirReceiverLogRing) {
			if (AirReceiverLogLineIsImportant(line)) {
				[importantLines addObject:line];
			}
		}
	}
	NSUInteger start = importantLines.count > limit ? importantLines.count - limit : 0;
	return [importantLines subarrayWithRange:NSMakeRange(start, importantLines.count - start)];
}

NSArray<NSString *> *AirReceiverLogAllLines(void) {
	AirReceiverLogSetup();
	dispatch_sync(AirReceiverLogDiskQueue, ^{
		AirReceiverLogFlushPending();
	});
	NSData *data = [NSData dataWithContentsOfFile:@"/var/mobile/airreceiver.log"];
	NSString *contents = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
	if (contents) {
		NSMutableArray<NSString *> *lines = [[contents componentsSeparatedByCharactersInSet:
			[NSCharacterSet newlineCharacterSet]] mutableCopy];
		while (lines.count && [lines.lastObject length] == 0) {
			[lines removeLastObject];
		}
		return lines;
	}
	@synchronized (AirReceiverLogLock()) {
		return [AirReceiverLogRing copy];
	}
}

BOOL AirReceiverLogClear(NSError **error) {
	AirReceiverLogSetup();
	@synchronized (AirReceiverLogLock()) {
		NSString *path = @"/var/mobile/airreceiver.log";
		NSFileManager *fileManager = [NSFileManager defaultManager];
		[AirReceiverLogRing removeAllObjects];
		[AirReceiverLogPending removeAllObjects];
		if (![fileManager fileExistsAtPath:path]) {
			return YES;
		}
		return [fileManager removeItemAtPath:path error:error];
	}
}

void AirReceiverLog(NSString *format, ...) {
	AirReceiverLogSetup();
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
	@synchronized (AirReceiverLogLock()) {
		[AirReceiverLogRing addObject:line];
		if (AirReceiverLogRing.count > AirReceiverLogRingCapacity) {
			[AirReceiverLogRing removeObjectAtIndex:0];
		}
		[AirReceiverLogPending addObject:line];
	}

	[[NSNotificationCenter defaultCenter] postNotificationName:AirReceiverLogDidWriteNotification
														object:nil
													  userInfo:@{ @"message": message }];
}
