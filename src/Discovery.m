#import "Discovery.h"
#import "AirReceiverLog.h"
#import "AirPlayConfig.h"
#import <dns_sd.h>
#import <arpa/inet.h>

static NSString * const AirPlayServiceName = @"iPad Screen";
static NSString * const AirPlayModel = @AIRPLAY_CONFIG_MODEL;
static NSString * const AirPlaySourceVersion = @AIRPLAY_CONFIG_SOURCE_VERSION;
static NSString * const AirPlayFeatures = @AIRPLAY_CONFIG_FEATURES_PRIMARY;
static NSString * const AirPlayFlags = @AIRPLAY_CONFIG_FLAGS;
static NSString * const AirPlayPublicKey = @"b07727d6f6cd6e08b58ede525ec3cdeaa252ad9f683feb212ef8a205246554e7";
static NSString * const AirPlayDeviceUUID = @"2e388006-13ba-4041-9a67-25dd4a43d536";
static NSString * const AirPlayRAOPKeys[] = {@"txtvers", @"ch", @"cn", @"da", @"et", @"md", @"pw", @"sr",
	@"ss", @"tp", @"vn", @"vs", @"am", @"sf", @"ft", @"pk", @"vv"};
static NSString * const AirPlayRAOPValues[] = {@"1", @"2", @"0,1,2,3", @"true", @"0,3,5", @"0,1,2", @"false",
	@"44100", @"16", @"UDP", @"65537", AirPlaySourceVersion, AirPlayModel, AirPlayFlags,
	AirPlayFeatures, AirPlayPublicKey, @"2"};

@interface Discovery ()
@property (nonatomic, assign) DNSServiceRef airplayRef;
@property (nonatomic, assign) DNSServiceRef raopRef;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t airplaySource;
@property (nonatomic, strong) dispatch_source_t raopSource;
@end

static void AirReceiverDNSServiceCallback(DNSServiceRef serviceRef,
										 DNSServiceFlags flags,
										 DNSServiceErrorType errorCode,
										 const char *name,
										 const char *regtype,
										 const char *domain,
										 void *context) {
	(void)serviceRef;
	(void)flags;
	(void)context;
	AirReceiverLog(@"DNS-SD %@ registration %@.%@ returned %d",
				   [NSString stringWithUTF8String:name ?: ""],
				   [NSString stringWithUTF8String:regtype ?: ""],
				   [NSString stringWithUTF8String:domain ?: ""],
				   errorCode);
}

@implementation Discovery

+ (NSString *)deviceIDCompact {
	static NSString *deviceID;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
		NSString *savedID = [defaults stringForKey:@"AirReceiver9DeviceID"];
		NSCharacterSet *hexCharacters = [NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEF"];
		BOOL valid = savedID.length == 12 &&
			[savedID.uppercaseString rangeOfCharacterFromSet:[hexCharacters invertedSet]].location == NSNotFound;
		if (valid) {
			deviceID = savedID.uppercaseString;
		} else {
			uint8_t bytes[6];
			arc4random_buf(bytes, sizeof(bytes));
			bytes[0] = (uint8_t)((bytes[0] & 0xFE) | 0x02);
			deviceID = [NSString stringWithFormat:@"%02X%02X%02X%02X%02X%02X",
						bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5]];
			[defaults setObject:deviceID forKey:@"AirReceiver9DeviceID"];
			[defaults synchronize];
		}
	});
	return deviceID;
}

+ (NSString *)deviceID {
	NSString *compact = [self deviceIDCompact];
	NSMutableArray *octets = [NSMutableArray arrayWithCapacity:6];
	for (NSUInteger index = 0; index < compact.length; index += 2) {
		[octets addObject:[compact substringWithRange:NSMakeRange(index, 2)]];
	}
	return [octets componentsJoinedByString:@":"];
}

+ (NSString *)displayName {
	return AirPlayServiceName;
}

+ (NSString *)publicKey {
	return AirPlayPublicKey;
}

- (void)start {
	if (self.airplayRef || self.raopRef) {
		return;
	}
	self.queue = dispatch_queue_create("com.user.airreceiver9.discovery", DISPATCH_QUEUE_SERIAL);
	dispatch_async(self.queue, ^{
		[self registerServices];
	});
}

- (BOOL)setTXTValue:(NSString *)value forKey:(NSString *)key inRecord:(TXTRecordRef *)record {
	const char *keyBytes = [key UTF8String];
	const char *valueBytes = [value UTF8String];
	DNSServiceErrorType error = TXTRecordSetValue(record, keyBytes, (uint8_t)strlen(valueBytes), valueBytes);
	if (error != kDNSServiceErr_NoError) {
		AirReceiverLog(@"TXTRecordSetValue(%@) failed: %d", key, error);
		return NO;
	}
	return YES;
}

