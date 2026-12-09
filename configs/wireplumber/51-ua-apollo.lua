-- WirePlumber 0.4.x rules for Universal Audio Apollo interfaces
-- Deploy to: /etc/wireplumber/main.lua.d/51-ua-apollo.lua
--
-- NOTE: The pro-audio profile must be set via wpctl after PipeWire starts,
-- because WirePlumber explicitly excludes pro-audio from auto-selection.
-- The apollo-init.sh script handles this.

-- Node properties for Apollo output/input nodes
table.insert(alsa_monitor.rules, {
  matches = {
    {
      { "node.name", "matches", "alsa_output.*" },
      { "alsa.driver_name", "equals", "ua_apollo" },
    },
    {
      { "node.name", "matches", "alsa_input.*" },
      { "alsa.driver_name", "equals", "ua_apollo" },
    },
  },
  apply_properties = {
    -- Driver uses copy callbacks (no mmap support)
    ["api.alsa.disable-mmap"]           = true,

    -- Keep device open to avoid repeated open/close cycles
    -- (Apollo firmware can be sensitive to transport resets)
    ["session.suspend-timeout-seconds"]  = 0,

    -- Force S32_LE format (native Apollo format)
    ["audio.format"]                     = "S32LE",

    -- Rates the node may run at.  The graph rate (48 kHz unless
    -- clock.force-rate says otherwise, e.g. a Console sample-rate change
    -- through the mixer daemon) picks one; pinning audio.rate here would
    -- keep the Apollo at 48 kHz.
    ["audio.allowed-rates"]              = "[ 44100 48000 88200 96000 176400 192000 ]",

    -- Playback and capture share one clock: schedule both nodes together,
    -- so a rate change moves them at once instead of the two re-preparing
    -- at different rates in a loop
    ["node.group"]                       = "ua-apollo",

    -- Use software volume — don't touch the Apollo hardware monitor level.
    ["api.alsa.soft-mixer"]              = true,

    -- Node descriptions for Sound Settings UI
    ["node.nick"]                        = "Apollo",
  },
})

-- Latency the nodes add on top of what ALSA reports (PipeWire
-- latency.internal.*, pipewire-props(7)): only what the driver knows
-- (parity/12 L01/L05), until the mixer daemon starts.  The daemon then sets
-- each node's ProcessLatency to the model's whole device latency
-- (converters, DSP block, Input Delay Compensation; pipewire_state.
-- sync_latency), which a loopback on an Apollo Twin X matches to 2 frames,
-- and puts it back after a PipeWire restart.  Either way it changes only the
-- latency PipeWire reports to its clients (JACK port latency, a DAW's
-- recording offset, pw-top), never the audio.  ALSA reports the numbers below
-- as snd_pcm_runtime.delay (module parameter report_delay); see
-- /proc/asound/cardN/clock.
--   playback: the FRAME_CFG safety offset: 8 frames at 44.1/48 kHz, 16 at
--             88.2/96, 32 at 176.4/192 = 166.7 us in every band.  The DAC
--             latency is not known yet and is not included.
--   capture:  the Apollo x4 ADC latency: 4.8 frames at 44.1/48 kHz down to
--             4.4 at 192 kHz, 5 samples at the node rate.
table.insert(alsa_monitor.rules, {
  matches = {
    {
      { "node.name", "matches", "alsa_output.*" },
      { "alsa.driver_name", "equals", "ua_apollo" },
    },
  },
  apply_properties = {
    ["latency.internal.ns"]              = 166667,
  },
})

table.insert(alsa_monitor.rules, {
  matches = {
    {
      { "node.name", "matches", "alsa_input.*" },
      { "alsa.driver_name", "equals", "ua_apollo" },
    },
  },
  apply_properties = {
    ["latency.internal.rate"]            = 5,
  },
})
