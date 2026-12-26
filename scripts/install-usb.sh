#!/bin/bash
# install-usb.sh — Installer for Apollo Solo/Twin USB on Linux
#
# Handles: dependency install, firmware check, kernel module build,
# DSP init, PipeWire config, audio test.
#
# Usage:
#   sudo bash scripts/install-usb.sh
#
# Requires: Apollo USB plugged in, USB 3.0 port

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FW_DIR="/lib/firmware/universal-audio"
REPORT_FILE="/tmp/open-apollo-usb-install-report.json"
TELEMETRY_URL="https://open-apollo-api.rolotrealanis.workers.dev/reports"
VERSION="0.1.0"
SOURCE="${OPEN_APOLLO_SOURCE:-user}"

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()   { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()     { echo -e "${GREEN}[ OK ]${NC}  $*"; }
warn()   { echo -e "${YELLOW}[WARN]${NC}  $*"; }
fail()   { echo -e "${RED}[FAIL]${NC}  $*"; }
header() { echo -e "\n${BOLD}── $* ──${NC}"; }

prompt() {
    local varname="$1"; shift
    if [ -t 0 ] && [ -e /dev/tty ]; then
        read -rp "$*" "$varname" < /dev/tty
    else
        eval "$varname=''"
    fi
}

die() { fail "$*"; exit 1; }

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(eval echo "~$REAL_USER")
REAL_UID=$(id -u "$REAL_USER" 2>/dev/null || echo 1000)
SND_USB_BUILD="$REAL_HOME/.cache/open-apollo-snd-usb-build"

run_sudo() {
    if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

# Detect if kernel was built with Clang (CachyOS, some Arch kernels)
# Use /proc/version as ground truth — it reports the actual compiler the
# running kernel was built with. .config and Makefile can have stale or
# misleading clang references even on gcc-built kernels.
KERN_CC="gcc"
if grep -q "clang version" /proc/version 2>/dev/null; then
    KERN_CC="clang"
fi

# ================================================================
# Step 1: System detection
# ================================================================
header "Detecting System"

KERNEL=$(uname -r)
ARCH=$(uname -m)
DISTRO_ID="unknown"
PKG_MGR=""

if [ -f /etc/os-release ]; then
    DISTRO=$(. /etc/os-release && echo "${PRETTY_NAME:-$ID}")
    DISTRO_ID=$(. /etc/os-release && echo "${ID:-unknown}")
fi

case "$DISTRO_ID" in
    fedora|rhel|centos) PKG_MGR="dnf" ;;
    ubuntu|debian|pop|linuxmint) PKG_MGR="apt" ;;
    arch|manjaro|endeavouros|cachyos) PKG_MGR="pacman" ;;
    opensuse*|sles) PKG_MGR="zypper" ;;
esac

ok "Distro: ${DISTRO:-unknown}"
info "Kernel: $KERNEL | Arch: $ARCH"

# Snapshot pre-existing install state before we change anything.  The
# fail-closed exit paths use these to produce state-honest messages —
# e.g. if the user is re-running the installer with a prior working
# install already in place, the "udev hooks not installed" warning would
# be wrong and misleading.
PREEXISTING_KO=0
PREEXISTING_UDEV=0
PREEXISTING_HELPERS=0
[ -f "/lib/modules/$KERNEL/updates/snd-usb-audio.ko" ] && PREEXISTING_KO=1
[ -f "/etc/udev/rules.d/99-apollo-usb.rules" ] && PREEXISTING_UDEV=1
[ -d "/usr/local/lib/ua-usb" ] && [ -x "/usr/local/bin/ua-usb-init" ] \
    && [ -x "/usr/local/bin/ua-usb-dsp-init" ] && PREEXISTING_HELPERS=1

# ================================================================
# Step 2: Check for Apollo USB device
# ================================================================
header "Checking for Apollo USB"

# USB PIDs (vendor 2b5a):
#   loader (pre-firmware): 0001 Twin, 000c Solo, 000e Twin X (0004 Satellite loader)
#   live (post-firmware):  0002 Twin, 000d Solo, 000f Twin X
#   recorded, not handled: 0003 Twin "updating" state; 0005 Satellite USB QUAD and
#   0006 Satellite USB OCTO (DSP accelerators, no audio interface)
# Check for loader PID (pre-firmware) or live PID (post-firmware)
LOADER_DEV=$(lsusb 2>/dev/null | grep -i "2b5a:000c\|2b5a:0001\|2b5a:000e" || true)
LIVE_DEV=$(lsusb 2>/dev/null | grep -i "2b5a:000d\|2b5a:0002\|2b5a:000f" || true)

if [ -n "$LIVE_DEV" ]; then
    ok "Apollo USB detected (firmware loaded): $LIVE_DEV"
    NEEDS_FW_LOAD=0
elif [ -n "$LOADER_DEV" ]; then
    ok "Apollo USB detected (needs firmware): $LOADER_DEV"
    NEEDS_FW_LOAD=1
else
    fail "No Apollo USB device found"
    info "Make sure the Apollo is plugged in via USB 3.0"
    info "Supported: Apollo Solo USB, Twin USB, Twin X USB"
    exit 1
fi

# ================================================================
# Step 3: Install dependencies
# ================================================================
header "Dependencies"

# Everything the rest of the installer needs, in one place so the same
# check runs before AND after the package manager.  The install commands
# below deliberately ignore the package manager's exit status (a partial
# failure must not abort a run that can still succeed), so a re-check is
# the only thing that catches a package that did not actually land.
missing_deps() {
    local missing=()
    command -v python3 &>/dev/null || missing+=(python3)
    python3 -c "import usb.core" 2>/dev/null || missing+=(pyusb)
    # Kernel headers (needed for snd-usb-audio build)
    [ -d "/lib/modules/$KERNEL/build" ] || missing+=(kernel-headers)
    # Build tools — clang if kernel was built with it, else gcc
    if [ "$KERN_CC" = "clang" ]; then
        command -v clang &>/dev/null || missing+=(clang)
    else
        command -v gcc &>/dev/null || missing+=(gcc)
    fi
    command -v make &>/dev/null || missing+=(make)
    command -v wget &>/dev/null || missing+=(wget)
    echo "${missing[@]}"
}

DEPS_NEEDED=($(missing_deps))

