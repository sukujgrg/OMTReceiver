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
- **Disconnect / Off Air (`offAir`)**: Idle/setup state. Clears program tally, stops reception, reveals the main panel UI on screen, and allows the Apple TV to sleep.

### Actions

- **Cut to OMT Source (`cut_source`)**: Cuts the program bus to a discovered OMT source name/ID, or a custom value.
  - Note: Supplying a `host:port` or `omt://host:port` string connects directly to that address instead of returning `404 Not Found`.
  - Re-cutting the source already on air is a no-op and leaves the stream undisturbed.
  - Cutting an unknown source name returns `404 Not Found` and leaves the current program source untouched.
- **Cut to Black (`cut_black`)**: Parks the program bus on clean blank black (`POST /api/v1/black`), clearing program tally and keeping the Apple TV awake without showing the main panel UI.
- **Disconnect (`disconnect`)**: Takes the program bus off air (`POST /api/v1/disconnect`), clearing program tally, revealing the main panel UI, and allowing Apple TV sleep.
- **Set Audio Mute (`set_mute`)**: Toggles, mutes, or unmutes audio output (`POST /api/v1/mute`).

### Feedbacks

- **Program Source Active (`program_source`)**: Lights red (`#FF0000`, white text) when the selected source is active on the program bus (`connecting`, `onAir`, and by default `holding`; uncheck **Include holding state** to turn off during source-loss hold).
- **Program Bus Holding (`program_holding`)**: Lights amber (`#D97706`) when the program bus is holding on blank black while reconnecting. Leave **Source** empty (`(Any source)`) to light on any holding source, or select/enter a source to scope the feedback (generated source presets scope this automatically to their own source).
- **Program Bus Black (`program_black`)**: Lights red (`#FF0000`, white text) when the program bus is intentionally parked on clean black (`state === 'black'`).
- **Audio Muted (`audio_muted`)**: Lights red (`#DC2626`, white text) when audio output is muted.

### Variables

- `$(omtreceiver:program_state)` — Current state (`offAir`, `black`, `connecting`, `onAir`, `holding`, `suspended`).
- `$(omtreceiver:program_source)` — Name of the active program bus source (empty when off air or black).
- `$(omtreceiver:hold_reason)` — Hold or suspend reason message, if any.
- `$(omtreceiver:audio_muted)` — Whether audio output is currently muted (`true` / `false`).

### Packaging Note

This module targets Bitfocus Companion 5.1+ (`@companion-module/base` `^2.2.1`, Module API `2.2.0`, `node22`, native ESM). If you package this module using `@companion-module/tools`, that build tool automatically overwrites `runtime.apiVersion` in `companion/manifest.json` from the installed `@companion-module/base` version.
