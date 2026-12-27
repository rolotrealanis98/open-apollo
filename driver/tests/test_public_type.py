"""The kext's public device type (CPcieDevice::GetCapabilities, kext
12.0.0 x86 0x464c) and the device type of models no serial names.

Checked against the disassembly:
  * the family jump table at 0x4d5c has 22 entries: families 20 and 21
    give 0, family 22 the x16D's 0x20 (the old 20-entry table put 0x20 on
    family 20);
  * QUAD and HEXA fall back on the FPGA_REV type
    (CUAD2Device::_deviceTypeFromFPGAVersion 0x14528) when the serial does
    not decide; HEXA serial 0x35 gives 0x21 (the kext's fall-through at
    0x4a30 / arm64e 0xcda8);
  * a v2 device the serial table cannot name gets 0x80 + its public type
    (Apollo 5, Twin 8, Twin X 0x19 ...), and serials 2024/2025 on the Twin X
    family are retyped as a Twin X.
The functions are compiled from ua_core.c as they are.
"""
import re
import csrc

PREFIX = r'''
#include <assert.h>
#include <errno.h>
typedef int s32;
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
typedef uint32_t u32;
typedef uint8_t u8;
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define dev_info(dev, ...) ((void)(dev))
struct pci_dev { int dev; };
struct ua_device { bool fw_v2; u32 ext_caps, fpga_rev, device_type,
		   public_type, subsystem_id, num_dsps; struct pci_dev *pdev; };
static u32 serial_type;
static u32 ua_serial_lookup(struct ua_device *ua, bool verbose)
{ (void)ua; (void)verbose; return serial_type; }
#define dev_warn dev_info
#define dev_err dev_info
static u32 mock_caps;
static u32 ua_read(struct ua_device *ua, u32 offset)
{
	(void)ua;
	assert(offset == UA_REG_EXT_CAPS);
	return mock_caps;
}
'''

