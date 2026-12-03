#include "src/AirPlayMirrorProtocol.h"

int main(void) {
	const uint8_t packetHeader[] = {
		0x04, 0x00, 0x00, 0x00,
		0x80, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x01
	};
	const uint8_t avccLength[] = {0x00, 0x00, 0x00, 0x04};
	if (AirPlayMirrorReadUInt32LE(packetHeader) != 4 ||
		AirPlayMirrorReadUInt64BE(packetHeader + 4) != 0x8000000000000001ULL ||
		AirPlayMirrorReadUInt32BE(avccLength) != 4) {
		return 1;
	}
	return 0;
}