if [ ${#DEPS_NEEDED[@]} -eq 0 ]; then
    ok "All dependencies present"
else
    info "Installing: ${DEPS_NEEDED[*]}"

    case "$PKG_MGR" in
        apt)
            run_sudo apt-get update -qq
            run_sudo apt-get install -y -qq python3 python3-pip \
                linux-headers-"$KERNEL" build-essential wget 2>/dev/null
            ;;
        dnf)
            run_sudo dnf install -y python3 python3-pip \
                kernel-devel gcc make wget 2>/dev/null
            ;;
        pacman)
            # CachyOS uses linux-cachyos-headers; detect installed kernel package
            KERN_HDR_PKG="linux-headers"
            if pacman -Q linux-cachyos &>/dev/null; then
                KERN_HDR_PKG="linux-cachyos-headers"
            fi
            PKGS=(python python-pip "$KERN_HDR_PKG" make wget)
            if [ "$KERN_CC" = "clang" ]; then
                PKGS+=(clang llvm lld)
            else
                PKGS+=(gcc)
            fi
            run_sudo pacman -S --noconfirm "${PKGS[@]}" 2>/dev/null
            ;;
    esac

    # Install pyusb
    if ! python3 -c "import usb.core" 2>/dev/null; then
        pip3 install --break-system-packages pyusb 2>/dev/null || \
            pip3 install pyusb 2>/dev/null || \
            run_sudo pip3 install --break-system-packages pyusb 2>/dev/null
    fi

    # Re-check the full list, not just pyusb.  Before this, a package the
    # manager failed to install (wget, say) was still reported as
    # "Dependencies installed" and only surfaced 30 lines later as
    # "kernel source not available on kernel.org" — the wrong error.
    STILL_MISSING=($(missing_deps))
    if [ ${#STILL_MISSING[@]} -eq 0 ]; then
        ok "Dependencies installed"
    else
        fail "Still missing after install: ${STILL_MISSING[*]}"
        if [[ " ${STILL_MISSING[*]} " == *" pyusb "* ]]; then
            info "pyusb: pip3 install pyusb (or your distro's python3-usb / python-pyusb package)"
        fi
        info "Install the rest with your package manager, then re-run the installer."
        info "Install will NOT touch the audio stack — your current driver is untouched."
        exit 1
    fi
fi

# ================================================================
# Step 4: Firmware check
# ================================================================
header "Firmware"

# Detect which firmware file we need
if echo "$LOADER_DEV$LIVE_DEV" | grep -qi "000c\|000d"; then
    FW_FILE="ApolloSolo.bin"
elif echo "$LOADER_DEV$LIVE_DEV" | grep -qi "0001\|0002"; then
    FW_FILE="ApolloTwin.bin"
elif echo "$LOADER_DEV$LIVE_DEV" | grep -qi "000e\|000f"; then
    FW_FILE="ApolloTwinX.bin"
else
    FW_FILE="ApolloSolo.bin"
fi

# open-apollo ships no Universal Audio files: the USB boot images and the DSP
# modules come from the user's own UAD install.
EXTRACT_SHOWN=0
how_to_extract() {
    [ "$EXTRACT_SHOWN" = "1" ] && return 0
    EXTRACT_SHOWN=1
    echo ""
    info "open-apollo ships no Universal Audio files. They come from your own UAD"
    info "install (a Windows partition, a Wine prefix or a Windows VM's disk):"
    echo ""
    echo "  Option A: the setup wizard"
    echo "    open-apollo-setup"
    echo ""
    echo "  Option B: oa-assets"
    echo "    sudo oa-assets firmware --from <the folder holding Windows' C:\\ or a Wine prefix> \\"
    echo "        --out $FW_DIR"
    echo "    (build it with: cargo build --release --manifest-path console-rs/Cargo.toml -p oa-assets)"
    echo ""
    info "Either one extracts ApolloSolo.bin, ApolloTwin.bin, ApolloTwinX.bin and the"
    info "DSP modules ($FW_DIR/dsp/*.bill), then re-run this installer."
    echo ""
}

if [ "$NEEDS_FW_LOAD" -eq 0 ]; then
    ok "Device already has firmware loaded — skipping firmware check"
elif [ -f "$FW_DIR/$FW_FILE" ]; then
    ok "Firmware found: $FW_DIR/$FW_FILE"
else
    warn "Firmware not found: $FW_DIR/$FW_FILE"
    info "The Apollo USB needs this boot image uploaded on every power-on."
    how_to_extract
    FWPATH=""
    prompt FWPATH "Or enter the path of a $FW_FILE you already have (Enter to skip): "
    if [ -n "${FWPATH:-}" ] && [ -f "${FWPATH:-}" ]; then
        run_sudo mkdir -p "$FW_DIR"
        run_sudo cp "$FWPATH" "$FW_DIR/$FW_FILE"
        ok "Firmware installed: $FW_DIR/$FW_FILE"
    else
        warn "Skipping firmware — you'll need to install it before audio works"
    fi
fi

# The DSP init (tools/usb-full-init.py) loads UA's DSP modules from
# $FW_DIR/dsp and checks each one's SHA-256 against
# tools/uausb/solo-usb-init.json.  Stop here, before the audio stack is
# touched, when they are missing: without them the init cannot start capture.
DSP_DIR="$FW_DIR/dsp"
if DSP_CHECK=$(python3 "$PROJECT_DIR/tools/usb-full-init.py" --check --dsp-dir "$DSP_DIR" 2>&1); then
    ok "DSP modules found: $DSP_DIR"
else
    fail "The DSP modules the USB init needs are missing or unusable:"
    while IFS= read -r line; do echo "    $line"; done <<< "$DSP_CHECK"
    how_to_extract
    info "Install will NOT touch the audio stack — your current driver is untouched."
    exit 1
fi

# ================================================================
# Step 5: Build patched snd-usb-audio
# ================================================================
header "Building patched snd-usb-audio kernel module"

# BUILD_SUCCESS gates the rest of the install — if module build or kernel
# source download fails we MUST NOT tear down snd_usb_audio or install udev
# hooks, otherwise a transient network/build failure leaves the system in a
# worse state than before (no audio driver + persistent hotplug hooks).
BUILD_SUCCESS=0

info "UA USB devices need a 3-line kernel patch for sample rate enumeration."
info "Building out-of-tree snd-usb-audio module..."

rm -rf "$SND_USB_BUILD"
# NOTE: `sudo -u USER -H bash -c` (not `su - USER -s /bin/bash`).  Any option
# after the username in `su` is passed to the target user's login shell — on
# CachyOS / Arch users whose login shell is fish, `-s` becomes a fish arg and
# errors out with `fish: -s: unknown option`, causing the entire module build
# to silently skip.  sudo -u sidesteps the user's login shell entirely.
sudo -u "$REAL_USER" -H bash -c "mkdir -p '$SND_USB_BUILD'"

# Download kernel source (sound/usb only) as the real user.  Try the exact
# running kernel (X.Y.Z) first, then the X.Y base release, then ONE minor
# release back.  The exact tarball matters more than it looks: stable
# point releases backport sound/usb fixes, so building X.Y's tree against
# X.Y.Z's headers can compile cleanly and still not match the running
# driver.  The sound/usb ABI is usually stable across a single minor bump,
# but falling back further is a semantic-correctness risk that Codex
# flagged: an older driver compiled against newer ALSA headers can build
# and load while misbehaving at runtime.  If nothing works, we fail
# closed and tell the user.  Bleeding-edge distro kernels (CachyOS 6.19.x,
# Arch rc) are the only real users of the minor fallback and will get a
# prominent warning if it engages.
KVER_FULL=$(echo "$KERNEL" | grep -oP '^\d+\.\d+(\.\d+)?')
KVER_MAJOR_NUM=$(echo "$KVER_FULL" | cut -d. -f1)
KVER_MINOR_NUM=$(echo "$KVER_FULL" | cut -d. -f2)
KVER_PATCH_NUM=$(echo "$KVER_FULL" | cut -d. -f3)
# kernel.org names the first release of a series X.Y, never X.Y.0
KVER_BASE="${KVER_MAJOR_NUM}.${KVER_MINOR_NUM}"
if [ -n "$KVER_PATCH_NUM" ] && [ "$KVER_PATCH_NUM" != "0" ]; then
    KVER_EXACT="${KVER_BASE}.${KVER_PATCH_NUM}"
else
    KVER_EXACT="$KVER_BASE"
fi
KVER_CANDIDATES=("$KVER_EXACT")
[ "$KVER_BASE" != "$KVER_EXACT" ] && KVER_CANDIDATES+=("$KVER_BASE")
[ "$KVER_MINOR_NUM" -gt 0 ] && KVER_CANDIDATES+=("${KVER_MAJOR_NUM}.$((KVER_MINOR_NUM - 1))")

DOWNLOADED_KVER=""
for try_ver in "${KVER_CANDIDATES[@]}"; do
    try_url="https://cdn.kernel.org/pub/linux/kernel/v${KVER_MAJOR_NUM}.x/linux-${try_ver}.tar.xz"
    info "Trying kernel source v${try_ver}..."
    # Wipe any partial download from a previous attempt
    rm -rf "$SND_USB_BUILD/sound" "$SND_USB_BUILD/linux-${try_ver}" 2>/dev/null
    sudo -u "$REAL_USER" -H bash -c "cd '$SND_USB_BUILD' && wget '${try_url}' -O - 2>/tmp/open-apollo-wget.log | xz -d 2>/dev/null | tar x --strip-components=1 'linux-${try_ver}/sound/usb/' 2>/dev/null" || true
    if [ -f "$SND_USB_BUILD/sound/usb/format.c" ]; then
        DOWNLOADED_KVER="$try_ver"
        ok "Kernel source v${try_ver} downloaded"
        rm -f /tmp/open-apollo-wget.log
        break
    fi
    warn "v${try_ver} not available on kernel.org"
done

# Building the X.Y base tree for an X.Y.Z kernel is worth a line, not a box.
if [ -n "$DOWNLOADED_KVER" ] && [ "$DOWNLOADED_KVER" = "$KVER_BASE" ] && [ "$KVER_BASE" != "$KVER_EXACT" ]; then
    warn "Exact source for v${KVER_EXACT} not on kernel.org; building from the v${KVER_BASE} base release"
fi

# Prominent warning when we're building across a kernel minor boundary.
# The sound/usb code is usually stable minor-to-minor but this is NOT a
# guarantee — file a bug if you hit audio misbehavior after this warning.
if [ -n "$DOWNLOADED_KVER" ] && [ "$DOWNLOADED_KVER" != "$KVER_EXACT" ] && [ "$DOWNLOADED_KVER" != "$KVER_BASE" ]; then
    echo -e "${YELLOW}${BOLD}"
    echo "╔═══════════════════════════════════════════════════════════════╗"
    echo "║  VERSION SKEW WARNING                                         ║"
    echo "║                                                               ║"
    echo "║  Running kernel: v${KVER_FULL}$(printf '%*s' $((44 - ${#KVER_FULL})) '')║"
    echo "║  Building from:  v${DOWNLOADED_KVER}$(printf '%*s' $((44 - ${#DOWNLOADED_KVER})) '')║"
    echo "║                                                               ║"
    echo "║  The sound/usb ABI is usually stable across one minor bump    ║"
    echo "║  but this is not guaranteed.  If audio misbehaves after       ║"
    echo "║  install, report your kernel version at:                      ║"
    echo "║    github.com/rolotrealanis98/open-apollo                     ║"
    echo "╚═══════════════════════════════════════════════════════════════╝"
    echo -e "${NC}"
fi

if [ -z "$DOWNLOADED_KVER" ]; then
    fail "Could not download kernel source for any of:$(printf ' v%s' "${KVER_CANDIDATES[@]}")"
    info "Last wget error (if any):"
    [ -f /tmp/open-apollo-wget.log ] && tail -5 /tmp/open-apollo-wget.log | sed 's/^/    /'
    info "Install will NOT touch the audio stack — your current driver is untouched."
    info "Fix the kernel-source availability issue and re-run the installer."
    info "See: tools/usb-re/0001-ALSA-usb-audio-Add-quirk-for-Universal-Audio-USB-devices.patch"
else
    # Determine build flags
    BUILD_ARGS=""
    if [ "$KERN_CC" = "clang" ]; then
        BUILD_ARGS="CC=clang LD=ld.lld"
        info "Kernel built with Clang — using CC=clang LD=ld.lld"
    fi

    # Apply patch and build as real user
    SRC="$SND_USB_BUILD/sound/usb"

    # Apply the fixed-rate quirk patch
    sed -i '/case USB_ID(0x19f7, 0x0011):.*Rode Rodecaster Pro/a\
\tcase USB_ID(0x2b5a, 0x000d): /* Universal Audio Apollo Solo USB */\
\tcase USB_ID(0x2b5a, 0x0002): /* Universal Audio Twin USB */\
\tcase USB_ID(0x2b5a, 0x000f): /* Universal Audio Twin X USB */' "$SRC/format.c"

    # Patch 2: implicit feedback on EP 0x83.
    # The devices declare capture EP 0x83 as "Implicit feedback Data": playback
    # is meant to be paced from the capture stream.
    #
    # Apollo Solo USB (0x000d): implicit feedback stays ON, with one fix. The
    # kernel picks the capture format to sync to by channel count, so for
    # 6-channel playback it takes the 6-channel capture altset 3. The Solo
    # only streams its 10-channel altset 1: on altset 3 xhci reports "buffer
    # overrun" on the endpoint and playback never starts. Pinning the sync
    # format to altset 1 makes it work. With implicit feedback skipped (the
    # earlier patch), playback ran on the host clock, capture drifted against
    # it by about one frame every 5.7 s, and each time the device corrected
    # the capture stream slipped by one channel: a click in every recording.
    #
    # Twin USB / Twin X USB (0x0002, 0x000f): not tested with implicit
    # feedback, so they keep the skip (implicit.c table entry) and the
    # endpoint.c compatibility bypass it needs.
    #
    # Every re.subn() below returns the replacement count — we assert exactly
    # one match and sys.exit(2) on mismatch so silent regex drift never ships
    # a stock (unpatched) module into production again.
    python3 -c "
import re, sys

def patch(path, pattern, repl, label):
    with open(path) as f: s = f.read()
    s, n = re.subn(pattern, repl, s, count=1)
    if n != 1:
        sys.stderr.write('PATCH-FAIL: ' + label + ' pattern did not match ' + path + '\n')
        sys.exit(2)
    with open(path, 'w') as f: f.write(s)

# --- implicit.c: add SKIP_DEV entries to playback quirk table ---
patch('$SRC/implicit.c',
    r'([ \t]*\{[ ]?\}[ \t]*/\*\s*terminator\s*\*/)',
    '\tIMPLICIT_FB_SKIP_DEV(0x2b5a, 0x0002), /* Universal Audio Twin USB */\n'
    '\tIMPLICIT_FB_SKIP_DEV(0x2b5a, 0x000f), /* Universal Audio Twin X USB */\n'
    r'\1',
    'implicit.c SKIP_DEV')

# --- implicit.c: Solo USB syncs playback to capture altset 1 (10 channels) ---
patch('$SRC/implicit.c',
    r'\n([ \t]*)if \(score > high_score\) \{',
    '\n'
    r'\1/* Universal Audio Apollo Solo USB: only capture altset 1 streams */' '\n'
    r'\1if (score && chip->usb_id == USB_ID(0x2b5a, 0x000d))' '\n'
    r'\1\tscore = (fp->altsetting == 1) ? 3 : 0;' '\n'
    r'\1if (score > high_score) {',
    'implicit.c Solo USB sync altset')

# --- endpoint.c: allow EP reuse for the Twin USB models (skip compat check) ---
# Not for the Solo USB: with implicit feedback on, its playback and capture
# share EP 0x83 with one compatible setup, and the check has to hold.
patch('$SRC/endpoint.c',
    r'if \(!endpoint_compatible\(ep,\s*fp,\s*params\)\)',
    'if (!endpoint_compatible(ep, fp, params) &&\n'
    '\t\t    !(USB_ID_VENDOR(chip->usb_id) == 0x2b5a &&\n'
    '\t\t      chip->usb_id != USB_ID(0x2b5a, 0x000d)))',
    'endpoint.c compat bypass')

# --- quirks.c: add IFACE_SKIP_CLOSE for UA devices ---
# PipeWire opens/closes capture streams during negotiation. Each close
# resets Interface 3 to alt=0, wiping the FPGA capture routing that
# usb-full-init.py programmed. IFACE_SKIP_CLOSE prevents the alt=0
# reset so the DSP program state persists across stream open/close.
#
# NOTE on symbol names: the struct type is 'usb_audio_quirk_flags_table'
# (prefixed, plural) and the array is 'quirk_flags_table' (plural) —
# verified across kernels v6.1, v6.6, v6.17, and master.  The earlier
# regex used singular 'quirk_flag_table' for both, which matched nothing
# and silently skipped the patch.  DEVICE_FLG() is the canonical macro.
patch('$SRC/quirks.c',
    r'(static const struct usb_audio_quirk_flags_table quirk_flags_table\[\][^{]*\{)',
    r'\1\n'
    '\tDEVICE_FLG(0x2b5a, 0x000d, /* Universal Audio Apollo Solo USB */\n'
    '\t\t   QUIRK_FLAG_IFACE_SKIP_CLOSE),\n'
    '\tDEVICE_FLG(0x2b5a, 0x0002, /* Universal Audio Twin USB */\n'
    '\t\t   QUIRK_FLAG_IFACE_SKIP_CLOSE),\n'
    '\tDEVICE_FLG(0x2b5a, 0x000f, /* Universal Audio Twin X USB */\n'
    '\t\t   QUIRK_FLAG_IFACE_SKIP_CLOSE),',
    'quirks.c IFACE_SKIP_CLOSE')
" || die "snd-usb-audio source patching failed — regex did not match this kernel version. Report the kernel version on GitHub."

    # Belt-and-suspenders: verify the UA vendor ID (0x2b5a) landed in every
    # patched file.  Upstream sound/usb source contains zero references to
    # 0x2b5a, so any absence after patching means the sed or re.subn pattern
    # drifted and we'd be shipping a stock module again.
    for f in format.c implicit.c endpoint.c quirks.c; do
        if ! grep -qF '0x2b5a' "$SRC/$f" 2>/dev/null; then
            die "Patch verification failed: '0x2b5a' not found in $f — report kernel version on GitHub"
        fi
    done
    ok "All snd-usb-audio patches applied and verified"

    # Fix includes for out-of-tree build
    sed -i '1a #include <linux/usb.h>\n#include <linux/usb/audio.h>\n#include <linux/usb/audio-v2.h>\n#include <linux/usb/audio-v3.h>\n#include "usbaudio.h"\n#include "mixer.h"' "$SRC/mixer_maps.c"

    # Create Makefile
    cat > "$SRC/Makefile" << 'MKEOF'
KVER := $(shell uname -r)
KDIR := /lib/modules/$(KVER)/build

obj-m += snd-usb-audio.o
snd-usb-audio-objs := card.o clock.o endpoint.o format.o helper.o \
    mixer.o mixer_maps.o mixer_quirks.o mixer_scarlett.o mixer_scarlett2.o \
    mixer_us16x08.o mixer_s1810c.o pcm.o power.o proc.o quirks.o stream.o \
    implicit.o media.o validate.o midi2.o fcp.o

ccflags-y := -O1 -Wno-error

all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules
MKEOF
    chown -R "$REAL_USER":"$REAL_USER" "$SND_USB_BUILD"

    sudo -u "$REAL_USER" -H bash -c "cd '$SRC' && make $BUILD_ARGS 2>&1 | grep -v 'BTF\|vmlinux' | tail -5"

    # Check for the .ko file — retry once if first build failed
    # (BTF warnings are cosmetic and don't affect the module)
    if [ ! -f "$SRC/snd-usb-audio.ko" ]; then
        warn "First build attempt didn't produce .ko, retrying..."
        sudo -u "$REAL_USER" -H bash -c "cd '$SRC' && make $BUILD_ARGS 2>&1 | grep -v 'BTF\|vmlinux' | tail -5"
    fi

    if [ -f "$SND_USB_BUILD/sound/usb/snd-usb-audio.ko" ]; then
        ok "snd-usb-audio.ko built successfully"
        mkdir -p /lib/modules/"$KERNEL"/updates
        cp "$SND_USB_BUILD/sound/usb/snd-usb-audio.ko" /lib/modules/"$KERNEL"/updates/
        depmod -a
        ok "Module installed to /lib/modules/$KERNEL/updates/"
        BUILD_SUCCESS=1
    else
        fail "Build failed — check kernel headers and gcc"
        info "Try building manually:"
        info "  cd $SND_USB_BUILD/sound/usb && make"
    fi
fi

# ================================================================
# Step 6: Load firmware and init audio
# ================================================================
header "Initializing Apollo USB"

# Load firmware if needed
if [ "$NEEDS_FW_LOAD" -eq 1 ] && [ -f "$FW_DIR/$FW_FILE" ]; then
    info "Uploading firmware..."
    run_sudo python3 "$PROJECT_DIR/tools/fx3-load.py" "$FW_DIR/$FW_FILE"
    sleep 4
    # Check if device re-enumerated
    if lsusb 2>/dev/null | grep -qi "2b5a:000d\|2b5a:0002\|2b5a:000f"; then
        ok "Firmware loaded — device re-enumerated"
    else
        warn "Device didn't re-enumerate — may need USB replug"
    fi
fi

# Check USB speed — audio interfaces only work at SuperSpeed (USB 3.0)
USB_SPEED=""
for d in /sys/bus/usb/devices/*/; do
    if [ -f "${d}idProduct" ] && [ -f "${d}idVendor" ]; then
        vid=$(cat "${d}idVendor" 2>/dev/null)
        pid=$(cat "${d}idProduct" 2>/dev/null)
        if [ "$vid" = "2b5a" ] && [ "$pid" = "000d" -o "$pid" = "0002" -o "$pid" = "000f" ]; then
            USB_SPEED=$(cat "${d}speed" 2>/dev/null)
            break
        fi
    fi
done

if [ -n "$USB_SPEED" ]; then
    if [ "$USB_SPEED" -ge 5000 ] 2>/dev/null; then
        ok "USB connection: ${USB_SPEED} Mbps (SuperSpeed)"
    else
        fail "USB connection: ${USB_SPEED} Mbps (NOT SuperSpeed)"
        warn "Apollo USB REQUIRES a USB 3.0 cable and port for audio."
        warn "At USB 2.0, audio interfaces are not available."
        info "Use a USB 3.0 cable (blue connector) or USB-C/Thunderbolt."
    fi
fi

# Ordering: full DSP init first (one-shot), then load module.
# The DSP program persists in FPGA memory across SET_INTERFACE, so
# loading the module after init is safe — capture and playback both work.
# No daemon needed.

# Gate: refuse to touch the audio stack if we don't have a usable module.
# Without this check a failed build + unconditional rmmod would leave the
# machine with no USB audio driver AND persistent udev hooks — strictly
# worse than the pre-install state (Codex P1 finding).  If a patched .ko
# exists from a prior install, we allow proceeding with the old module.
if [ "$BUILD_SUCCESS" != "1" ] && [ ! -f "/lib/modules/$KERNEL/updates/snd-usb-audio.ko" ]; then
    fail "Module build failed and no pre-existing patched module available."
    info "Refusing to unload snd_usb_audio without a replacement — that would"
    info "leave you with no USB audio driver until next reboot."
    info ""
    info "Fix the kernel source/build error above and re-run install-usb.sh."
    info "Your audio stack is UNTOUCHED — everything that worked before still works."
    exit 1
fi

# Step A: Clean slate
#
# Kill any stragglers from a previous install (udev-spawned init scripts
# especially) AND unload snd-usb-audio.  Previously this was gated on the
# patched .ko existing, which meant when the build failed the stock module
# kept running and blocked usb-full-init.py from claiming interface 0 →
# `USBTimeoutError`.  Always rmmod, gated only by the BUILD_SUCCESS check
# above so we never leave a machine without a module.
run_sudo pkill -9 -f "usb-dsp-init\|usb-full-init\|ua-usb-init\|ua-usb-dsp-init" 2>/dev/null || true
run_sudo udevadm settle 2>/dev/null || true
run_sudo modprobe -r snd_usb_audio 2>/dev/null || \
    run_sudo rmmod snd_usb_audio 2>/dev/null || true
sleep 1

# Verify the old module is actually gone from memory.  If PipeWire or
# another ALSA client is still holding it, Linux keeps the in-memory
# module and the later `modprobe snd_usb_audio` is a no-op — the user
# ends up with the OLD driver running while the patched .ko sits unused
# on disk.  Fail-closed: abort BEFORE DSP init and BEFORE installing
# udev hooks so nothing new is persisted in a half-broken state.
if lsmod 2>/dev/null | grep -q '^snd_usb_audio'; then
    warn "snd_usb_audio still loaded after first unload — retrying in 3s..."
    sleep 3
    run_sudo modprobe -r snd_usb_audio 2>/dev/null || \
        run_sudo rmmod snd_usb_audio 2>/dev/null || true
fi

if lsmod 2>/dev/null | grep -q '^snd_usb_audio'; then
    fail "Could not unload snd_usb_audio — still held by a running process"
    info ""
    info "Processes holding /dev/snd/*:"
    if command -v fuser &>/dev/null; then
        run_sudo fuser -v /dev/snd/* 2>&1 | sed 's/^/    /' || true
    elif command -v lsof &>/dev/null; then
        run_sudo lsof /dev/snd/* 2>/dev/null | sed 's/^/    /' || true
    else
        info "    (install psmisc or lsof to list holders)"
    fi
    info ""
    info "Common culprits: pipewire, pulseaudio, browsers, music players, calls"
    info ""
    warn "Install INCOMPLETE"
    info ""

    # Drive the "what IS done" section from actual disk state, not from
    # assumptions about what this particular run did.  A user re-running
    # the installer with an already-working install present will hit a
    # completely different recovery path than a first-time install.

    info "Current on-disk state:"
    if [ "$BUILD_SUCCESS" = "1" ]; then
        info "    • Patched snd-usb-audio.ko BUILT and installed this run"
        info "      ($SND_USB_BUILD/sound/usb/snd-usb-audio.ko →"
        info "       /lib/modules/$KERNEL/updates/snd-usb-audio.ko)"
    elif [ "$PREEXISTING_KO" = "1" ]; then
        info "    • Patched snd-usb-audio.ko from a prior install is present at"
        info "      /lib/modules/$KERNEL/updates/snd-usb-audio.ko"
        info "      (this run did not rebuild it)"
    fi

    if [ "$PREEXISTING_UDEV" = "1" ] && [ "$PREEXISTING_HELPERS" = "1" ]; then
        info "    • udev rules + helper scripts already installed from a prior run"
        info ""
        info "Reboot-recovery path (auto-init hooks already in place):"
        info "    1. Reboot — the patched .ko will load automatically, and udev"
        info "       will upload firmware and run DSP init on device enumeration."
        info "    2. If the Apollo still does not produce audio after reboot,"
        info "       re-run install-usb.sh with audio clients closed."
    else
        info "    • udev auto-init hooks NOT installed"
        info "      (Apollo needs firmware upload on every power-on, done by"
        info "       the udev rule that Step 6b would install)"
        info ""
        info "A plain reboot will NOT complete this install without the udev"
        info "hooks — the device would come up at the loader PID with no audio."
    fi

    info ""
    info "Recommended recovery — close audio clients and re-run the installer:"
    info "    sudo systemctl --user stop pipewire wireplumber pipewire-pulse"
    info "    sudo bash $PROJECT_DIR/scripts/install-usb.sh"
    info ""
    exit 2
fi

ok "snd_usb_audio unloaded cleanly — safe to proceed"

# Step B: Run full DSP init (38 packets including DSP program load for capture)
if lsusb 2>/dev/null | grep -qi "2b5a:000d\|2b5a:0002\|2b5a:000f"; then
    info "Running full DSP init (FPGA + routing + DSP program + monitor)..."
    if run_sudo python3 "$PROJECT_DIR/tools/usb-full-init.py" 2>&1 | tail -5; then
        ok "DSP initialized"
    else
        warn "Full DSP init failed — trying lightweight init..."
        run_sudo python3 "$PROJECT_DIR/tools/usb-dsp-init.py" 2>&1 | tail -5 || true
    fi
    sleep 1
fi

# Step C: Load patched snd-usb-audio (probes device, sends SET_INTERFACE)
if [ -f "/lib/modules/$KERNEL/updates/snd-usb-audio.ko" ]; then
    info "Loading patched snd-usb-audio..."
    run_sudo modprobe snd_usb_audio
    sleep 2

    # Verify the freshly loaded module is actually our patched copy.
    # Standard depmod prefers updates/ over kernel/ but custom
    # /etc/depmod.d/ search-order config could flip that — the unload
    # gate above prevents the OLD module from persisting, but it can't
    # prevent modprobe from picking the wrong on-disk copy.
    loaded_path=$(modinfo snd_usb_audio 2>/dev/null | awk '/^filename:/ {print $2}')
    case "$loaded_path" in
        */updates/snd-usb-audio.ko*)
            ok "Patched snd-usb-audio loaded: $loaded_path"
            ;;
        "")
            warn "snd_usb_audio did not load (modprobe may have failed)"
            ;;
        *)
            warn "snd_usb_audio loaded from $loaded_path — expected updates/ path"
            warn "Check /etc/depmod.d/ for a search-order override."
            ;;
    esac

    if grep -qi "Apollo" /proc/asound/cards 2>/dev/null; then
        ok "ALSA card detected: $(grep -i Apollo /proc/asound/cards | head -1 | xargs)"
    else
        warn "Apollo not in ALSA cards — check USB speed and firmware"
    fi
