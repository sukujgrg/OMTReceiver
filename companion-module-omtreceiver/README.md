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

## Release on GitHub

1. Bump `"version"` in `package.json` and `companion/manifest.json` (e.g. `1.0.0`), and sync `package-lock.json` (`npm install --package-lock-only`).
2. Commit the change, then tag and push:
   ```bash
   git tag companion-v1.0.0
   git push origin companion-v1.0.0
   ```
3. The `Release Companion Module` workflow verifies that the tag is valid semver and matches `package.json`, `package-lock.json`, and `companion/manifest.json`, runs the unit tests, builds `omtreceiver-<version>.tgz`, and publishes a GitHub Release with it attached.

## Install in Companion

- **Import package**: Download the latest `omtreceiver-*.tgz` from [GitHub Releases](https://github.com/sukujgrg/OMTReceiver/releases/latest) (or build it locally with `make package`), then open the Companion Web UI → **Modules → Import module package** and select the `.tgz`.
- **Developer mode**: Run `npm install`, then in the Companion Desktop Launcher (**Settings → Developer modules path**) point to the parent folder containing `companion-module-omtreceiver`.

## Configure

Add the **OMT Receiver (Apple TV)** connection and enter the Apple TV's IP address and port (default `6490`) shown under `Control API:` in the tvOS main panel footer.

- **Actions**: `Cut to OMT Source`, `Cut to Black`, `Disconnect Program Bus`, `Set Audio Mute`
- **Feedbacks**: `Program Source Active`, `Program Source Connecting`, `Program Bus Holding`, `Program Source Suspended` (each any source or scoped per source), `Program Bus Black`, `Program Bus Off Air`, `Audio Muted`
- **Variables**: `program_state`, `program_source`, `hold_reason`, `audio_muted`

> **Note:** The tvOS control server is unauthenticated on the local LAN while OMT Receiver is in the foreground. Use only on trusted studio networks.
