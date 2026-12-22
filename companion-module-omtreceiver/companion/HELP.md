## OMT Receiver (Apple TV)

Control the **OMT Receiver** tvOS clean-feed program bus from Bitfocus Companion (5.1+ / Module API 2.2).

### Setup

1. Launch **OMT Receiver** on your Apple TV and open the main panel (press **Back** while on air or in Black if the panel is hidden).
2. Note the **Companion control** IP address and port displayed in the panel footer (default TCP port `6490`).
3. Enter that host/IP and port in the Companion connection configuration.

### Trust Model

The tvOS control server listens on the local network **without authentication** while OMT Receiver is in the foreground. Any host on the same studio LAN can cut sources, cut to black, or disconnect the program bus. Use this module only on trusted studio networks.

### Program Bus Blank-Black & Off-Air States

- **Holding (`holding`)**: Entered automatically on source loss. Outputs clean blank black with no overlays, keeps the Apple TV awake, and retries the same source automatically until it returns.
- **Black (`black`)**: Intentional clean-feed park with no source. Clears program tally on the active source, outputs clean blank black with no overlays, keeps the Apple TV awake, and does not auto-retry.
- **Disconnect / Off Air (`offAir`)**: Idle/setup state. Clears program tally, stops reception, reveals the main panel UI on screen, and allows the Apple TV to sleep when no Companion control client is connected (while Companion is connected over SSE, the Apple TV stays awake to accept remote cuts).

### Actions

- **Cut to OMT Source (`cut_source`)**: Cuts the program bus to a discovered OMT source name/ID, or a custom value.
  - Note: Supplying a `host:port` or `omt://host:port` string connects directly to that address instead of returning `404 Not Found`.
  - Re-cutting the source already on air is a no-op and leaves the stream undisturbed.
  - Cutting an unknown source name returns `404 Not Found` and leaves the current program source untouched.
- **Cut to Black (`cut_black`)**: Parks the program bus on clean blank black (`POST /api/v1/black`), clearing program tally and keeping the Apple TV awake without showing the main panel UI.
- **Disconnect (`disconnect`)**: Takes the program bus off air (`POST /api/v1/disconnect`), clearing program tally and revealing the main panel UI (allows Apple TV sleep once no Companion control client is connected).
- **Set Audio Mute (`set_mute`)**: Toggles, mutes, or unmutes audio output (`POST /api/v1/mute`).

### Feedbacks

- **Program Source Active (`program_source`)**: Lights broadcast red (`#DC2626`, white text) when the selected source is active on the program bus (`onAir`, and by default `connecting` and `holding`; stays off during `suspended`). Uncheck **Include connecting state** to turn off while connecting, or uncheck **Include holding state** to turn off during source-loss hold. Generated source presets configure this as `onAir`-only and stack the separate `connecting`, `holding`, and `suspended` feedbacks.
- **Program Source Connecting (`program_connecting`)**: Lights royal blue (`#1D4ED8`, white text) while the program bus is connecting to a source. Leave **Source** empty (`(Any source)`) to match any connecting source, or select/enter a source to scope it.
- **Program Bus Holding (`program_holding`)**: Lights amber (`#D97706`, white text) when the program bus is holding on blank black while reconnecting. Leave **Source** empty (`(Any source)`) to light on any holding source, or select/enter a source to scope the feedback (generated source presets scope this automatically to their own source).
- **Program Source Suspended (`program_suspended`)**: Lights purple (`#6D28D9`, white text) when the program bus is suspended (backgrounded, audio-interrupted, or waiting for manual resume). Leave **Source** empty (`(Any source)`) to match any suspended source, or select/enter a source to scope it.
- **Program Bus Black (`program_black`)**: Lights broadcast red (`#DC2626`, white text) when the program bus is intentionally parked on clean black (`state === 'black'`).
- **Program Bus Off Air (`program_off_air`)**: Lights slate (`#475569`, white text) when the program bus is off air (`state === 'offAir'`).
- **Audio Muted (`audio_muted`)**: Lights red (`#DC2626`, white text) when audio output is muted.

Generated source presets stack four non-overlapping tallies over dark charcoal (`#1E1E1E`): royal blue (`#1D4ED8`) while `connecting`, broadcast red (`#DC2626`) when `onAir`, amber (`#D97706`) when `holding`, and purple (`#6D28D9`) when `suspended`.

### Variables

- `$(omtreceiver:program_state)` — Current state (`offAir`, `black`, `connecting`, `onAir`, `holding`, `suspended`).
- `$(omtreceiver:program_source)` — Name of the active program bus source (empty when off air or black).
- `$(omtreceiver:hold_reason)` — Hold or suspend reason message, if any.
- `$(omtreceiver:audio_muted)` — Whether audio output is currently muted (`true` / `false`).

### Packaging Note

This module targets Bitfocus Companion 5.1+ (`@companion-module/base` `^2.2.1`, Module API `2.2.0`, `node22`, native ESM). If you package this module using `@companion-module/tools`, that build tool automatically overwrites `runtime.apiVersion` in `companion/manifest.json` from the installed `@companion-module/base` version.
