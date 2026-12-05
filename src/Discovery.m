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

static NSData *AirPlayTXTRecordData(NSDictionary<NSString *, NSString *> *values) {
	TXTRecordRef record;
	TXTRecordCreate(&record, 0, NULL);
	NSArray<NSString *> *keys = [[values allKeys] sortedArrayUsingSelector:@selector(compare:)];
	for (NSString *key in keys) {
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

static void AirReceiverLogTXTRecord(NSData *data, NSString *serviceName,
									NSString *serviceType, uint16_t port) {
	NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
	const uint8_t *bytes = data.bytes;
	for (NSUInteger index = 0; index < data.length; index++) {
		[hex appendFormat:@"%02x", bytes[index]];
	}
	AirReceiverLog(@"DNS-SD service %@.%@ port %u TXT hex (%lu bytes): %@",
				   serviceName, serviceType, (unsigned int)port,
				   (unsigned long)data.length, hex);

	uint16_t count = TXTRecordGetCount((uint16_t)data.length, data.bytes);
	for (uint16_t index = 0; index < count; index++) {
		char key[256] = {0};
		uint8_t valueLength = 0;
		const void *value = NULL;
		DNSServiceErrorType error = TXTRecordGetItemAtIndex((uint16_t)data.length, data.bytes,
														 index, (uint16_t)sizeof(key), key,
														 &valueLength, &value);
		if (error != kDNSServiceErr_NoError) {
			AirReceiverLog(@"DNS-SD TXT decode failed at index %u: %d",
						   (unsigned int)index, error);
			continue;
		}
		key[sizeof(key) - 1] = '\0';
		NSString *keyString = [NSString stringWithUTF8String:key] ?: @"(invalid key)";
		NSString *valueString = [[NSString alloc] initWithBytes:value
														length:valueLength
													  encoding:NSUTF8StringEncoding];
		if (valueString) {
			AirReceiverLog(@"DNS-SD TXT %@=%@", keyString, valueString);
		} else {
			const uint8_t *valueBytes = value;
			NSMutableString *valueHex = [NSMutableString string];
			for (uint8_t byteIndex = 0; byteIndex < valueLength; byteIndex++) {
				[valueHex appendFormat:@"%02x", valueBytes[byteIndex]];
			}
			AirReceiverLog(@"DNS-SD TXT %@=<%u bytes hex %@>",
						   keyString, (unsigned int)valueLength, valueHex);
		}
	}
}

static NSDictionary<NSString *, NSData *> *AirReceiverTXTRecordValues(NSData *data) {
	NSMutableDictionary<NSString *, NSData *> *values = [NSMutableDictionary dictionary];
	uint16_t count = TXTRecordGetCount((uint16_t)data.length, data.bytes);
	for (uint16_t index = 0; index < count; index++) {
		char key[256] = {0};
		uint8_t valueLength = 0;
		const void *value = NULL;
		DNSServiceErrorType error = TXTRecordGetItemAtIndex((uint16_t)data.length, data.bytes,
														 index, (uint16_t)sizeof(key), key,
														 &valueLength, &value);
		if (error != kDNSServiceErr_NoError) {
			continue;
		}
		key[sizeof(key) - 1] = '\0';
		NSString *keyString = [NSString stringWithUTF8String:key];
		if (keyString) {
			values[keyString] = [NSData dataWithBytes:value length:valueLength];
		}
	}
	return values;
}

static void AirReceiverLogAirPlayTXTComparison(NSData *advertisedTXT, NSData *infoTXT) {
	if ([advertisedTXT isEqualToData:infoTXT]) {
		AirReceiverLog(@"AirPlay TXT vs /info txtAirPlay: MATCH (byte-for-byte)");
		return;
	}
	NSDictionary<NSString *, NSData *> *advertisedValues = AirReceiverTXTRecordValues(advertisedTXT);
	NSDictionary<NSString *, NSData *> *infoValues = AirReceiverTXTRecordValues(infoTXT);
	NSMutableSet<NSString *> *allKeys = [NSMutableSet setWithArray:advertisedValues.allKeys];
	for (NSString *key in infoValues) {
		[allKeys addObject:key];
	}
	for (NSString *key in [[allKeys allObjects] sortedArrayUsingSelector:@selector(compare:)]) {
		if (![advertisedValues[key] isEqualToData:infoValues[key]]) {
			AirReceiverLog(@"AirPlay TXT vs /info txtAirPlay: MISMATCH tại khóa %@",
						   key);
			return;
		}
	}
	AirReceiverLog(@"AirPlay TXT vs /info txtAirPlay: MISMATCH tại khóa (TXT encoding/order)");
}

@interface Discovery ()
@property (nonatomic, assign) DNSServiceRef airplayRef;
@property (nonatomic, assign) DNSServiceRef raopRef;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t airplaySource;
@property (nonatomic, strong) dispatch_source_t raopSource;
@property (nonatomic, assign) NSTimeInterval retryDelay;
@property (nonatomic, assign) BOOL stopped;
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
		[octets addObject:[[compact substringWithRange:NSMakeRange(index, 2)] lowercaseString]];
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
	static NSData *recordData;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		NSString *publicKey = [self publicKey];
		if (!publicKey) {
			return;
		}
		NSDictionary *values = @{
			@"deviceid": [self deviceID],
			@"features": AirPlayFeatures,
			@"pw": @"false",
			@"flags": AirPlayFlags,
			@"model": AirPlayModel,
			@"pk": publicKey,
			@"pi": AirPlayDeviceUUID,
			@"srcvers": AirPlaySourceVersion,
			@"vv": @"2"
		};
		recordData = AirPlayTXTRecordData(values);
	});
	return recordData;
}

