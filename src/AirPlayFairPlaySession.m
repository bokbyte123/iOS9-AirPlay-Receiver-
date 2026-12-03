#import "AirPlayFairPlaySession.h"
#import "../lib/fairplay.h"
#import <stdint.h>

static NSString * const AirPlayFairPlayErrorDomain = @"com.user.airreceiver9.fairplay";

static void AirPlayFairPlaySetError(NSError **error, NSInteger code, NSString *message) {
	if (error) {
		*error = [NSError errorWithDomain:AirPlayFairPlayErrorDomain
								 code:code
							 userInfo:@{NSLocalizedDescriptionKey: message}];
	}
}

@interface AirPlayFairPlaySession ()
@property (nonatomic, assign) BOOL handshakeComplete;
@end

@implementation AirPlayFairPlaySession {
	fairplay_t *_fairplay;
}

- (instancetype)init {
	self = [super init];
	if (self) {
		_fairplay = fairplay_init();
		if (!_fairplay) {
			return nil;
		}
	}
	return self;
}

- (NSData *)handleSetup:(NSData *)body error:(NSError **)error {
	self.handshakeComplete = NO;
	if (body.length != 16) {
		AirPlayFairPlaySetError(error, 400, @"fp-setup phase 1 requires 16 bytes");
		return nil;
	}
	const uint8_t *request = body.bytes;
	if (request[4] != 3) {
		AirPlayFairPlaySetError(error, 400, @"Only legacy FairPlay v3 is supported");
		return nil;
	}

	uint8_t response[142] = {0};
	if (fairplay_setup(_fairplay, request, response) != 0) {
		AirPlayFairPlaySetError(error, 400, @"FairPlay v3 phase 1 request is invalid");
		return nil;
	}
	return [NSData dataWithBytes:response length:sizeof(response)];
}

- (NSData *)handleHandshake:(NSData *)body error:(NSError **)error {
	self.handshakeComplete = NO;
	if (body.length != 164) {
		AirPlayFairPlaySetError(error, 400, @"fp-setup phase 2 requires 164 bytes");
		return nil;
	}
	const uint8_t *request = body.bytes;
	if (request[4] != 3) {
		AirPlayFairPlaySetError(error, 400, @"Only legacy FairPlay v3 is supported");
		return nil;
	}

	uint8_t response[32] = {0};
	if (fairplay_handshake(_fairplay, request, response) != 0) {
		AirPlayFairPlaySetError(error, 400, @"FairPlay v3 phase 2 request is invalid");
		return nil;
	}
	self.handshakeComplete = YES;
	return [NSData dataWithBytes:response length:sizeof(response)];
}

- (NSData *)decryptEncryptedKey:(NSData *)encryptedKey error:(NSError **)error {
	if (!self.handshakeComplete || encryptedKey.length != 72) {
		AirPlayFairPlaySetError(error, 400, @"FairPlay key requires a completed 164-byte handshake and 72-byte ekey");
		return nil;
	}
	uint8_t clearKey[16] = {0};
	if (fairplay_decrypt(_fairplay, encryptedKey.bytes, clearKey) != 0) {
		AirPlayFairPlaySetError(error, 400, @"FairPlay ekey decryption failed");
		return nil;
	}
	return [NSData dataWithBytes:clearKey length:sizeof(clearKey)];
}

- (void)dealloc {
	fairplay_destroy(_fairplay);
}

@end