fi

# ================================================================
# Step 6b: Install udev rules + init scripts for auto-init on reboot
# ================================================================
header "Installing Auto-Init (udev)"

UA_USB_LIB="/usr/local/lib/ua-usb"
UA_USB_BIN="/usr/local/bin"
UDEV_DIR="/etc/udev/rules.d"

info "Installing firmware loader and DSP init scripts..."
run_sudo mkdir -p "$UA_USB_LIB"
run_sudo cp "$PROJECT_DIR/tools/fx3-load.py" "$UA_USB_LIB/"
run_sudo cp "$PROJECT_DIR/tools/usb-full-init.py" "$UA_USB_LIB/"
run_sudo cp "$PROJECT_DIR/tools/usb-dsp-init.py" "$UA_USB_LIB/"
# usb-full-init.py builds its stream with the uausb package from the DSP
# modules in $FW_DIR/dsp and the init facts (uausb/solo-usb-init.json)
run_sudo mkdir -p "$UA_USB_LIB/uausb"
run_sudo cp "$PROJECT_DIR"/tools/uausb/*.py "$PROJECT_DIR/tools/uausb/solo-usb-init.json" \
    "$UA_USB_LIB/uausb/"
# An earlier install's copy of the Windows capture
run_sudo rm -f "$UA_USB_LIB/init-bulk-sequence.bin"
run_sudo cp "$PROJECT_DIR/scripts/ua-usb-init.sh" "$UA_USB_BIN/ua-usb-init"
run_sudo cp "$PROJECT_DIR/scripts/ua-usb-dsp-init.sh" "$UA_USB_BIN/ua-usb-dsp-init"
run_sudo chmod +x "$UA_USB_BIN/ua-usb-init" "$UA_USB_BIN/ua-usb-dsp-init"

run_sudo cp "$PROJECT_DIR/configs/udev/99-apollo-usb.rules" "$UDEV_DIR/"
run_sudo udevadm control --reload-rules 2>/dev/null || true

# Init runs via systemd (TAG+="systemd", ENV{SYSTEMD_WANTS}=...), not
# RUN+=, because systemd-udevd.service's own sandbox (MemoryDenyWriteExecute,
# restrictive SystemCallFilter) is inherited by RUN+= children and breaks
# Python's import of pyusb. See configs/udev/99-apollo-usb.rules for details.
info "Installing systemd units for udev-triggered init..."
run_sudo cp "$PROJECT_DIR/configs/systemd/ua-usb-init@.service" /etc/systemd/system/
run_sudo cp "$PROJECT_DIR/configs/systemd/ua-usb-dsp-init.service" /etc/systemd/system/
run_sudo systemctl daemon-reload

ok "udev rules + systemd units installed — Apollo will auto-init on power-on/reboot"
info "The firmware and DSP modules must stay in $FW_DIR/ for auto-init to work"

# ================================================================
# Step 6c: Mixer daemon (UA Console control over USB)
# ================================================================
# The daemon's USB backend (mixer-engine/hardware_usb.py) takes over when no
# /dev/ua_apollo* exists and a USB Apollo is on the bus.  The access rule
# lets the desktop user open the vendor interface and starts the user unit
# when the Apollo appears; the daemon waits for the DSP init stamp.
header "Mixer Daemon (USB)"
run_sudo cp "$PROJECT_DIR/configs/udev/70-ua-apollo-usb-access.rules" "$UDEV_DIR/"
run_sudo udevadm control --reload-rules 2>/dev/null || true
MIXER_DIR="$PROJECT_DIR/mixer-engine"
run_sudo mkdir -p /etc/systemd/user
sed "s|@MIXER_DIR@|$MIXER_DIR|g" "$PROJECT_DIR/configs/systemd/ua-mixer-daemon.service" \
    | run_sudo tee /etc/systemd/user/ua-mixer-daemon.service >/dev/null
run_sudo install -d -o "$REAL_USER" -g "$(id -gn "$REAL_USER")" "$MIXER_DIR/state"
if [ "$REAL_USER" != "root" ] && \
        sudo -u "$REAL_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$REAL_USER")" \
        systemctl --user daemon-reload 2>/dev/null && \
        sudo -u "$REAL_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$REAL_USER")" \
        systemctl --user enable --now ua-mixer-daemon.service 2>/dev/null; then
    ok "Mixer daemon enabled for $REAL_USER (TCP:4710, WS:4720; USB backend)"
else
    warn "Could not enable the mixer daemon for $REAL_USER"
    info "  After logging in: systemctl --user enable --now ua-mixer-daemon.service"
fi

# ================================================================
# Step 7: PipeWire config
# ================================================================
header "PipeWire Configuration"

if command -v pipewire &>/dev/null; then
    info "Setting up PipeWire virtual I/O devices..."

    # WirePlumber rule for pro-audio profile
    WP_CONF_DIR="$REAL_HOME/.config/wireplumber/wireplumber.conf.d"
    mkdir -p "$WP_CONF_DIR"
    cat > "$WP_CONF_DIR/50-apollo-solo-usb.conf" << 'WPEOF'
monitor.alsa.rules = [
    {
        matches = [
            { node.name = "~alsa_input.*Apollo_Solo_USB*" }
        ]
        actions = {
            update-props = {
                session.suspend-timeout-seconds = 0
                node.pause-on-idle = false
            }
        }
    }
    {
        matches = [
            { node.name = "~alsa_output.*Apollo_Solo_USB*" }
        ]
        actions = {
            update-props = {
                session.suspend-timeout-seconds = 0
                node.pause-on-idle = false
            }
        }
    }
    {
        matches = [
            { device.name = "~alsa_card.*Apollo_Solo_USB*" }
        ]
        actions = {
            update-props = {
                device.profile = "output:analog-surround-21+input:analog-surround-21"
            }
        }
    }
]
WPEOF
    chown -R "$REAL_USER":"$REAL_USER" "$WP_CONF_DIR" 2>/dev/null || true

    # Restart PipeWire so it discovers the new ALSA card, then run setup
    info "Restarting PipeWire to detect Apollo..."
    sudo -u "$REAL_USER" XDG_RUNTIME_DIR="/run/user/$REAL_UID" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$REAL_UID/bus" \
        systemctl --user restart pipewire wireplumber 2>/dev/null || true
    sleep 3

    if sudo -u "$REAL_USER" XDG_RUNTIME_DIR="/run/user/$REAL_UID" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$REAL_UID/bus" \
        bash "$PROJECT_DIR/configs/pipewire/setup-apollo-solo-usb.sh" 2>/dev/null; then
        ok "PipeWire virtual I/O configured"
    else
        warn "PipeWire setup had issues — run manually:"
        info "  bash configs/pipewire/setup-apollo-solo-usb.sh"
    fi
else
    warn "PipeWire not found — skipping virtual I/O setup"
    info "Audio still works via ALSA (aplay/arecord -D hw:USB)"
fi

# ================================================================
# Step 8: Audio test
# ================================================================
header "Audio Test"

CAPTURE_WORKS="false"
if grep -qi "Apollo" /proc/asound/cards 2>/dev/null; then
    info "Recording 2 seconds from capture..."
    timeout 3 arecord -D plughw:USB -f S32_LE -r 48000 -c 6 /tmp/apollo-usb-test.wav 2>/dev/null || true

    if [ -f /tmp/apollo-usb-test.wav ]; then
        CAPTURE_WORKS="true"
        PEAK=$(python3 -c "
import wave, struct
w = wave.open('/tmp/apollo-usb-test.wav', 'r')
n = w.getnframes()
if n > 100:
    data = w.readframes(min(2000, n))
    samples = struct.unpack('<' + 'i' * (len(data)//4), data)
    print(max(abs(s) for s in samples))
else:
    print(0)
w.close()
" 2>/dev/null || echo "0")

        if [ "$PEAK" -gt 1000 ] 2>/dev/null; then
            ok "Capture test: SIGNAL detected (peak=$PEAK)"
        else
            ok "Capture test: stream works (silent — plug in a mic/instrument to test)"
        fi
    else
        warn "Could not record — ALSA device may need PipeWire restart"
    fi

    rm -f /tmp/apollo-usb-test.wav
else
    warn "No Apollo ALSA card — skipping audio test"
fi

# ================================================================
# Step 9: Install report
# ================================================================
header "Install Report"

# Determine overall success
INSTALL_SUCCESS="false"
if grep -qi "Apollo" /proc/asound/cards 2>/dev/null; then
    INSTALL_SUCCESS="true"
fi

# Collect system info
RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
CPU_MODEL=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | xargs || echo "unknown")
USB_CTRL=$(lspci 2>/dev/null | grep -i 'usb controller' | head -3 | tr '\n' '|' || echo "")

USB_CTRL_VENDOR=""
if echo "$USB_CTRL" | grep -qi "intel"; then
    USB_CTRL_VENDOR="intel"
elif echo "$USB_CTRL" | grep -qi "amd\|advanced micro"; then
    USB_CTRL_VENDOR="amd"
elif echo "$USB_CTRL" | grep -qi "renesas"; then
    USB_CTRL_VENDOR="renesas"
else
    USB_CTRL_VENDOR="other"
fi

PW_VER=""
if command -v pipewire &>/dev/null; then
    PW_VER=$(pipewire --version 2>/dev/null | grep -oP '[\d.]+' | head -1 || echo "")
fi
WP_VER=""
if command -v wireplumber &>/dev/null; then
    WP_VER=$(wireplumber --version 2>/dev/null | grep -oP '[\d.]+' | head -1 || echo "")
fi

EP6_RUNNING="false"
if pgrep -f "usb-dsp-init.py" >/dev/null 2>&1; then
    EP6_RUNNING="true"
fi

PATCHES_APPLIED="false"
if [ -f "$SND_USB_BUILD/sound/usb/format.c" ] && grep -q "2b5a" "$SND_USB_BUILD/sound/usb/format.c" 2>/dev/null; then
    PATCHES_APPLIED="true"
fi
ALSA_CARDS=$(cat /proc/asound/cards 2>/dev/null | tr '\n' '|' || echo "")
DMESG_USB=$(dmesg 2>/dev/null | grep -i 'apollo\|2b5a\|snd.usb' | tail -15 | tr '\n' '|' || echo "")

REPORT_DISTRO="${DISTRO:-unknown}" \
REPORT_KERNEL="$KERNEL" \
REPORT_ARCH="$ARCH" \
REPORT_RAM="$RAM_MB" \
REPORT_CPU="$CPU_MODEL" \
REPORT_USB_SPEED="${USB_SPEED:-unknown}" \
REPORT_USB_CTRL="$USB_CTRL" \
REPORT_FW_FILE="$FW_FILE" \
REPORT_KERN_CC="$KERN_CC" \
REPORT_ALSA_CARDS="$ALSA_CARDS" \
REPORT_DMESG_USB="$DMESG_USB" \
REPORT_SUCCESS="$INSTALL_SUCCESS" \
REPORT_FILE="$REPORT_FILE" \
REPORT_SCRIPT_VERSION="$VERSION" \
REPORT_SOURCE="$SOURCE" \
REPORT_PW_VER="$PW_VER" \
REPORT_WP_VER="$WP_VER" \
REPORT_USB_CTRL_VENDOR="$USB_CTRL_VENDOR" \
REPORT_EP6_RUNNING="$EP6_RUNNING" \
REPORT_PATCHES_APPLIED="$PATCHES_APPLIED" \
REPORT_CAPTURE_WORKS="${CAPTURE_WORKS:-false}" \
python3 -c '
import json, os, datetime

e = os.environ
report = {
    "version": 2,
    "type": "usb",
    "script_version": e["REPORT_SCRIPT_VERSION"],
    "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "success": e["REPORT_SUCCESS"] == "true",
    "source": e.get("REPORT_SOURCE", "user"),
    "system": {
        "distro": e["REPORT_DISTRO"],
        "kernel": e["REPORT_KERNEL"],
        "arch": e["REPORT_ARCH"],
        "ram_mb": int(e["REPORT_RAM"] or 0),
        "cpu": e["REPORT_CPU"],
        "kernel_cc": e["REPORT_KERN_CC"],
    },
    "usb": {
        "speed_mbps": e["REPORT_USB_SPEED"],
        "controllers": e["REPORT_USB_CTRL"],
        "firmware": e["REPORT_FW_FILE"],
        "controller_vendor": e.get("REPORT_USB_CTRL_VENDOR", ""),
    },
    "audio": {
        "alsa_cards": e["REPORT_ALSA_CARDS"],
        "pipewire_version": e.get("REPORT_PW_VER") or None,
        "wireplumber_version": e.get("REPORT_WP_VER") or None,
        "capture_works": e.get("REPORT_CAPTURE_WORKS", "false") == "true",
    },
    "patches": {
        "applied": e.get("REPORT_PATCHES_APPLIED", "false") == "true",
        "ep6_daemon": e.get("REPORT_EP6_RUNNING", "false") == "true",
    },
    "logs": {
        "dmesg_usb": e["REPORT_DMESG_USB"],
    },
}
with open(e["REPORT_FILE"], "w") as f:
    json.dump(report, f, indent=2)
'

ok "Report saved: $REPORT_FILE"

# ================================================================
# Step 10: Telemetry opt-in
# ================================================================
header "Telemetry"

TELEM_ANSWER="n"
if [ -t 0 ]; then
    echo ""
    prompt TELEM_ANSWER "Help improve Open Apollo — send anonymous install report? [y/N] "
else
    # Locally patched: do not silently opt in to telemetry when running
    # non-interactively. Upstream defaults this to "y" for non-tty runs;
    # we require explicit consent instead.
    TELEM_ANSWER="n"
fi

if [[ "${TELEM_ANSWER:-n}" =~ ^[Yy] ]]; then
    # Optional GitHub username
    GH_USER=""
    if [ -t 0 ]; then
        echo ""
        prompt GH_USER "Optional: GitHub username for follow-up if we spot an issue (Enter to skip): "
    fi
    if [ -n "${GH_USER:-}" ]; then
        python3 -c "
import json, sys
with open('$REPORT_FILE') as f: d = json.load(f)
d['github_username'] = sys.argv[1]
with open('$REPORT_FILE', 'w') as f: json.dump(d, f, indent=2)
" "$GH_USER"
    fi

    info "Sending report to $TELEMETRY_URL..."
    http_code=$(curl -s -o /dev/null -w '%{http_code}' \
        -X POST "$TELEMETRY_URL" \
        -H "Content-Type: application/json" \
        -d @"$REPORT_FILE" 2>/dev/null || echo "000")

    if [ "$http_code" = "200" ] || [ "$http_code" = "201" ]; then
        ok "Report sent — thank you!"
    else
        warn "Upload failed (HTTP $http_code) — report saved locally at $REPORT_FILE"
    fi
else
    info "No data sent. Report saved locally at $REPORT_FILE"
fi

# ================================================================
# Done
# ================================================================
header "Installation Complete"
echo ""
ok "Apollo USB setup finished!"
echo ""
info "Virtual I/O devices available in your sound settings:"
echo "  - Apollo Mic 1       (capture, mono)"
echo "  - Apollo Mic 2       (capture, mono)"
echo "  - Apollo Mic 1+2     (capture, stereo)"
echo "  - Apollo Monitor     (playback, stereo)"
echo ""
info "To control preamp gain, 48V, monitor level:"
echo "  sudo python3 $PROJECT_DIR/tools/usb-mixer-test.py"
echo ""
info "After reboot, firmware + DSP init happen automatically via udev."
info "If auto-init doesn't work, run manually:"
echo "  sudo python3 $PROJECT_DIR/tools/fx3-load.py $FW_DIR/$FW_FILE"
echo "  sudo python3 $PROJECT_DIR/tools/usb-dsp-init.py"
echo ""
