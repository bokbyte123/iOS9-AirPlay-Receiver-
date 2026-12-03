#import "AirReceiverIdentity.h"
#import "AirReceiverLog.h"
#import "../lib/crypto/tweetnacl.h"
#import <errno.h>
#import <stdint.h>
#import <string.h>
#import <sys/stat.h>

static NSString * const AirReceiverIdentityErrorDomain = @"com.user.airreceiver9.identity";
static NSString * const AirReceiverIdentityKeyPath = @"/var/mobile/Library/airreceiver_key.bin";

void randombytes(unsigned char *buffer, unsigned long long length) {
	if (length > SIZE_MAX) {
		return;
	}
	arc4random_buf(buffer, (size_t)length);
}

static BOOL AirReceiverSecretKeyIsValid(NSData *key) {
	if (key.length != 64) {
		return NO;
	}
	unsigned char signedMessage[64] = {0};
	unsigned char recoveredMessage[64] = {0};
	unsigned long long signedLength = 0;
	unsigned long long recoveredLength = 0;
	const unsigned char *secret = key.bytes;
	return crypto_sign(signedMessage, &signedLength, NULL, 0, secret) == 0 &&
		signedLength == sizeof(signedMessage) &&
		crypto_sign_open(recoveredMessage, &recoveredLength, signedMessage, signedLength, secret + 32) == 0 &&
		recoveredLength == 0;
}

@implementation AirReceiverIdentity

+ (NSData *)keyDataWithError:(NSError **)error {
	static NSData *secretKey;
	@synchronized (self) {
		if (secretKey) {
			return secretKey;
		}

		NSError *fileError = nil;
		NSData *storedKey = [NSData dataWithContentsOfFile:AirReceiverIdentityKeyPath
												   options:0
													 error:&fileError];
		if (AirReceiverSecretKeyIsValid(storedKey)) {
			if (chmod([AirReceiverIdentityKeyPath fileSystemRepresentation], S_IRUSR | S_IWUSR) != 0) {
				int chmodError = errno;
				if (error) {
					*error = [NSError errorWithDomain:NSPOSIXErrorDomain code:chmodError userInfo:nil];
				}
				return nil;
			}
			secretKey = storedKey;
			return secretKey;
		}
		if (storedKey) {
			AirReceiverLog(@"Stored Ed25519 identity is invalid; generating a replacement");
		}
		if (fileError && fileError.code != NSFileReadNoSuchFileError) {
			if (error) {
				*error = fileError;
			}
			return nil;
		}

		NSString *directory = [AirReceiverIdentityKeyPath stringByDeletingLastPathComponent];
		if (![[NSFileManager defaultManager] createDirectoryAtPath:directory
									   withIntermediateDirectories:YES
														attributes:@{NSFilePosixPermissions: @0700}
															 error:&fileError]) {
			if (error) {
				*error = fileError;
			}
			return nil;
		}

		unsigned char generatedKey[64] = {0};
		unsigned char publicKey[32] = {0};
		NSData *validationKey = nil;
		if (crypto_sign_keypair(publicKey, generatedKey) == 0) {
			validationKey = [NSData dataWithBytes:generatedKey length:sizeof(generatedKey)];
		}
		if (!validationKey || memcmp(publicKey, generatedKey + 32, sizeof(publicKey)) != 0 ||
			!AirReceiverSecretKeyIsValid(validationKey)) {
			memset(generatedKey, 0, sizeof(generatedKey));
			if (error) {
				*error = [NSError errorWithDomain:AirReceiverIdentityErrorDomain
											 code:1
										 userInfo:@{NSLocalizedDescriptionKey: @"Ed25519 key generation failed"}];
			}
			return nil;
		}

		NSData *newKey = [NSData dataWithBytes:generatedKey length:sizeof(generatedKey)];
		if (![newKey writeToFile:AirReceiverIdentityKeyPath options:NSDataWritingAtomic error:&fileError]) {
			memset(generatedKey, 0, sizeof(generatedKey));
			if (error) {
				*error = fileError;
			}
			return nil;
		}
		if (chmod([AirReceiverIdentityKeyPath fileSystemRepresentation], S_IRUSR | S_IWUSR) != 0) {
			int chmodError = errno;
			memset(generatedKey, 0, sizeof(generatedKey));
			if (error) {
				*error = [NSError errorWithDomain:NSPOSIXErrorDomain code:chmodError userInfo:nil];
			}
			return nil;
		}
		memset(generatedKey, 0, sizeof(generatedKey));
		secretKey = newKey;
		AirReceiverLog(@"Generated persistent Ed25519 identity at %@", AirReceiverIdentityKeyPath);
		return secretKey;
	}
}

+ (NSData *)publicKeyData:(NSError **)error {
	NSData *key = [self keyDataWithError:error];
	return key.length == 64 ? [key subdataWithRange:NSMakeRange(32, 32)] : nil;
}

+ (NSData *)secretKeyData:(NSError **)error {
	return [self keyDataWithError:error];
}

@end
