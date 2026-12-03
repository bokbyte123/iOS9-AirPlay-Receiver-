#ifndef AIRPLAY_MIRROR_PROTOCOL_H
#define AIRPLAY_MIRROR_PROTOCOL_H

#include <stdint.h>

static inline uint32_t AirPlayMirrorReadUInt32BE(const uint8_t *bytes) {
	return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
		((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
}

static inline uint32_t AirPlayMirrorReadUInt32LE(const uint8_t *bytes) {
	return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) |
		((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static inline uint64_t AirPlayMirrorReadUInt64BE(const uint8_t *bytes) {
	return ((uint64_t)AirPlayMirrorReadUInt32BE(bytes) << 32) |
		AirPlayMirrorReadUInt32BE(bytes + 4);
}

#endif
