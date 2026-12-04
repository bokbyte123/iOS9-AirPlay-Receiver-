#ifndef AIRPLAY_H264_SPS_PARSER_H
#define AIRPLAY_H264_SPS_PARSER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool AirPlayH264SPSParse(const uint8_t *nal, size_t length, size_t *width,
						size_t *height, uint8_t *profile, uint8_t *level);

#endif