- (dispatch_source_t)sourceForService:(DNSServiceRef)serviceRef {
	int descriptor = DNSServiceRefSockFD(serviceRef);
	if (descriptor < 0) {
		AirReceiverLog(@"DNSServiceRefSockFD failed");
		return nil;
	}
	dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
													  (uintptr_t)descriptor, 0, self.queue);
	if (!source) {
		AirReceiverLog(@"Could not create DNS-SD dispatch source");
		return nil;
	}
	dispatch_source_set_event_handler(source, ^{
		DNSServiceErrorType error = DNSServiceProcessResult(serviceRef);
		if (error != kDNSServiceErr_NoError) {
			AirReceiverLog(@"DNSServiceProcessResult failed: %d", error);
		}
	});
	dispatch_resume(source);
	return source;
}

- (void)registerServices {
	TXTRecordRef airplayTXT;
	TXTRecordCreate(&airplayTXT, 0, NULL);
	NSDictionary *airplayValues = @{
		@"deviceid": [Discovery deviceID],
		@"features": AirPlayFeatures,
		@"model": AirPlayModel,
		@"srcvers": AirPlaySourceVersion,
		@"flags": AirPlayFlags,
		@"pk": AirPlayPublicKey,
		@"pi": AirPlayDeviceUUID,
		@"vv": @"2"
	};
	for (NSString *key in airplayValues) {
		if (![self setTXTValue:airplayValues[key] forKey:key inRecord:&airplayTXT]) {
			TXTRecordDeallocate(&airplayTXT);
			return;
		}
	}

	DNSServiceErrorType error = DNSServiceRegister(&_airplayRef, 0, kDNSServiceInterfaceIndexAny,
												  [[Discovery displayName] UTF8String], "_airplay._tcp",
												  NULL, NULL, htons(7000),
												  TXTRecordGetLength(&airplayTXT),
												  TXTRecordGetBytesPtr(&airplayTXT),
												  AirReceiverDNSServiceCallback, NULL);
	TXTRecordDeallocate(&airplayTXT);
	if (error != kDNSServiceErr_NoError) {
		_airplayRef = NULL;
		AirReceiverLog(@"AirPlay DNS-SD registration failed: %d", error);
		return;
	}
	self.airplaySource = [self sourceForService:self.airplayRef];

	TXTRecordRef raopTXT;
	TXTRecordCreate(&raopTXT, 0, NULL);
	for (NSUInteger index = 0; index < sizeof(AirPlayRAOPKeys) / sizeof(AirPlayRAOPKeys[0]); index++) {
		if (![self setTXTValue:AirPlayRAOPValues[index] forKey:AirPlayRAOPKeys[index] inRecord:&raopTXT]) {
			TXTRecordDeallocate(&raopTXT);
			[self stopServices];
			return;
		}
	}

	NSString *raopName = [NSString stringWithFormat:@"%@@%@", [Discovery deviceIDCompact], [Discovery displayName]];
	error = DNSServiceRegister(&_raopRef, 0, kDNSServiceInterfaceIndexAny,
							   [raopName UTF8String], "_raop._tcp", NULL, NULL,
							   htons(7000), TXTRecordGetLength(&raopTXT),
							   TXTRecordGetBytesPtr(&raopTXT),
							   AirReceiverDNSServiceCallback, NULL);
	TXTRecordDeallocate(&raopTXT);
	if (error != kDNSServiceErr_NoError) {
		_raopRef = NULL;
		AirReceiverLog(@"RAOP DNS-SD registration failed: %d", error);
		[self stopServices];
		return;
	}
	self.raopSource = [self sourceForService:self.raopRef];
	AirReceiverLog(@"Advertising %@ on _airplay._tcp and _raop._tcp port 7000", [Discovery displayName]);
}

- (void)stop {
	if (!self.queue) {
		return;
	}
	dispatch_sync(self.queue, ^{
		[self stopServices];
	});
	self.queue = nil;
}

- (void)stopServices {
	if (self.airplaySource) {
		dispatch_source_cancel(self.airplaySource);
		self.airplaySource = nil;
	}
	if (self.raopSource) {
		dispatch_source_cancel(self.raopSource);
		self.raopSource = nil;
	}
	if (self.airplayRef) {
		DNSServiceRefDeallocate(self.airplayRef);
		self.airplayRef = NULL;
	}
	if (self.raopRef) {
		DNSServiceRefDeallocate(self.raopRef);
		self.raopRef = NULL;
	}
}

@end
