#import "Discovery.h"
#import "AirReceiverLog.h"
#import "AirReceiverIdentity.h"
#import "AirPlayConfig.h"
#import <dns_sd.h>
#import <arpa/inet.h>
#import <stdint.h>
#import <string.h>

static NSString * const AirPlayServiceName = @"iPad Screen";
static NSString * const AirPlayModel = @AIRPLAY_CONFIG_MODEL;
static NSString * const AirPlaySourceVersion = @AIRPLAY_CONFIG_SOURCE_VERSION;
static NSString * const AirPlayFeatures = @AIRPLAY_CONFIG_FEATURES_PRIMARY;
static NSString * const AirPlayFlags = @AIRPLAY_CONFIG_FLAGS;
static NSString * const AirPlayDeviceUUID = @"2e388006-13ba-4041-9a67-25dd4a43d536";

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

static NSData *AirPlayTXTRecordData(NSDictionary<NSString *, NSString *> *values) {
	TXTRecordRef record;
	TXTRecordCreate(&record, 0, NULL);
	for (NSString *key in values) {
		const char *keyBytes = key.UTF8String;
		const char *valueBytes = values[key].UTF8String;
		if (!keyBytes || !valueBytes || strlen(valueBytes) > UINT8_MAX) {
			AirReceiverLog(@"Invalid DNS-SD TXT value for key %@", key);
			TXTRecordDeallocate(&record);
			return nil;
		}
		DNSServiceErrorType error = TXTRecordSetValue(&record, keyBytes, (uint8_t)strlen(valueBytes), valueBytes);
		if (error != kDNSServiceErr_NoError) {
			AirReceiverLog(@"TXTRecordSetValue(%@) failed: %d", key, error);
			TXTRecordDeallocate(&record);
			return nil;
		}
	}
	NSData *data = [NSData dataWithBytes:TXTRecordGetBytesPtr(&record)
								  length:TXTRecordGetLength(&record)];
	TXTRecordDeallocate(&record);
	return data;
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
	NSData *key = [self publicKeyData];
	if (!key) {
		return nil;
	}
	const uint8_t *bytes = key.bytes;
	NSMutableString *hex = [NSMutableString stringWithCapacity:key.length * 2];
	for (NSUInteger index = 0; index < key.length; index++) {
		[hex appendFormat:@"%02x", bytes[index]];
	}
	return hex;
}

+ (NSData *)publicKeyData {
	NSError *error = nil;
	NSData *key = [AirReceiverIdentity publicKeyData:&error];
	if (!key) {
		AirReceiverLog(@"Could not load receiver Ed25519 key: %@", error);
	}
	return key;
}

+ (NSData *)airplayTXTRecordData {
	NSString *publicKey = [self publicKey];
	if (!publicKey) {
		return nil;
	}
	NSDictionary *values = @{
		@"deviceid": [self deviceID],
		@"features": AirPlayFeatures,
		@"model": AirPlayModel,
		@"srcvers": AirPlaySourceVersion,
		@"flags": AirPlayFlags,
		@"pk": publicKey,
		@"pi": AirPlayDeviceUUID,
		@"vv": @"2"
	};
	return AirPlayTXTRecordData(values);
}

+ (NSData *)raopTXTRecordData {
	NSString *publicKey = [self publicKey];
	if (!publicKey) {
		return nil;
	}
	NSDictionary *values = @{
		@"txtvers": @"1", @"ch": @"2", @"cn": @"0,1,2,3", @"da": @"true",
		@"et": @"0,3,5", @"md": @"0,1,2", @"pw": @"false", @"sr": @"44100",
		@"ss": @"16", @"tp": @"UDP", @"vn": @"65537", @"vs": AirPlaySourceVersion,
		@"am": AirPlayModel, @"sf": AirPlayFlags, @"ft": AirPlayFeatures,
		@"pk": publicKey, @"vv": @"2"
	};
	return AirPlayTXTRecordData(values);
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
	NSData *airplayTXT = [Discovery airplayTXTRecordData];
	if (!airplayTXT) {
		AirReceiverLog(@"AirPlay DNS-SD TXT record unavailable; not advertising without identity");
		return;
	}

	DNSServiceErrorType error = DNSServiceRegister(&_airplayRef, 0, kDNSServiceInterfaceIndexAny,
												  [[Discovery displayName] UTF8String], "_airplay._tcp",
												  NULL, NULL, htons(7000),
												  (uint16_t)airplayTXT.length,
												  airplayTXT.bytes,
												  AirReceiverDNSServiceCallback, NULL);
	if (error != kDNSServiceErr_NoError) {
		_airplayRef = NULL;
		AirReceiverLog(@"AirPlay DNS-SD registration failed: %d", error);
		return;
	}
	self.airplaySource = [self sourceForService:self.airplayRef];

	NSData *raopTXT = [Discovery raopTXTRecordData];
	if (!raopTXT) {
		[self stopServices];
		return;
	}

	NSString *raopName = [NSString stringWithFormat:@"%@@%@", [Discovery deviceIDCompact], [Discovery displayName]];
	error = DNSServiceRegister(&_raopRef, 0, kDNSServiceInterfaceIndexAny,
							   [raopName UTF8String], "_raop._tcp", NULL, NULL,
							   htons(7000), (uint16_t)raopTXT.length,
							   raopTXT.bytes,
							   AirReceiverDNSServiceCallback, NULL);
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