MAIN = r'''
static struct pci_dev pd;

static u32 pub(u32 family, u32 st, u32 fpga)
{
	struct ua_device ua = { .fw_v2 = true, .ext_caps = family << 20,
				.fpga_rev = fpga, .pdev = &pd };
	serial_type = st;
	return ua_compute_public_type(&ua);
}

static u32 resolve(u32 family, u32 st, u32 fpga, u32 type)
{
	struct ua_device ua = { .fw_v2 = true, .ext_caps = family << 20,
				.fpga_rev = fpga, .pdev = &pd,
				.device_type = type };
	serial_type = st;
	ua.public_type = ua_compute_public_type(&ua);
	ua_resolve_public_model(&ua);
	return ua.device_type;
}

/* Native TB2 capture on MacBookPro11,3. Serial lookup returned zero. */
static void test_twin_mkii_duo(void)
{
	struct ua_device ua = { .pdev = &pd, .subsystem_id = 0x000d,
				.fpga_rev = 0x9c0c852b };

	serial_type = 0;
	mock_caps = 0x80e10211;
	assert(ua_detect_capabilities(&ua) == 0);
	assert(ua.fw_v2 && ua.num_dsps == 2);
	assert(ua.public_type == 0x12);
	assert(ua.device_type == UA_DEV_APOLLO_TWIN_MKII);

	/* The subsystem alone must not pin this model. */
	ua.device_type = 0;
	mock_caps = (5u << 20) | (2u << 8);
	assert(ua_detect_capabilities(&ua) == 0);
	assert(ua.device_type == UA_DEV_APOLLO_TWIN);

	mock_caps = UINT32_MAX;
	assert(ua_detect_capabilities(&ua) == -ENODEV);
}

int main(void)
{
	const u32 old = 0x90000000;	/* old-format FPGA_REV: no type byte */
	const u32 x4_fpga = 0x9f0ea929;	/* titan */

	assert(ua_type_from_fpga_rev(x4_fpga) == 0x1F);
	assert(ua_type_from_fpga_rev(old) == 9);

	test_twin_mkii_duo();

	/* plain families */
	assert(pub(1, 0, old) == 0x05);
	assert(pub(5, 0, old) == 0x08);
	assert(pub(10, 0, old) == 0x0F);
	assert(pub(11, 0, old) == 0x0E);
	assert(pub(14, 0, old) == 0x12);
	assert(pub(18, 0, old) == 0x18);
	assert(pub(20, 0, old) == 0);	/* was 0x20 */
	assert(pub(21, 0, old) == 0);
	assert(pub(22, 0, old) == 0x20);	/* x16D family */
	assert(pub(23, 0, old) == 0);
	assert(pub(0, 0, old) == 0);
	assert(pub(0x3f, 0, old) == UA_PUBTYPE_NONE);

	/* QUAD: serial, then the FPGA type */
	assert(pub(16, UA_DEV_APOLLO_X4, x4_fpga) == 0x1A);
	assert(pub(16, 0, x4_fpga) == 0x1A);
	assert(pub(16, 0, 0xb60ea929) == 0x26);
	assert(pub(16, 0, 0xbf0ea929) == 0x28);
	assert(pub(16, 0, old) == UA_PUBTYPE_NONE);

	/* HEXA */
	assert(pub(17, UA_DEV_APOLLO_X8P, old) == 0x16);
	assert(pub(17, UA_DEV_APOLLO_X16D, old) == 0x21);	/* fall-through */
	assert(pub(17, UA_DEV_APOLLO_X16_GEN2, old) == 0x24);
	assert(pub(17, 0, 0xb50ea929) == 0x20);		/* FPGA says x16D */
	assert(pub(17, UA_DEV_APOLLO_X4_GEN2, 0xb50ea929) == 0x20);
	assert(pub(17, 0, old) == 0x16);

	/* Conrad family and Twin X family */
	assert(pub(15, UA_DEV_SERIAL_2016, old) == 0x13);
	assert(pub(15, UA_DEV_SERIAL_2032, old) == 0x1C);
	assert(pub(15, UA_DEV_SERIAL_2110, old) == 0x27);
	assert(pub(19, UA_DEV_APOLLO_SOLO, old) == 0x19);
	assert(pub(19, UA_DEV_APOLLO_TWIN_X_GEN2, old) == 0x25);

	/* v1 */
	{
		struct ua_device ua = { .fw_v2 = false, .pdev = &pd };
		assert(ua_compute_public_type(&ua) == 0);
	}

	/* device types from the public type */
	assert(resolve(5, 0, old, 0) == UA_DEV_APOLLO_TWIN);
	assert(resolve(10, 0, old, 0) == UA_DEV_APOLLO_TWIN_B);
	assert(resolve(1, 0, old, 0) == UA_DEV_APOLLO_THUNDERBOLT);
	assert(resolve(4, 0, old, 0) == UA_DEV_APOLLO_16);
	assert(resolve(6, 0, old, 0) == UA_DEV_REALTIME_RACK);
	assert(resolve(8, 0, old, 0) == UA_DEV_APOLLO_8);
	assert(resolve(9, 0, old, 0) == UA_DEV_APOLLO_16_MKII);
	assert(resolve(14, 0, old, 0) == UA_DEV_APOLLO_TWIN_MKII);
	assert(resolve(19, 0, old, 0) == UA_DEV_APOLLO_TWIN_X);
	assert(resolve(11, 0, old, 0) == UA_DEV_APOLLO_8P_PUBLIC);
	/* pinned / serial-named types stay */
	assert(resolve(11, 0, old, UA_DEV_APOLLO_8P) == UA_DEV_APOLLO_8P);
	assert(resolve(16, UA_DEV_APOLLO_X4, x4_fpga, UA_DEV_APOLLO_X4) ==
	       UA_DEV_APOLLO_X4);
	assert(resolve(15, UA_DEV_SERIAL_2032, old, UA_DEV_APOLLO_SOLO) ==
	       UA_DEV_APOLLO_SOLO);
	/* serial 2024/2025 on the Twin X family */
	assert(resolve(19, UA_DEV_APOLLO_SOLO, old, UA_DEV_APOLLO_SOLO) ==
	       UA_DEV_APOLLO_TWIN_X);
	assert(resolve(19, UA_DEV_ARROW, old, UA_DEV_ARROW) ==
	       UA_DEV_APOLLO_TWIN_X);
	/* Conrad family: 2016 = Arrow, 2032/2110 = Solo; a pinned Solo stays
	 * unless the public type says Arrow */
	assert(resolve(15, UA_DEV_SERIAL_2016, old, UA_DEV_SERIAL_2016) ==
	       UA_DEV_ARROW_PUBLIC);
	assert(resolve(15, UA_DEV_SERIAL_2032, old, UA_DEV_SERIAL_2032) ==
	       UA_DEV_APOLLO_SOLO_PUBLIC);
	assert(resolve(15, UA_DEV_SERIAL_2110, old, UA_DEV_SERIAL_2110) ==
	       UA_DEV_APOLLO_SOLO_PUBLIC_B);
	assert(resolve(15, UA_DEV_SERIAL_2016, old, UA_DEV_APOLLO_SOLO) ==
	       UA_DEV_ARROW_PUBLIC);
	assert(resolve(15, UA_DEV_SERIAL_2110, old, UA_DEV_APOLLO_SOLO) ==
	       UA_DEV_APOLLO_SOLO);
	/* the same serial types on the HEXA family are not retyped */
	assert(resolve(17, UA_DEV_SERIAL_2016, old, UA_DEV_SERIAL_2016) ==
	       UA_DEV_SERIAL_2016);
	/* no public type: unchanged */
	assert(resolve(16, 0, old, 0) == 0);		/* QUAD, -1 */
	assert(resolve(20, 0, old, 0) == 0);
	assert(resolve(0x3f, 0, old, 0) == 0);
	/* every such type takes the unresolved paths (>= 64) */
	assert(UA_DEV_PUBLIC(0x05) >= 64 && UA_DEV_PUBLIC(0x29) <= 0xff);
	return 0;
}
'''


def defines():
    hdr = csrc.source('ua_apollo.h')
    return '\n'.join(re.findall(
        r'^#define (?:UA_DEV_\w+(?:\(pt\))?|UA_PUBLIC_DEVTYPE_BASE|'
        r'UA_SUBSYS_\w+|UA_MAX_DSPS|UA_REG_EXT_CAPS|UA_PUBTYPE_NONE)\s.*$', hdr, re.M)) + '\n'


def test_public_type_and_resolution():
    core = csrc.source('ua_core.c')
    code = '\n'.join(csrc.extract(core, sig) for sig in (
        'static u32 ua_type_from_fpga_rev(',
        'static u32 ua_compute_public_type(',
        'static void ua_resolve_public_model(',
        'static void ua_read_serial_type(',
        'static int ua_detect_capabilities('))
    csrc.build_and_run(defines() + PREFIX + code + MAIN)


def test_resolution_runs_after_the_public_type():
    core = csrc.source('ua_core.c')
    detect = csrc.extract(core, 'static int ua_detect_capabilities(')
    tail = detect[detect.index('ua->public_type = ua_compute_public_type'):]
    assert 'ua_resolve_public_model(ua);' in tail
