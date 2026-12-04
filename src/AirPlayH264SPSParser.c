#include "AirPlayH264SPSParser.h"

#include <stdlib.h>
#include <string.h>

typedef struct {
	const uint8_t *bytes;
	size_t bit_count;
	size_t offset;
} AirPlayH264BitReader;

static bool AirPlayH264ReadBits(AirPlayH264BitReader *reader, unsigned int count,
								uint32_t *value) {
	if (count > 32 || reader->offset > reader->bit_count ||
		count > reader->bit_count - reader->offset) {
		return false;
	}
	uint32_t result = 0;
	for (unsigned int index = 0; index < count; index++) {
		size_t bit_offset = reader->offset++;
		result = (result << 1) |
			((reader->bytes[bit_offset / 8] >> (7 - bit_offset % 8)) & 1);
	}
	*value = result;
	return true;
}

static bool AirPlayH264ReadUE(AirPlayH264BitReader *reader, uint32_t *value) {
	unsigned int leading_zero_bits = 0;
	uint32_t bit = 0;
	while (leading_zero_bits < 32) {
		if (!AirPlayH264ReadBits(reader, 1, &bit)) return false;
		if (bit) break;
		leading_zero_bits++;
	}
	if (leading_zero_bits == 32) return false;
	uint32_t suffix = 0;
	if (leading_zero_bits && !AirPlayH264ReadBits(reader, leading_zero_bits, &suffix)) {
		return false;
	}
	*value = ((1U << leading_zero_bits) - 1U) + suffix;
	return true;
}

static bool AirPlayH264ReadSE(AirPlayH264BitReader *reader, int32_t *value) {
	uint32_t code = 0;
	if (!AirPlayH264ReadUE(reader, &code)) return false;
	*value = (code & 1) ? (int32_t)((code + 1) / 2) : -(int32_t)(code / 2);
	return true;
}

static bool AirPlayH264SkipScalingList(AirPlayH264BitReader *reader, unsigned int size) {
	int32_t last_scale = 8;
	int32_t next_scale = 8;
	for (unsigned int index = 0; index < size; index++) {
		if (next_scale != 0) {
			int32_t delta_scale = 0;
			if (!AirPlayH264ReadSE(reader, &delta_scale)) return false;
			next_scale = (last_scale + delta_scale + 256) % 256;
		}
		last_scale = next_scale == 0 ? last_scale : next_scale;
	}
	return true;
}