+ (NSData *)raopTXTRecordData {
	static NSData *recordData;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		NSString *publicKey = [self publicKey];
		if (!publicKey) {
			return;
		}
		NSDictionary *values = @{
			@"txtvers": @"1", @"ch": @"2", @"cn": @"0,1,2,3", @"da": @"true",
			@"et": @"0,3,5", @"vv": @"2", @"ft": AirPlayFeatures,
			@"am": AirPlayModel, @"md": @"0,1,2", @"rhd": @"5.6.0.0",
			@"pw": @"false", @"sr": @"44100", @"ss": @"16", @"sv": @"false",
			@"tp": @"UDP", @"sf": AirPlayFlags, @"vs": AirPlaySourceVersion,
			@"vn": @"65537", @"pk": publicKey
		};
		recordData = AirPlayTXTRecordData(values);
	});
	return recordData;
}

+ (void)logAirPlayTXTComparisonWithInfoData:(NSData *)infoData {
	NSData *advertisedTXT = [self airplayTXTRecordData];
	if (!advertisedTXT || !infoData) {
		AirReceiverLog(@"AirPlay TXT vs /info txtAirPlay: MISMATCH tại khóa (record unavailable)");
		return;
	}
	AirReceiverLogAirPlayTXTComparison(advertisedTXT, infoData);
}

- (void)start {
	if (self.queue || self.airplayRef || self.raopRef) {
		return;
	}
	self.stopped = NO;
	self.retryDelay = 2.0;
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
		if (serviceRef != self.airplayRef && serviceRef != self.raopRef) {
			return;
		}
		DNSServiceErrorType error = DNSServiceProcessResult(serviceRef);
		if (error != kDNSServiceErr_NoError) {
			[self scheduleRegistrationRetryForError:error];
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

	AirReceiverLogTXTRecord(airplayTXT, [Discovery displayName], @"_airplay._tcp", 7000);
	DNSServiceErrorType error = DNSServiceRegister(&_airplayRef, 0, kDNSServiceInterfaceIndexAny,
												  [[Discovery displayName] UTF8String], "_airplay._tcp",
												  NULL, NULL, htons(7000),
												  (uint16_t)airplayTXT.length,
												  airplayTXT.bytes,
												  AirReceiverDNSServiceCallback, NULL);
	if (error != kDNSServiceErr_NoError) {
		_airplayRef = NULL;
		AirReceiverLog(@"AirPlay DNS-SD registration failed: %d", error);
		[self scheduleRegistrationRetryForError:error];
		return;
	}
	self.airplaySource = [self sourceForService:self.airplayRef];
	if (!self.airplaySource) {
		[self stopServices];
		[self scheduleRegistrationRetryForError:kDNSServiceErr_ServiceNotRunning];
		return;
	}

	NSData *raopTXT = [Discovery raopTXTRecordData];
	if (!raopTXT) {
		[self stopServices];
		return;
	}

	NSString *raopName = [NSString stringWithFormat:@"%@@%@", [Discovery deviceIDCompact], [Discovery displayName]];
	AirReceiverLogTXTRecord(raopTXT, raopName, @"_raop._tcp", 7000);
	error = DNSServiceRegister(&_raopRef, 0, kDNSServiceInterfaceIndexAny,
							   [raopName UTF8String], "_raop._tcp", NULL, NULL,
							   htons(7000), (uint16_t)raopTXT.length,
							   raopTXT.bytes,
							   AirReceiverDNSServiceCallback, NULL);
	if (error != kDNSServiceErr_NoError) {
		_raopRef = NULL;
		AirReceiverLog(@"RAOP DNS-SD registration failed: %d", error);
		[self stopServices];
		[self scheduleRegistrationRetryForError:error];
		return;
	}
	self.raopSource = [self sourceForService:self.raopRef];
	if (!self.raopSource) {
		[self stopServices];
		[self scheduleRegistrationRetryForError:kDNSServiceErr_ServiceNotRunning];
		return;
	}
	self.retryDelay = 2.0;
	AirReceiverLog(@"DNS-SD services registered successfully");
	AirReceiverLog(@"Advertising %@ on _airplay._tcp and _raop._tcp port 7000", [Discovery displayName]);
}

- (void)scheduleRegistrationRetryForError:(DNSServiceErrorType)error {
	[self stopServices];
	if (self.stopped || !self.queue) {
		return;
	}
	NSTimeInterval delay = self.retryDelay > 0 ? self.retryDelay : 2.0;
	AirReceiverLog(@"DNS-SD error %d; retrying registration in %.0fs", error, delay);
	self.retryDelay = MIN(delay * 2.0, 30.0);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
				   self.queue, ^{
		if (!self.stopped && !self.airplayRef && !self.raopRef) {
			[self registerServices];
		}
	});
}

- (void)stop {
	if (!self.queue) {
		return;
	}
	dispatch_sync(self.queue, ^{
		self.stopped = YES;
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
