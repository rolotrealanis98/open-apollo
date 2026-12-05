# Low latency

How to get the shortest stable round trip from an Apollo on Linux: for tracking through amp
sims, playing virtual instruments, or anything else you hear while you play it.

## What to expect

Measured with a cable from Line Out 3 to Input 1 of an Apollo Twin X (Gen 1, Thunderbolt),
through PipeWire's JACK layer (the way REAPER and other JACK DAWs record):

| Rate | Buffer | Round trip | Reported to the DAW | 20 s loop test |
|---|---|---|---|---|
| 48 kHz | 64 | 255 frames, 5.3 ms | 253 frames | clean |
| 48 kHz | 32 | 191 frames, 4.0 ms | 189 frames | clean |
| 96 kHz | 64 | 227 frames, 2.4 ms | 225 frames | clean |
| 96 kHz | 32 | 164 frames, 1.7 ms | — | glitches (7 in 20 s) |

- About 125 frames of each round trip at 48 kHz are the Apollo itself: converters, the DSP's
  64-sample block, and the input strip. The rest is two buffers.
- At 96 kHz the Apollo's part takes half the time. Plug-ins then process twice as many samples
  in the same time, so leave more headroom.
- Before the fixes described here, the same loop measured 455 frames (9.5 ms) at 64, while REAPER
  claimed 1.4 ms.

## Settings

### Driver options

In a file in `/etc/modprobe.d/`, for example `open-apollo-latency.conf`. Power-cycle the Apollo
with the driver loaded for `input_strips` to take effect.

```
options ua_apollo input_strips=1 period_irq=1 period_irq_floor_us=500
```

- **`input_strips=1`**: the driver builds the Console's input strips. On a Linux cold start the
  analog inputs reach recording, monitoring and the meters only through them.
- **`period_irq=1`**: the Apollo's own timer interrupt wakes PipeWire at each period, instead of
  a 1 ms kernel timer. Buffers below 128 needed it on the machine above.
- **`period_irq_floor_us=500`**: the timer may fire every 0.5 ms, which allows buffers of 32 at
  44.1/48 kHz and of 64 at 88.2/96 kHz.
  - The default, 1000, keeps it to once a millisecond: 64 at 48 kHz, 128 at 96.
  - 250 allows 32 at 96 kHz, which wasn't stable in the test above.

The driver refuses a buffer its wakeups can't keep up with at the current rate. The Console's
Buffer Size menu offers only the sizes the driver can run, and changes the list when the rate
changes.

### Input Delay Compensation

Console: Settings, Hardware. It delays every input on its way to the record channels by Off 0,
Short 100, Medium 200, Medium-Long 300 or Long 1000 samples. That keeps inputs lined up when a UAD
plug-in with latency is inserted on one of them in the Console. The delay is real latency on
every input, and it counts in the round trip.

- **Leave it Off** unless you insert UAD plug-ins with latency in the Console. Off is the default.
- With `input_strips=1` the driver builds the strips with it (`input_delay_comp`). Changing it in
  the Console rebuilds the strips, with a short gap in the inputs.
- Virtual inputs are compensated by at most 208 samples.
- The daemon may change it through the udev rule `70-ua-apollo-access.rules` (audio group). By
  hand: `echo 200 | sudo tee /sys/module/ua_apollo/parameters/input_delay_comp`.

### Buffer size and PipeWire

- **The Console's Buffer Size sets PipeWire's `clock.force-quantum`**, the buffer for everything
  on the graph. It overrides what an application asks for, such as `pw-jack -p 128 reaper`.
  Release it with `pw-metadata -n settings 0 clock.force-quantum 0`.
- **A PipeWire restart clears it.** Choose the buffer size in the Console again afterwards.

### Reported latency

The mixer daemon gives PipeWire the Apollo's own latency for the model, rate and Input Delay
Compensation. PipeWire adds the buffers and passes the total to JACK clients, so a DAW's
recording offset matches the real round trip (2 frames under it in the measurements above). The
daemon sets it again after a PipeWire restart.

