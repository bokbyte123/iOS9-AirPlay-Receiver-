#import "AirPlayDisplayProfile.h"

static NSString * const AirPlayDisplayProfileDefaultsKey = @"AirPlayDisplayProfileIndex";

NSUInteger AirPlayDisplayProfileIndex(void) {
	NSInteger index = [[NSUserDefaults standardUserDefaults]
		integerForKey:AirPlayDisplayProfileDefaultsKey];
	return index >= 0 && index < 3 ? (NSUInteger)index : 0;
}

NSUInteger AirPlayDisplayProfileAdvance(void) {
	NSUInteger index = (AirPlayDisplayProfileIndex() + 1) % 3;
	[[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)index
												 forKey:AirPlayDisplayProfileDefaultsKey];
	[[NSUserDefaults standardUserDefaults] synchronize];
	return index;
}

NSDictionary<NSString *, id> *AirPlayDisplayProfileInfo(void) {
	static NSArray<NSDictionary<NSString *, id> *> *profiles;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		profiles = @[
			@{@"name": @"A", @"width": @1024, @"height": @768},
			@{@"name": @"B", @"width": @1280, @"height": @720},
			@{@"name": @"C", @"width": @1920, @"height": @1080}
		];
	});
	return profiles[AirPlayDisplayProfileIndex()];
}

NSString *AirPlayDisplayProfileName(void) {
	return AirPlayDisplayProfileInfo()[@"name"];
}