bool AirPlayH264SPSParse(const uint8_t *nal, size_t length, size_t *width,
						size_t *height, uint8_t *profile, uint8_t *level) {
	if (!nal || length < 4 || !width || !height || !profile || !level ||
		(nal[0] & 0x1f) != 7 || (nal[0] & 0x80) != 0) {
		return false;
	}
	*profile = nal[1];
	*level = nal[3];
	uint8_t *rbsp = malloc(length - 1);
	if (!rbsp) return false;
	size_t rbsp_length = 0;
	unsigned int zero_count = 0;
	for (size_t index = 1; index < length; index++) {
		uint8_t byte = nal[index];
		if (zero_count >= 2 && byte == 3) {
			zero_count = 2;
			continue;
		}
		rbsp[rbsp_length++] = byte;
		zero_count = byte == 0 ? zero_count + 1 : 0;
	}

	AirPlayH264BitReader reader = { rbsp, rbsp_length * 8, 0 };
	uint32_t ignored = 0;
	uint32_t chroma_format = 1;
	bool separate_colour_plane = false;
	bool valid = AirPlayH264ReadBits(&reader, 8, &ignored) &&
		AirPlayH264ReadBits(&reader, 8, &ignored) &&
		AirPlayH264ReadBits(&reader, 8, &ignored) &&
		AirPlayH264ReadUE(&reader, &ignored);
	if (!valid) goto done;

	switch (*profile) {
		case 100: case 110: case 122: case 244: case 44: case 83: case 86:
		case 118: case 128: case 138: case 139: case 134: case 135:
			valid = AirPlayH264ReadUE(&reader, &chroma_format) && chroma_format <= 3;
			if (!valid) goto done;
			if (chroma_format == 3) {
				valid = AirPlayH264ReadBits(&reader, 1, &ignored);
				if (!valid) goto done;
				separate_colour_plane = ignored != 0;
			}
			valid = AirPlayH264ReadUE(&reader, &ignored) &&
				AirPlayH264ReadUE(&reader, &ignored) &&
				AirPlayH264ReadBits(&reader, 1, &ignored) &&
				AirPlayH264ReadBits(&reader, 1, &ignored);
			if (!valid) goto done;
			if (ignored) {
				unsigned int list_count = chroma_format == 3 ? 12 : 8;
				for (unsigned int index = 0; index < list_count; index++) {
					uint32_t present = 0;
					if (!AirPlayH264ReadBits(&reader, 1, &present) ||
						(present && !AirPlayH264SkipScalingList(&reader, index < 6 ? 16 : 64))) {
						valid = false;
						goto done;
					}
				}
			}
			break;
	}

	uint32_t pic_order_count_type = 0;
	valid = AirPlayH264ReadUE(&reader, &ignored) &&
		AirPlayH264ReadUE(&reader, &pic_order_count_type);
	if (!valid) goto done;
	if (pic_order_count_type == 0) {
		valid = AirPlayH264ReadUE(&reader, &ignored);
	} else if (pic_order_count_type == 1) {
		int32_t signed_value = 0;
		uint32_t cycle_count = 0;
		valid = AirPlayH264ReadBits(&reader, 1, &ignored) &&
			AirPlayH264ReadSE(&reader, &signed_value) &&
			AirPlayH264ReadSE(&reader, &signed_value) &&
			AirPlayH264ReadUE(&reader, &cycle_count) && cycle_count <= 255;
		for (uint32_t index = 0; valid && index < cycle_count; index++) {
			valid = AirPlayH264ReadSE(&reader, &signed_value);
		}
	} else if (pic_order_count_type > 2) {
		valid = false;
	}
	if (!valid) goto done;

	uint32_t width_mbs_minus1 = 0;
	uint32_t height_map_units_minus1 = 0;
	uint32_t frame_mbs_only = 0;
	uint32_t cropping = 0;
	valid = AirPlayH264ReadUE(&reader, &ignored) &&
		AirPlayH264ReadBits(&reader, 1, &ignored) &&
		AirPlayH264ReadUE(&reader, &width_mbs_minus1) &&
		AirPlayH264ReadUE(&reader, &height_map_units_minus1) &&
		AirPlayH264ReadBits(&reader, 1, &frame_mbs_only);
	if (!valid) goto done;
	if (!frame_mbs_only && !AirPlayH264ReadBits(&reader, 1, &ignored)) {
		valid = false;
		goto done;
	}
	valid = AirPlayH264ReadBits(&reader, 1, &ignored) &&
		AirPlayH264ReadBits(&reader, 1, &cropping);
	if (!valid) goto done;

	uint32_t crop_left = 0, crop_right = 0, crop_top = 0, crop_bottom = 0;
	if (cropping) {
		valid = AirPlayH264ReadUE(&reader, &crop_left) &&
			AirPlayH264ReadUE(&reader, &crop_right) &&
			AirPlayH264ReadUE(&reader, &crop_top) &&
			AirPlayH264ReadUE(&reader, &crop_bottom);
		if (!valid) goto done;
	}

	uint32_t chroma_array_type = separate_colour_plane ? 0 : chroma_format;
	uint32_t crop_unit_x = chroma_array_type == 0 || chroma_array_type == 3 ? 1 : 2;
	uint32_t crop_unit_y = (chroma_array_type == 0 ? 2 : (chroma_array_type == 1 ? 2 : 1)) *
		(2 - frame_mbs_only);
	uint64_t coded_width = ((uint64_t)width_mbs_minus1 + 1) * 16;
	uint64_t coded_height = (2 - frame_mbs_only) * ((uint64_t)height_map_units_minus1 + 1) * 16;
	uint64_t horizontal_crop = ((uint64_t)crop_left + crop_right) * crop_unit_x;
	uint64_t vertical_crop = ((uint64_t)crop_top + crop_bottom) * crop_unit_y;
	if (coded_width <= horizontal_crop || coded_height <= vertical_crop ||
		coded_width - horizontal_crop > SIZE_MAX || coded_height - vertical_crop > SIZE_MAX) {
		valid = false;
		goto done;
	}
	*width = (size_t)(coded_width - horizontal_crop);
	*height = (size_t)(coded_height - vertical_crop);

done:
	free(rbsp);
	return valid;
}