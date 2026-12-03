#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../lib/crypto/tweetnacl.h"

void randombytes(unsigned char *output, unsigned long long length) {
	arc4random_buf(output, (size_t)length);
}

int main(void) {
	unsigned char publicKey[32];
	unsigned char secretKey[64];
	unsigned char signedMessage[128];
	unsigned char recoveredMessage[128];
	unsigned char aliceSecret[32], alicePublic[32];
	unsigned char bobSecret[32], bobPublic[32];
	unsigned char sharedAlice[32], sharedBob[32];
	unsigned long long signedLength = 0;
	unsigned long long recoveredLength = 0;
	const unsigned char message[] = "AirReceiver9 identity self-test";

	assert(crypto_sign_keypair(publicKey, secretKey) == 0);
	assert(memcmp(publicKey, secretKey + 32, sizeof(publicKey)) == 0);
	assert(crypto_sign(signedMessage, &signedLength, message, sizeof(message) - 1, secretKey) == 0);
	assert(crypto_sign_open(recoveredMessage, &recoveredLength, signedMessage, signedLength, publicKey) == 0);
	assert(recoveredLength == sizeof(message) - 1);
	assert(memcmp(recoveredMessage, message, recoveredLength) == 0);

	signedMessage[0] ^= 1;
	assert(crypto_sign_open(recoveredMessage, &recoveredLength, signedMessage, signedLength, publicKey) != 0);

	randombytes(aliceSecret, sizeof(aliceSecret));
	randombytes(bobSecret, sizeof(bobSecret));
	assert(crypto_scalarmult_base(alicePublic, aliceSecret) == 0);
	assert(crypto_scalarmult_base(bobPublic, bobSecret) == 0);
	assert(crypto_scalarmult(sharedAlice, aliceSecret, bobPublic) == 0);
	assert(crypto_scalarmult(sharedBob, bobSecret, alicePublic) == 0);
	assert(memcmp(sharedAlice, sharedBob, sizeof(sharedAlice)) == 0);

	puts("TweetNaCl Ed25519 and X25519 self-test passed");
	return 0;
}
