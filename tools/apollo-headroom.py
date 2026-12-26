#!/usr/bin/env python3
"""apollo-headroom: keep PipeWire's headroom on the Apollo's output at the value
in ~/.config/open-apollo/latency.json, and apply a change within a second.

    { "output_headroom": 16 }

Headroom is how many extra frames PipeWire keeps queued ahead of the Apollo.
Each frame adds one frame of output latency (16 = 0.33 ms at 48 kHz) and
keeps the stream clear of the zone the Apollo reads ahead into, where it
plays unwritten audio as static (docs/low-latency.md, "Static on everything
after a glitch").  0, PipeWire's own default, is used when the file has no
value; the file is created with it on the first run.

A new value is set on the Apollo's playback node, then the stream is
restarted by switching the forced quantum to another size and back, which
gives a short dropout.  The node is checked again every few seconds, so the
value comes back after a PipeWire restart or an Apollo power cycle.

usage: apollo-headroom.py           (run as a user service)
       apollo-headroom.py --once    (apply once and exit)
"""
import json
import os
import re
import subprocess
import sys
import time

CONFIG = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"),
                      "open-apollo", "latency.json")
DEFAULT = 0
POLL = 0.5          # seconds between config checks
NODE_EVERY = 3.0    # seconds between node checks


def log(msg):
    print(msg, flush=True)


def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=5,
                              check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def read_config():
    """The configured headroom in frames, or None when the file is unusable."""
    if not os.path.exists(CONFIG):
        os.makedirs(os.path.dirname(CONFIG), exist_ok=True)
        with open(CONFIG, "w") as f:
            json.dump({"output_headroom": DEFAULT}, f, indent=2)
            f.write("\n")
        log(f"created {CONFIG} with output_headroom {DEFAULT}")
    try:
        with open(CONFIG) as f:
            v = json.load(f).get("output_headroom", DEFAULT)
    except (OSError, ValueError, AttributeError) as e:
        log(f"{CONFIG}: {e}; keeping the current value")
        return None
    if not isinstance(v, int) or isinstance(v, bool) or not 0 <= v <= 2048:
        log(f"{CONFIG}: output_headroom must be a whole number of frames, 0-2048; got {v!r}")
        return None
    return v


_apollo_ids = {}    # node id -> is the Apollo's playback node


def apollo_output_node():
    ids = [int(m) for m in re.findall(r"^\s*id (\d+), type PipeWire:Interface:Node",
                                       run("pw-cli", "ls", "Node"), re.MULTILINE)]
    for nid in ids:
        if nid not in _apollo_ids:
            info = run("pw-cli", "i", str(nid))
            _apollo_ids[nid] = ('alsa.driver_name = "ua_apollo"' in info
                                and 'media.class = "Audio/Sink"' in info)
        if _apollo_ids[nid]:
            return nid
    return None


def node_headroom(nid):
    m = re.search(r'"api\.alsa\.headroom"\s*\n\s*Int (\d+)', run("pw-cli", "e", str(nid), "Props"))
    return int(m.group(1)) if m else None


def restart_stream():
    """Switch the forced quantum away and back, which restarts the ALSA stream."""
    m = re.search(r"value:'(\d+)'", run("pw-metadata", "-n", "settings", "0", "clock.force-quantum"))
    q = int(m.group(1)) if m else 0
    other = q * 2 if q else 1024
    run("pw-metadata", "-n", "settings", "0", "clock.force-quantum", str(other))
    time.sleep(0.5)
    run("pw-metadata", "-n", "settings", "0", "clock.force-quantum", str(q))


def apply(nid, frames):
    """Set the headroom on node @nid and restart the stream so it takes effect."""
    run("pw-cli", "s", str(nid), "Props", f'{{ params = [ "api.alsa.headroom" {frames} ] }}')
    if node_headroom(nid) != frames:
        log(f"node {nid}: could not set headroom {frames}")
        return False
    restart_stream()
    log(f"node {nid}: output headroom {frames} frames ({frames / 48:.2f} ms at 48 kHz)")
    return True


def main():
    once = "--once" in sys.argv
    want = read_config()
    if want is None:
        want = DEFAULT
    mtime = os.stat(CONFIG).st_mtime if os.path.exists(CONFIG) else 0
    next_node = 0.0
    while True:
        now = time.time()
        try:
            m = os.stat(CONFIG).st_mtime
        except OSError:
            m = 0
        changed = m != mtime
        if changed:
            mtime = m
            v = read_config()
            if v is not None and v != want:
                want = v
            else:
                changed = False
        if changed or now >= next_node:
            next_node = now + NODE_EVERY
            nid = apollo_output_node()
            if nid is not None and node_headroom(nid) != want:
                apply(nid, want)
            if once:
                return 0 if nid is not None else 1
        time.sleep(POLL)


if __name__ == "__main__":
    sys.exit(main())
