#!/usr/bin/env bash
# test-install-usb-kernel-patch.sh — unit test for the snd-usb-audio source
# patch of install-usb.sh.  The Python block is cut out of the script and run
# on small synthetic sources that hold only the lines its patterns anchor on
# (no kernel source in the repository, nothing built, no root).
#
# It pins what the patch does per model: the Apollo Solo USB keeps implicit
# feedback, synced to capture altset 1; the Twin USB models keep the skip and
# the endpoint compatibility bypass.

set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

failures=0
check() {
    local desc="$1"; shift
    if "$@"; then
        echo "PASS: $desc"
    else
        echo "FAIL: $desc"
        failures=$((failures + 1))
    fi
}

cat > "$tmp_dir/implicit.c" <<'SRC'
static const struct snd_usb_implicit_fb_match playback_implicit_fb_quirks[] = {
	IMPLICIT_FB_SKIP_DEV(0x0499, 0x172a),	/* Yamaha MODX */
	{} /* terminator */
};

static const struct audioformat *find_matching_sync(void)
{
	list_for_each_entry(fp, &subs->fmt_list, list) {
		score = match_endpoint_audioformats(subs, fp, 0, 0, 0);
		if (score > high_score) {
			sync_fmt = fp;
			high_score = score;
		}
	}
}
SRC
cat > "$tmp_dir/endpoint.c" <<'SRC'
		if (!endpoint_compatible(ep, fp, params)) {
			usb_audio_err(chip, "Incompatible EP setup for 0x%x\n",
				      ep_num);
			return NULL;
		}
SRC
cat > "$tmp_dir/quirks.c" <<'SRC'
static const struct usb_audio_quirk_flags_table quirk_flags_table[] = {
	{} /* terminator */
};
SRC

# Cut the block out of the installer and point $SRC at the synthetic sources.
python3 - "$PROJECT_DIR/scripts/install-usb.sh" "$tmp_dir" > "$tmp_dir/block.py" <<'PY'
import re, sys
script = open(sys.argv[1]).read()
m = re.search(r'python3 -c "\n(import re, sys\n.*?)\n" \|\| die "snd-usb-audio source patching failed',
              script, re.S)
if not m:
    sys.exit("patch block not found in install-usb.sh")
block = m.group(1)
# the block sits in a double-quoted shell string: these would be expanded
for ch in ('"', '`'):
    if ch in block:
        sys.exit("shell-special character %r in the patch block" % ch)
if re.search(r'\$(?!SRC/)', block):
    sys.exit("unexpected shell expansion in the patch block")
print(block.replace('$SRC', sys.argv[2]))
PY
check "the patch block is found and shell-safe" test -s "$tmp_dir/block.py"
python3 "$tmp_dir/block.py" > "$tmp_dir/out" 2>&1
check "the patch block applies" test "$?" = "0"

imp="$tmp_dir/implicit.c"; ep="$tmp_dir/endpoint.c"; qk="$tmp_dir/quirks.c"

check "Solo USB is not in the implicit-feedback skip list" \
    bash -c "! grep -qF 'IMPLICIT_FB_SKIP_DEV(0x2b5a, 0x000d)' '$imp'"
check "Twin USB keeps the skip" grep -qF 'IMPLICIT_FB_SKIP_DEV(0x2b5a, 0x0002)' "$imp"
check "Twin X USB keeps the skip" grep -qF 'IMPLICIT_FB_SKIP_DEV(0x2b5a, 0x000f)' "$imp"
check "the skip entries sit before the terminator" \
    bash -c "grep -A1 -F 'IMPLICIT_FB_SKIP_DEV(0x2b5a, 0x000f)' '$imp' | grep -q terminator"
check "Solo USB sync format is pinned to altset 1" \
    bash -c "grep -A1 -F 'if (score && chip->usb_id == USB_ID(0x2b5a, 0x000d))' '$imp' | grep -qF 'score = (fp->altsetting == 1) ? 3 : 0;'"
check "the pin comes before the score comparison" \
    bash -c "grep -A1 -F 'score = (fp->altsetting == 1) ? 3 : 0;' '$imp' | grep -qF 'if (score > high_score) {'"
check "the score comparison is still there once" \
    test "$(grep -cF 'if (score > high_score) {' "$imp")" = "1"
check "endpoint check is bypassed for UA devices" \
    grep -qF '!(USB_ID_VENDOR(chip->usb_id) == 0x2b5a &&' "$ep"
check "but not for the Solo USB" \
    grep -qF 'chip->usb_id != USB_ID(0x2b5a, 0x000d))) {' "$ep"
check "all three models get IFACE_SKIP_CLOSE" \
    test "$(grep -cF 'QUIRK_FLAG_IFACE_SKIP_CLOSE' "$qk")" = "3"

# A kernel whose source no longer matches must fail loudly, not ship unpatched.
sed -i 's/if (score > high_score) {/if (score >= high_score) {/' "$imp"
python3 "$tmp_dir/block.py" > "$tmp_dir/out2" 2>&1
check "a pattern that no longer matches fails the patch" test "$?" != "0"
check "and names what failed" grep -q "PATCH-FAIL" "$tmp_dir/out2"

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All checks passed"
