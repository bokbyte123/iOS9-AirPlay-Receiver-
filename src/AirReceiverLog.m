#import "AirReceiverLog.h"
#import <stdio.h>
#import <errno.h>
#import <string.h>

NSString * const AirReceiverLogDidWriteNotification = @"AirReceiverLogDidWriteNotification";

static NSObject *AirReceiverLogLock(void) {
	static NSObject *lock;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		lock = [[NSObject alloc] init];
	});
	return lock;
}

void AirReceiverLog(NSString *format, ...) {
	va_list arguments;
	va_start(arguments, format);
	NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
	va_end(arguments);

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
