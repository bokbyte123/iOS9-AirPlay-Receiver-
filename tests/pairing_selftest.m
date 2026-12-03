#import "../src/AirPlayPairingSession.h"
#import "../lib/crypto/tweetnacl.h"
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <assert.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

void randombytes(unsigned char *output, unsigned long long length) {
	arc4random_buf(output, (size_t)length);
}

static void deriveKey(const char *label, const uint8_t sharedSecret[32], uint8_t key[16]) {
	uint8_t digest[CC_SHA512_DIGEST_LENGTH];
	CC_SHA512_CTX context;
	assert(CC_SHA512_Init(&context) == 1);
	assert(CC_SHA512_Update(&context, label, (CC_LONG)strlen(label)) == 1);
	assert(CC_SHA512_Update(&context, sharedSecret, 32) == 1);
	assert(CC_SHA512_Final(digest, &context) == 1);
	memcpy(key, digest, 16);
	memset(digest, 0, sizeof(digest));
}

static void advanceCounter(uint8_t counter[16], unsigned int blocks) {
	while (blocks-- > 0) {
		for (int index = 15; index >= 0; index--) {
			counter[index]++;
			if (counter[index] != 0) {
				break;
			}
		}
	}
}

static void cryptCTR(const uint8_t key[16], const uint8_t iv[16],
					 const uint8_t input[64], uint8_t output[64]) {
	CCCryptorRef cryptor = NULL;
	assert(CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES,
								   ccNoPadding, iv, key, 16, NULL, 0, 0,
								   kCCModeOptionCTR_BE, &cryptor) == kCCSuccess);
	size_t moved = 0;
	assert(CCCryptorUpdate(cryptor, input, 64, output, 64, &moved) == kCCSuccess);
	assert(moved == 64);
	uint8_t finalOutput[16] = {0};
	size_t finalLength = 0;
	assert(CCCryptorFinal(cryptor, finalOutput, sizeof(finalOutput), &finalLength) == kCCSuccess);
	assert(finalLength == 0);
	memset(finalOutput, 0, sizeof(finalOutput));
	CCCryptorRelease(cryptor);
}

int main(void) {
	@autoreleasepool {
		uint8_t receiverPublicKey[32], receiverSecretKey[64];
		uint8_t clientEdPublicKey[32], clientEdSecretKey[64];
		uint8_t clientXPrivateKey[32], clientXPublicKey[32];
		uint8_t clientSharedSecret[32];
		assert(crypto_sign_keypair(receiverPublicKey, receiverSecretKey) == 0);
		assert(crypto_sign_keypair(clientEdPublicKey, clientEdSecretKey) == 0);
		arc4random_buf(clientXPrivateKey, sizeof(clientXPrivateKey));
		assert(crypto_scalarmult_base(clientXPublicKey, clientXPrivateKey) == 0);

		AirPlayPairingSession *session = [[AirPlayPairingSession alloc]
			initWithReceiverSecretKey:[NSData dataWithBytes:receiverSecretKey
														 length:sizeof(receiverSecretKey)]];
		assert(session);
		NSError *error = nil;
		NSData *setupResponse = [session handlePairSetup:[NSData dataWithBytes:clientEdPublicKey
																		length:sizeof(clientEdPublicKey)]
													error:&error];
		assert(setupResponse.length == sizeof(receiverPublicKey) && !error);
		assert(memcmp(setupResponse.bytes, receiverPublicKey, sizeof(receiverPublicKey)) == 0);

		uint8_t verifyRequest1[68] = {1, 0, 0, 0};
		memcpy(verifyRequest1 + 4, clientXPublicKey, sizeof(clientXPublicKey));
		memcpy(verifyRequest1 + 36, clientEdPublicKey, sizeof(clientEdPublicKey));
		NSData *verifyResponse1 = [session handlePairVerify:[NSData dataWithBytes:verifyRequest1
																			length:sizeof(verifyRequest1)]
													 error:&error];
		assert(verifyResponse1.length == 96 && !error);
		const uint8_t *responseBytes = verifyResponse1.bytes;
		assert(crypto_scalarmult(clientSharedSecret, clientXPrivateKey, responseBytes) == 0);

		uint8_t aesKey[16], aesIV[16], decryptedServerSignature[64];
		deriveKey("Pair-Verify-AES-Key", clientSharedSecret, aesKey);
		deriveKey("Pair-Verify-AES-IV", clientSharedSecret, aesIV);
		cryptCTR(aesKey, aesIV, responseBytes + 32, decryptedServerSignature);
		uint8_t serverSignedMessage[128] = {0}, recoveredMessage[128];
		uint8_t expectedServerSignedMessage[128];
		memcpy(serverSignedMessage, decryptedServerSignature, 64);
		memcpy(serverSignedMessage + 64, responseBytes, 32);
		memcpy(serverSignedMessage + 96, clientXPublicKey, 32);
		unsigned long long expectedServerSignedLength = 0;
		assert(crypto_sign(expectedServerSignedMessage, &expectedServerSignedLength,
						   serverSignedMessage + 64, 64, receiverSecretKey) == 0);
		assert(expectedServerSignedLength == sizeof(expectedServerSignedMessage));
		assert(memcmp(decryptedServerSignature, expectedServerSignedMessage, 64) == 0);
		unsigned long long recoveredLength = 0;
		assert(crypto_sign_open(recoveredMessage, &recoveredLength, serverSignedMessage,
								sizeof(serverSignedMessage), receiverPublicKey) == 0);
		assert(recoveredLength == 64);
		assert(memcmp(recoveredMessage, serverSignedMessage + 64, 64) == 0);

		uint8_t clientMessage[64], clientSignedMessage[128];
		unsigned long long signedLength = 0;
		memcpy(clientMessage, clientXPublicKey, 32);
		memcpy(clientMessage + 32, responseBytes, 32);
		assert(crypto_sign(clientSignedMessage, &signedLength, clientMessage,
						   sizeof(clientMessage), clientEdSecretKey) == 0);
		assert(signedLength == sizeof(clientSignedMessage));
		advanceCounter(aesIV, 4);
		uint8_t encryptedClientSignature[64];
		cryptCTR(aesKey, aesIV, clientSignedMessage, encryptedClientSignature);
		uint8_t verifyRequest2[68] = {0, 0, 0, 0};
		memcpy(verifyRequest2 + 4, encryptedClientSignature, sizeof(encryptedClientSignature));
		NSData *verifyResponse2 = [session handlePairVerify:[NSData dataWithBytes:verifyRequest2
																			length:sizeof(verifyRequest2)]
													 error:&error];
		assert(verifyResponse2 && verifyResponse2.length == 0 && !error);
		puts("AirPlay legacy pair-setup and pair-verify self-test passed");
	}
	return 0;
}
