# OMT Receiver (Apple TV) — Bitfocus Companion Module

Control the **OMT Receiver** tvOS clean-feed program bus over the local network (HTTP + SSE on TCP port `6490`).

## Requirements

- **Bitfocus Companion 5.1+** (Module API `2.2.0` / `@companion-module/base` `^2.2.1` / `node22`)
- **Node.js 22+** (when building the `.tgz` locally or loading via Developer modules path)

## Build `.tgz` Package

```bash
cd companion-module-omtreceiver
make package
```

This installs dependencies (if needed) and runs `@companion-module/tools` (`companion-module-build`) to create `omtreceiver-<version>.tgz`. Run `make clean` to remove generated archives.

## Install in Companion

- **Import package**: Open the Companion Web UI → **Modules → Import module package** and select the generated `.tgz`.
- **Developer mode**: Run `npm install`, then in the Companion Desktop Launcher (**Settings → Developer modules path**) point to the parent folder containing `companion-module-omtreceiver`.

## Configure

Add the **OMT Receiver (Apple TV)** connection and enter the Apple TV's IP address and control port (default `6490`) shown in the tvOS main panel footer.

- **Actions**: `Cut to OMT Source`, `Cut to Black`, `Disconnect Program Bus`, `Set Audio Mute`
- **Feedbacks**: `Program Source Active`, `Program Bus Holding` (any source or scoped per source), `Program Bus Black`, `Audio Muted`
- **Variables**: `program_state`, `program_source`, `hold_reason`, `audio_muted`

> **Note:** The tvOS control server is unauthenticated on the local LAN while OMT Receiver is in the foreground. Use only on trusted studio networks.