- REAPER shows it in Preferences, Audio, Device: at 32 and 48 kHz about 2.2/1.6 ms (in/out).
  Without the daemon it would show 0.7/0.8.
- Check it on the nodes with `pw-cli e <Apollo node> ProcessLatency`.

## Graphics: keep frames off the second GPU

On a machine with an iGPU and a discrete card (here a Radeon iGPU and an NVIDIA RTX 3090), how
the desktop is drawn can cause audio glitches that look exactly like driver problems. Copying
frames between GPUs stalls the whole machine for about 0.2 ms each time.

1. **Plug every monitor into the iGPU when the desktop runs on the iGPU.**
   - A common setup keeps the NVIDIA card's VRAM free for compute: the desktop renders on the
     iGPU and the NVIDIA driver stays out of the compositor. For example
     `~/.config/environment.d/kwin-igpu.conf` for KDE:

     ```
     KWIN_DRM_DEVICES=/dev/dri/card2:/dev/dri/card1
     __EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json
     __GLX_VENDOR_LIBRARY_NAME=mesa
     ```

     The card numbers depend on the machine: `ls -l /sys/class/drm/card*/device/driver`.
   - In that setup, a monitor on the NVIDIA card gets every frame copied across, 50-100 times a
     second. At a buffer of 64 that gave 436 xruns in 20 s, and 0 with that monitor off.
   - Changing the refresh rate, CPU C-states, IRQ priority or GPU power levels didn't help.
   - Games and compute can still use the discrete card per application (`prime-run`).
2. **Run the mixer console (`uaconsole`) on the iGPU.**
   - It asks for the high-performance GPU, so it renders on the discrete card and every frame
     crosses over.
   - On the machine above that gave 8-16 audible glitches a second, on a 1/30 s grid (its meter
     redraws), with no xrun counted anywhere.
   - Start it on the iGPU's Vulkan driver, in `~/.local/share/applications/uaconsole.desktop`:

     ```
     Exec=env VK_DRIVER_FILES=/usr/share/vulkan/icd.d/radeon_icd.json /home/<you>/.local/bin/uaconsole --writes
     ```

     Use `intel_icd.x86_64.json` for an Intel iGPU.
3. **Check what is on the discrete card.** `nvidia-smi` lists its processes. Your own
   compositor and Xwayland holding a few MB there is normal. An application drawing to your
   desktop from it is not.

## Desktop audio

- **PulseAudio clients** (browsers, VLC) starting or seeking used to stall the graph and make
  the Apollo xrun. The installer adds
  `/etc/pipewire/pipewire-pulse.conf.d/51-apollo-async-pulse-streams.conf` (`node.async = true`),
  which stops that. Desktop audio then trails by one buffer.
- **A second user logged in** runs its own PipeWire and mixer daemon. The installer limits the
  daemon to the installing user (`ConditionUser=`).

## REAPER

- **Turn off live FX multiprocessing** (Preferences, Audio, Buffering) for small buffers. At 64,
  xruns went from about 700 to about 140 per 30 s with a heavy amp sim through yabridge.
- **Recording offset**: leave REAPER's own output and input offsets at 0. The reported latency
  above lines recordings up.

## Measuring your own round trip

- Connect a cable from a line output to a line input, play a click through it, and measure the
  distance between what is played and what comes back.
- `tools/virtual-insert-roundtrip.py` measures the Virtual path (no cable).
- **Unplug the cable when you're done**, or mute that input in the Console. Otherwise anything
  sent to that output (a metronome routed to all outputs, say) comes back on the input a few
  milliseconds later: an echo, or a feedback loop if the input is monitored.

## Known issues

- **Switching 96 kHz → 48 kHz once left the inputs silent at 48 kHz.**
  - The clock took more than 0.5 s to re-lock. Afterwards the input strips passed audio at
    96 kHz but not at 48.
  - A cold start (an Apollo power cycle with the driver loaded) brings them back. Under
    investigation.
- **96 kHz with a buffer of 32 glitches** (see the table).
- **`period_irq=1` is not the default yet.**

See also: [Apollo Twin X Gen 1 on CachyOS](twin-x-gen1-cachyos.md), the setup notes these
measurements come from.
