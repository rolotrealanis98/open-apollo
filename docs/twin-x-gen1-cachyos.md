# Apollo Twin X Gen 1 on CachyOS: setup notes

What it took to get an Apollo Twin X Gen 1 Duo (Thunderbolt 3) from a failed install to
4 ms round-trip guitar tracking in REAPER. The machine:

- CachyOS, kernel 7.3.7-2-cachyos, built with Clang, ThinLTO and ld.lld;
- Ryzen 7 9800X3D (Radeon iGPU) and an NVIDIA RTX 3090;
- a Thunderbolt 4 add-in card (Intel Maple Ridge) behind the AMD chipset;
- PipeWire 1.6 with WirePlumber 0.5, and REAPER through pipewire-jack.

Every problem below has its symptom, its cause and what fixed it. Fixes in the code name their
commit; the rest is configuration on the machine.

## Building and installing the driver

### The build fails with "unrecognised emulation mode: llvm"

```
[INFO]  Kernel built with Clang — will use CC=clang for module build
  LD [M]  ua_apollo.o
/usr/bin/ld: unrecognised emulation mode: llvm
[FAIL]  Build failed — cannot continue
```

- **Cause.** CachyOS kernels are built with Clang and linked with ld.lld (`CONFIG_CC_IS_CLANG`,
  `CONFIG_LD_IS_LLD`, ThinLTO). `install.sh` passed only `CC=clang`, so the objects were LLVM
  bitcode, which GNU ld can't link.
- **A bug in `dkms.conf` went unnoticed.** Its `MAKE[0]` line had `$cc_arg` inside double quotes,
  so the variable was expanded, empty, when DKMS read the file. DKMS itself adds `LLVM=1` for a
  Clang kernel, so its own build worked. `install.sh`'s test build was the one that failed.
- **A failed run leaves no working install.** The setup wizard removes the earlier install before
  it builds.
- **Fixed in "fix: build the driver with LLVM=1 on kernels linked with ld.lld".**
  - `install.sh` passes `LLVM=1` when the kernel was built with Clang and ld.lld, and `CC=clang`
    for Clang with GNU ld.
  - `dkms.conf` makes the same choice when it builds.
  - On an older checkout, build by hand with `make -C driver LLVM=1`.

DKMS signed the module with its own key (`/var/lib/dkms/mok.key`). Headers, clang, make and dkms
were already installed, and the wizard installed python-websockets. The firmware step (`oa-assets`,
reading the Windows UAD install) brought in the DSP strip modules and the Console art without
anything done by hand.

### The Apollo disappears from Thunderbolt and doesn't come back

- **Symptom.** An Apollo switched on while Linux is running is never seen.
- **Cause.** The Thunderbolt card's bridges (8086:1136) and NHI (8086:1137) runtime-suspend to
  D3cold, so powering the Apollo on raises no hotplug event. `configs/udev/60-thunderbolt-no-rtd3.rules`
  keeps them awake, but it matches only `ACTION=="add"`, so after an install it did nothing until
  the next boot.
- **Fixed in "fix: run the mixer daemon for the desktop user only, apply the TB rule now".**
  `deploy.sh` replays the rule on the bridges that are present now. The same rule also stopped
  slow bus reads (100 µs to over 1 ms) that showed up as xruns.

## Getting audio and the Console working

### No input at all: guitar missing from the Console meters and from REAPER

- **Symptom.** Playback works and preamp gain changes, but nothing comes in.
- **Cause.** On a Linux cold start, the analog inputs reach recording, the monitor mix and the
  meters only through the input strips the driver builds (`input_strips=1`). The Twin X Gen 1
  (device type 0x27, retyped 0x99) was also missing from the driver's list of models that get
  strips.
- **Fixed in "feat: build the input strips on the Apollo Twin X Gen 1"**: same layout as the
  Gen 2. Turn the strips on in `/etc/modprobe.d/`, then power-cycle the Apollo with the driver
  loaded:

  ```
  options ua_apollo input_strips=1 period_irq=1 period_irq_floor_us=500
  ```

  - `period_irq=1` serves the periods from the Apollo's timer interrupt. Without it, buffers of 64
    were not stable here.
  - `period_irq_floor_us=500` allows buffers of 32 (see [Low latency](low-latency.md)).

### The Console is blank: a second mixer daemon on a multi-user machine

- **Symptom.** The Console showed nothing, and the daemon crash-looped:

  ```
  OSError: [Errno 98] error while attempting to bind on address ('0.0.0.0', 4710): address already in use
  ```

- **Cause.** The daemon's user units are global (`/etc/systemd/user`), and the udev rule starts
  them in every user's service manager. A second local account's copy took port 4710 while the
  real one was stopped for a driver swap. That copy has no device, so the Console showed an empty
  mixer. Crash-looping, it also wrote errors into the checkout and restarted the transport
  (4 restarts in 2 minutes, crackle at 64).
- **Fixed in "fix: run the mixer daemon for the desktop user only, apply the TB rule now".**
  `deploy.sh` writes `ConditionUser=<the installing user>` into both units. A drop-in made by hand
  in `/etc/systemd/user/ua-mixer-daemon.service.d/` is deleted by the next reinstall.

