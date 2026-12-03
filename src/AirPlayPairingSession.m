#import "AirPlayPairingSession.h"
#import "../lib/crypto/tweetnacl.h"
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <stdlib.h>
#import <stdint.h>
#import <string.h>

static NSString * const AirPlayPairingErrorDomain = @"com.user.airreceiver9.pairing";
static const size_t AirPlayPairingKeySize = 32;

static void AirPlayPairingSetError(NSError **error, NSInteger code, NSString *message) {
	if (error) {
		*error = [NSError errorWithDomain:AirPlayPairingErrorDomain
								 code:code
							 userInfo:@{NSLocalizedDescriptionKey: message}];
	}
}

static BOOL AirPlayPairingDeriveKey(const char *label,
									const uint8_t sharedSecret[32],
									uint8_t key[16]) {
	uint8_t digest[CC_SHA512_DIGEST_LENGTH] = {0};
	CC_SHA512_CTX context;
	CC_LONG labelLength = (CC_LONG)strlen(label);
	BOOL success = CC_SHA512_Init(&context) == 1 &&
		CC_SHA512_Update(&context, label, labelLength) == 1 &&
		CC_SHA512_Update(&context, sharedSecret, 32) == 1 &&
		CC_SHA512_Final(digest, &context) == 1;
	if (success) {
		memcpy(key, digest, 16);
	}
	memset(digest, 0, sizeof(digest));
	memset(&context, 0, sizeof(context));
	return success;
}

static BOOL AirPlayPairingCryptCTR(const uint8_t key[16],
								   const uint8_t iv[16],
								   const uint8_t *input,
								   size_t length,
								   uint8_t *output) {
	CCCryptorRef cryptor = NULL;
	CCCryptorStatus status = CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR,
													 kCCAlgorithmAES, ccNoPadding,
													 iv, key, 16, NULL, 0, 0,
													 kCCModeOptionCTR_BE, &cryptor);
	if (status != kCCSuccess) {
		return NO;
	}
	size_t moved = 0;
	status = CCCryptorUpdate(cryptor, input, length, output, length, &moved);
	if (status == kCCSuccess && moved == length) {
		uint8_t finalOutput[16] = {0};
		size_t finalLength = 0;
		status = CCCryptorFinal(cryptor, finalOutput, sizeof(finalOutput), &finalLength);
		memset(finalOutput, 0, sizeof(finalOutput));
		if (status == kCCSuccess && finalLength == 0) {
			CCCryptorRelease(cryptor);
			return YES;
		}
	}
	CCCryptorRelease(cryptor);
	return NO;
}

static void AirPlayPairingAdvanceCounter(uint8_t counter[16], uint32_t blocks) {
	while (blocks-- > 0) {
		for (NSInteger index = 15; index >= 0; index--) {
			counter[index]++;
			if (counter[index] != 0) {
				break;
			}
		}
	}
}

@interface AirPlayPairingSession ()
@property (nonatomic, copy) NSData *receiverSecretKey;
@property (nonatomic, assign) BOOL pairSetupComplete;
@property (nonatomic, assign) BOOL pairVerifyStarted;
@property (nonatomic, assign) BOOL pairVerifyComplete;
@end

@implementation AirPlayPairingSession {
	uint8_t _serverPrivateKey[32];
	uint8_t _serverPublicKey[32];
	uint8_t _clientPublicKey[32];
	uint8_t _clientEd25519Key[32];
	uint8_t _sharedSecret[32];
}

- (instancetype)initWithReceiverSecretKey:(NSData *)secretKey {
	if (secretKey.length != 64) {
		return nil;
	}
	self = [super init];
	if (self) {
		_receiverSecretKey = [secretKey copy];
	}
	return self;
}

- (NSData *)handlePairSetup:(NSData *)body error:(NSError **)error {
	if (body.length != AirPlayPairingKeySize) {
		AirPlayPairingSetError(error, 400, @"pair-setup requires a 32-byte public key");
		return nil;
	}
	self.pairSetupComplete = YES;
	self.pairVerifyStarted = NO;
	self.pairVerifyComplete = NO;
	memset(_serverPrivateKey, 0, sizeof(_serverPrivateKey));
	memset(_serverPublicKey, 0, sizeof(_serverPublicKey));
	memset(_clientPublicKey, 0, sizeof(_clientPublicKey));
	memset(_clientEd25519Key, 0, sizeof(_clientEd25519Key));
	memset(_sharedSecret, 0, sizeof(_sharedSecret));
	return [self.receiverSecretKey subdataWithRange:NSMakeRange(32, 32)];
}

