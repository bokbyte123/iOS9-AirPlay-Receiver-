#include "../lib/fairplay.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

int main(void) {
	fairplay_t *session = fairplay_init();
	if (!session) {
		fprintf(stderr, "FairPlay session allocation failed\n");
		return 1;
	}

	unsigned char setup[16] = {0};
	memcpy(setup, "FPLY", 4);
	setup[4] = 3;
	unsigned char setupResponse[142] = {0};
	for (unsigned int mode = 0; mode < 4; mode++) {
		setup[14] = (unsigned char)mode;
		if (fairplay_setup(session, setup, setupResponse) != 0 ||
			memcmp(setupResponse, "FPLY\x03\x01\x02\x00\x00\x00\x00\x82\x02", 13) != 0 ||
			setupResponse[13] != mode) {
			fprintf(stderr, "FairPlay v3 setup mode %u failed\n", mode);
			fairplay_destroy(session);
			return 1;
		}
	}

	unsigned char handshake[164] = {0};
	memcpy(handshake, "FPLY", 4);
	handshake[4] = 3;
	handshake[12] = 2;
	for (unsigned int index = 144; index < sizeof(handshake); index++) {
		handshake[index] = (unsigned char)index;
	}
	unsigned char handshakeResponse[32] = {0};
	static const unsigned char expectedHeader[12] = {
		0x46, 0x50, 0x4c, 0x59, 0x03, 0x01, 0x04, 0x00, 0x00, 0x00, 0x00, 0x14
	};
	if (fairplay_handshake(session, handshake, handshakeResponse) != 0 ||
		memcmp(handshakeResponse, expectedHeader, sizeof(expectedHeader)) != 0 ||
		memcmp(handshakeResponse + 12, handshake + 144, 20) != 0) {
		fprintf(stderr, "FairPlay v3 handshake response mismatch\n");
		fairplay_destroy(session);
		return 1;
	}

	setup[4] = 2;
	if (fairplay_setup(session, setup, setupResponse) == 0) {
		fprintf(stderr, "Unsupported FairPlay v2 setup was accepted\n");
		fairplay_destroy(session);
		return 1;
	}

	fairplay_destroy(session);
	puts("AirPlay FairPlay v3 setup/handshake self-test passed");
	return 0;
}