### Buffer sizes of 64 crackle, and the Console's buffer size seems to do nothing

- **Cause.** The ALSA buffer is pinned to the Apollo's 8192-frame ring, and the driver allowed at
  most 64 periods, so the shortest period was 128.
  - A forced quantum of 64 made PipeWire re-open the Apollo on every graph change: 16 transport
    restarts and 65-76 xruns per 8 stream starts.
  - The Console offered 32, which the driver couldn't run at all.
- **Fixed in:**
  - "fix: allow 64-frame periods": 128 periods;
  - "fix: the Console no longer forces a quantum below the driver's shortest period";
  - "feat: allow 32-frame periods with a shorter period-timer floor": 256 periods,
    `period_irq_floor_us`, and a rule that refuses periods the timer can't serve;
  - "fix: the Console re-reads the buffer sizes when the daemon changes them".

  The Console now offers exactly what the driver runs at the current rate.
- **Note.** The Console's Buffer Size sets PipeWire's `clock.force-quantum`, which overrides an
  application's own request (`pw-jack -p 128 reaper`). Release it with
  `pw-metadata -n settings 0 clock.force-quantum 0`.

### Desktop audio (VLC, a browser) makes the Apollo crackle

- **Cause.** pipewire-pulse streams run as synchronous followers, so the whole graph waits for a
  stream that is slow to start: a seek, a new tab. At 64, starting a Pulse stream 21 times in 15 s
  gave 32-43 Apollo xruns, against 1 for a native `pw-play` stream.
- **Fixed in "fix: run PulseAudio-client streams asynchronously".**
  `configs/pipewire/51-apollo-async-pulse-streams.conf` (`node.async = true`) is installed into
  `/etc/pipewire/pipewire-pulse.conf.d/`. After it: 0 xruns. Desktop audio trails by one quantum,
  which nobody hears.

### Hybrid graphics: crackle from a monitor on the NVIDIA card

These are not driver bugs: they come from the GPU setup. They are listed here because they look
exactly like driver xruns. The settings are in
[Low latency: graphics](low-latency.md#graphics-keep-frames-off-the-second-gpu).

- **Monitor on the 3090, desktop composited on the iGPU.** This is a common setup that keeps the
  NVIDIA card's VRAM free for compute (here via `KWIN_DRM_DEVICES` and Mesa-only EGL/GLX in
  `~/.config/environment.d/`).
  - KWin copies every frame across to the monitor on the 3090. Each copy stalled the machine for
    about 190 µs, 50-100 times a second.
  - At 64: 436 Apollo xruns in 20 s with both monitors on, and 0 with the 3090's monitor off.
  - Changing the refresh rate, C-states, IRQ priority, GPU power levels and persistence mode
    didn't help.
  - **Fix:** plug every monitor into the motherboard (iGPU). Applications can still use the
    NVIDIA card (`prime-run` for games).
- **The Console renders on the NVIDIA card.** It asks wgpu for the high-performance adapter, so
  each of its frames crosses GPUs too, with the same stalls.
  - At 64 this gave 8-16 audible glitches a second on a 1/30 s grid (its meter redraws), with no
    xrun counted anywhere. With the Console closed: 0.
  - **Workaround:** start it on the iGPU's Vulkan driver, e.g. in its `.desktop` file:

    ```
    Exec=env VK_DRIVER_FILES=/usr/share/vulkan/icd.d/radeon_icd.json uaconsole --writes
    ```

    Use `intel_icd.x86_64.json` on an Intel iGPU.
  - Why these stalls corrupt samples without an xrun being reported is still open.

## Results

At 48 kHz, round trip measured with a cable from Line Out 3 to Input 1, through REAPER's JACK
path:

| | Before | After |
|---|---|---|
| Buffer 64 | 455-485 frames, 9.5-10.1 ms | 255 frames, 5.3 ms |
| Buffer 32 | not available | 191 frames, 4.0 ms |
| REAPER's reported latency at 32 | 0.7/0.8 ms (wrong) | 2.2/1.6 ms (2 frames under the real figure) |

At 96 kHz, buffer 64 measured 227 frames (2.4 ms), clean. Details are in
[Low latency](low-latency.md).

## Known issues

- **Switching 96 kHz → 48 kHz can leave the inputs silent.**
  - Seen once: the clock took more than 0.5 s to re-lock. From then on the input strips passed
    audio at 96 kHz but not at 48, which also affected the Console's direct monitoring.
  - Rebuilding the strips and restarting the daemon didn't help. The way back is a cold start
    (an Apollo power cycle with the driver loaded).
  - Under investigation.
- **96 kHz with a buffer of 32** (`period_irq_floor_us=250`) runs, but glitches about once every
  3 seconds.
- **Static on all audio after a glitch**, often right after starting REAPER and pressing play.
  Cleared by arming a track. See
  [Low latency: static on everything after a glitch](low-latency.md#static-on-everything-after-a-glitch).
