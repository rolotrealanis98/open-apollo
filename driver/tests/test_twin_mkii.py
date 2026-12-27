# SPDX-License-Identifier: GPL-2.0-only
"""48 kHz Twin MkII routing with the native TB2 DUO descriptors."""
import re

import csrc


PREFIX = r'''
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define BIT(n) (1u << (n))
#define scnprintf snprintf
'''

DEVICE = r'''
struct ua_device {
	struct {
		const struct ua_model_desc *model;
		struct ua_io_desc io_desc[UA_DIRS];
	} audio;
};
'''

MAIN = r'''
int main(void)
{
	struct ua_device ua = {};
	struct ua_chan_map map;
	char note[UA_MAX_CHANNELS * 5 + 1];
	unsigned int mode;
	struct ua_io_desc *in = &ua.audio.io_desc[UA_DIR_REC];
	struct ua_io_desc *out = &ua.audio.io_desc[UA_DIR_PLAY];
	const u8 rec_slots[] = { 0, 1, 26, 27, 18, 19, 20, 21, 16, 17, 28, 29, 30, 31, 32, 33 };
	const u8 play_slots[] = { 0, 1, 30, 31, 20, 21, 22, 23, 28, 29 };

	ua.audio.model = ua_model_lookup(UA_DEV_APOLLO_TWIN_MKII, NULL);
	assert(ua.audio.model && !strcmp(ua.audio.model->name, "Apollo Twin MkII"));
	assert(ua.audio.model->preamps == 2);
	/* Before DSP startup, firmware 0x090f8d84 on MacBookPro11,3. */
	*in = (struct ua_io_desc) { .valid = true, .count = 34, .ids = {
		0x0001, 0x0002, 0x0103, 0x0104, 0x0305, 0x0306, 0x0307, 0x0308,
		0x0401, 0x0402, 0x0403, 0x0404, 0x0405, 0x0406, 0x0407, 0x0408,
		0x0501, 0x0502, 0x0701, 0x0702, 0x0703, 0x0704, 0x0705, 0x0706,
		0x0707, 0x0708, 0x0901, 0x0902, 0x0201, 0x0202, 0x0203, 0x0204,
		0x0b01, 0x0b02,
	} };
	*out = (struct ua_io_desc) { .valid = true, .count = 46, .ids = {
		0x0901, 0x0902, 0x0301, 0x0302, 0x0303, 0x0304, 0x0305, 0x0306,
		0x0307, 0x0308, 0x0401, 0x0402, 0x0403, 0x0404, 0x0405, 0x0406,
		0x0407, 0x0408, 0x0501, 0x0502, 0x0701, 0x0702, 0x0703, 0x0704,
		0x0705, 0x0706, 0x0707, 0x0708, 0x0a01, 0x0a02, 0x0a03, 0x0a04,
		0x0a05, 0x0a06, 0x0a07, 0x0a08, 0x0c01, 0x0c02, 0x0c03, 0x0c04,
		0x0c05, 0x0c06, 0x0c07, 0x0c08, 0x0c09, 0x0c0a,
	} };

	for (mode = 0; mode < UA_DIG_MODES; mode++) {
		ua_chan_map_build(&ua, UA_DIR_REC, 48000, mode, &map, note, sizeof(note));
		assert(map.channels == (mode == UA_DIG_ADAT ? 22 : 16));
		assert(map.ch_id[0] == 1 && map.slot[0] == 0);
		assert(map.ch_id[1] == 2 && map.slot[1] == 1);
		assert(map.slot[2] == 26 && map.slot[3] == 27);
		if (mode == UA_DIG_SPDIF)
			assert(!memcmp(map.slot, rec_slots, sizeof(rec_slots)));

		ua_chan_map_build(&ua, UA_DIR_PLAY, 48000, mode, &map, note, sizeof(note));
		assert(map.channels == 10);
		assert(map.ch_id[0] == 0x0901 && map.slot[0] == 0);
		assert(map.ch_id[1] == 0x0902 && map.slot[1] == 1);
		assert(!memcmp(map.slot, play_slots, sizeof(play_slots)));
		assert(!note[0]);
	}
	/* A missing monitor must not be sent to a headphone output. */
	out->ids[0] = 0x0c0b;
	ua_chan_map_build(&ua, UA_DIR_PLAY, 48000, UA_DIG_SPDIF, &map, note, sizeof(note));
	assert(map.slot[0] == UA_CHAN_NO_SLOT && map.slot[1] == 1);
	return 0;
}
'''


def test_twin_mkii_stereo_map():
    hdr = csrc.source('ua_apollo.h')
    audio = csrc.source('ua_audio.c')
    defines = re.findall(
        r'^#define UA_(?:MAX_CHANNELS|IO_DESC_HDR_WORDS|RATE_192000|'
        r'DEV_APOLLO_TWIN_MKII|CHAN_TYPE_ADAT)\s.*$', hdr + audio, re.M)
    types = csrc.between(hdr, '#define UA_RATE_BAND_LOMID', '/*\n * Period-tracking')
    functions = [csrc.extract(audio, sig) for sig in (
        'const struct ua_model_desc *ua_model_lookup(',
        'static int ua_io_desc_find(',
        'static unsigned int ua_rate_band(',
        'static bool ua_route_hidden_at_rate(',
        'static void ua_chan_map_build(')]
    csrc.build_and_run('\n'.join([PREFIX, *defines, types, DEVICE,
                                  csrc.source('ua_models_gen.h'), *functions, MAIN]))