- (NSData *)handlePairVerify:(NSData *)body error:(NSError **)error {
	if (body.length != 68) {
		AirPlayPairingSetError(error, 400, @"pair-verify request must contain 68 bytes");
		return nil;
	}
	if (!self.pairSetupComplete) {
		AirPlayPairingSetError(error, 400, @"pair-setup has not completed on this connection");
		return nil;
	}

	const uint8_t *request = body.bytes;
	if (request[0] == 1) {
		arc4random_buf(_serverPrivateKey, sizeof(_serverPrivateKey));
		memcpy(_clientPublicKey, request + 4, sizeof(_clientPublicKey));
		memcpy(_clientEd25519Key, request + 4 + sizeof(_clientPublicKey),
			   sizeof(_clientEd25519Key));
		if (crypto_scalarmult_base(_serverPublicKey, _serverPrivateKey) != 0 ||
			crypto_scalarmult(_sharedSecret, _serverPrivateKey, _clientPublicKey) != 0) {
			AirPlayPairingSetError(error, 500, @"X25519 key agreement failed");
			return nil;
		}
		uint8_t sharedSecretNonzero = 0;
		for (size_t index = 0; index < sizeof(_sharedSecret); index++) {
			sharedSecretNonzero |= _sharedSecret[index];
		}
		if (sharedSecretNonzero == 0) {
			AirPlayPairingSetError(error, 400, @"X25519 produced an all-zero shared secret");
			return nil;
		}

		uint8_t signedMessage[128] = {0};
		uint8_t message[64] = {0};
		uint8_t signature[64] = {0};
		unsigned long long signedLength = 0;
		memcpy(message, _serverPublicKey, 32);
		memcpy(message + 32, _clientPublicKey, 32);
		if (crypto_sign(signedMessage, &signedLength, message, sizeof(message),
						self.receiverSecretKey.bytes) != 0 ||
			signedLength != sizeof(signedMessage)) {
			memset(message, 0, sizeof(message));
			memset(signedMessage, 0, sizeof(signedMessage));
			AirPlayPairingSetError(error, 500, @"Ed25519 response signature failed");
			return nil;
		}
		memcpy(signature, signedMessage, sizeof(signature));
		memset(message, 0, sizeof(message));

		uint8_t key[16] = {0};
		uint8_t iv[16] = {0};
		if (!AirPlayPairingDeriveKey("Pair-Verify-AES-Key", _sharedSecret, key) ||
			!AirPlayPairingDeriveKey("Pair-Verify-AES-IV", _sharedSecret, iv)) {
			memset(signedMessage, 0, sizeof(signedMessage));
			AirPlayPairingSetError(error, 500, @"SHA-512 key derivation failed");
			return nil;
		}
		uint8_t encryptedSignature[64] = {0};
		BOOL encrypted = AirPlayPairingCryptCTR(key, iv, signature,
											   sizeof(signature), encryptedSignature);
		memset(key, 0, sizeof(key));
		memset(iv, 0, sizeof(iv));
		memset(signature, 0, sizeof(signature));
		memset(signedMessage, 0, sizeof(signedMessage));
		if (!encrypted) {
			AirPlayPairingSetError(error, 500, @"AES-CTR response encryption failed");
			return nil;
		}

		NSMutableData *response = [NSMutableData dataWithCapacity:96];
		[response appendBytes:_serverPublicKey length:sizeof(_serverPublicKey)];
		[response appendBytes:encryptedSignature length:sizeof(encryptedSignature)];
		memset(encryptedSignature, 0, sizeof(encryptedSignature));
		self.pairVerifyStarted = YES;
		self.pairVerifyComplete = NO;
		return response;
	}

	if (request[0] != 0 || !self.pairVerifyStarted || self.pairVerifyComplete) {
		AirPlayPairingSetError(error, 400, @"unexpected pair-verify phase");
		return nil;
	}

	uint8_t key[16] = {0};
	uint8_t iv[16] = {0};
	if (!AirPlayPairingDeriveKey("Pair-Verify-AES-Key", _sharedSecret, key) ||
		!AirPlayPairingDeriveKey("Pair-Verify-AES-IV", _sharedSecret, iv)) {
		AirPlayPairingSetError(error, 500, @"SHA-512 key derivation failed");
		return nil;
	}
	AirPlayPairingAdvanceCounter(iv, 4);
	uint8_t decryptedSignature[64] = {0};
	BOOL decrypted = AirPlayPairingCryptCTR(key, iv, request + 4,
											sizeof(decryptedSignature), decryptedSignature);
	memset(key, 0, sizeof(key));
	memset(iv, 0, sizeof(iv));
	if (!decrypted) {
		memset(decryptedSignature, 0, sizeof(decryptedSignature));
		AirPlayPairingSetError(error, 500, @"AES-CTR request decryption failed");
		return nil;
	}

	uint8_t signedMessage[128] = {0};
	uint8_t recoveredMessage[128] = {0};
	unsigned long long recoveredLength = 0;
	memcpy(signedMessage, decryptedSignature, sizeof(decryptedSignature));
	memcpy(signedMessage + sizeof(decryptedSignature), _clientPublicKey, 32);
	memcpy(signedMessage + sizeof(decryptedSignature) + 32, _serverPublicKey, 32);
	int verifyResult = crypto_sign_open(recoveredMessage, &recoveredLength,
										signedMessage, sizeof(signedMessage),
										_clientEd25519Key);
	BOOL signatureValid = verifyResult == 0 && recoveredLength == 64 &&
		memcmp(recoveredMessage, signedMessage + sizeof(decryptedSignature), 64) == 0;
	memset(decryptedSignature, 0, sizeof(decryptedSignature));
	memset(signedMessage, 0, sizeof(signedMessage));
	memset(recoveredMessage, 0, sizeof(recoveredMessage));
	if (!signatureValid) {
		self.pairVerifyStarted = NO;
		AirPlayPairingSetError(error, 470, @"client Ed25519 signature verification failed");
		return nil;
	}

	self.pairVerifyComplete = YES;
	return [NSData data];
}

- (NSData *)sharedSecretForActiveSession {
	if (!self.pairVerifyComplete) {
		return nil;
	}
	return [NSData dataWithBytes:_sharedSecret length:sizeof(_sharedSecret)];
}

- (void)dealloc {
	memset(_serverPrivateKey, 0, sizeof(_serverPrivateKey));
	memset(_serverPublicKey, 0, sizeof(_serverPublicKey));
	memset(_clientPublicKey, 0, sizeof(_clientPublicKey));
	memset(_clientEd25519Key, 0, sizeof(_clientEd25519Key));
	memset(_sharedSecret, 0, sizeof(_sharedSecret));
}

@end
