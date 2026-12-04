#include "../src/AirPlayH264SPSParser.h"

#include <assert.h>
#include <stdio.h>

int main(void) {
	/* Baseline profile, level 3.1, 1280x720. */
	static const uint8_t sps[] = {
		0x67, 0x42, 0x00, 0x1f, 0xf4, 0x02, 0x80, 0x2d, 0xc8
	};
	size_t width = 0, height = 0;
	uint8_t profile = 0, level = 0;
	assert(AirPlayH264SPSParse(sps, sizeof(sps), &width, &height, &profile, &level));
	assert(width == 1280 && height == 720);
	assert(profile == 66 && level == 31);
	static const uint8_t high_sps[] = {
		0x67, 0x64, 0x00, 0x29, 0xac, 0xe8, 0x05, 0x00, 0x5b, 0x90
	};
	assert(AirPlayH264SPSParse(high_sps, sizeof(high_sps), &width, &height, &profile, &level));
	assert(width == 1280 && height == 720);
	assert(profile == 100 && level == 41);
	assert(!AirPlayH264SPSParse(sps, sizeof(sps) - 1, &width, &height, &profile, &level));
	assert(!AirPlayH264SPSParse(NULL, 0, &width, &height, &profile, &level));
	puts("H.264 SPS parser self-test passed");
	return 0;
}