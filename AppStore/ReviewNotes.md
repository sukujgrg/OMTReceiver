# App Review notes — draft

OMT Receiver is an independent receiver for the published Open Media Transport
protocol. It requires an OMT source on a network reachable by the Apple TV. It
has no accounts, subscriptions, purchase flow or supplied content. No sign-in
credentials are needed, and all app controls work with the Siri Remote.
Tested on Apple TV running tvOS 26.6.1 (23L781).

## Reproduce reception

1. Start a compatible sender on another computer on the same reachable network.
   Public sender tools are listed at
   https://github.com/openmediatransport/.github/blob/main/DOWNLOADS.md .
2. Use progressive SDR 1920×1080, 8-bit, initially 30 fps, with stereo audio.
3. Launch OMT Receiver, allow local-network access if prompted, and select the
   sender in Sources. If Bonjour is unavailable, use Enter Address with that
   sender's actual `omt://HOST:PORT`; no developer-specific address is needed.
4. The source appears full screen as a clean feed with no overlays. Swipe and
   Play/Pause are intentionally ignored on air. Press Back once to open the
   main panel for switching sources, mute, quality, statistics, Reconnect, and
   Disconnect. Choose Full Screen to return to the clean feed, or press Back
   again from the main panel to leave the app to the Home Screen.
5. Non-video states are distinct: if the active sender stops while on air, the
   output enters Holding (clean black, Apple TV stays awake, auto-retries the
   same source); choosing Black parks the clean feed on blank black with no
   source and keeps the Apple TV awake; choosing Disconnect returns to the main
   panel (off air) and allows the Apple TV to sleep when no Control API client
   is connected.
6. While in the foreground, the app also listens on local TCP port 6490 for
   optional studio control (HTTP + SSE Control API for Bitfocus Companion and
   other local controllers on the same LAN); the active address and port are
   shown as Control API in the main panel footer.
7. About opens Getting Started, Privacy Policy and bundled third-party licences.

The app does not provide a hosted stream or connect to a developer backend.
A sender and network access are required to review reception. Before submission,
attach a current physical-device demonstration video and explain how to obtain
any sender resource needed by App Review. Do not submit private LAN addresses,
credentials, an inaccessible private-repository link or a nonexistent demo URL.

Build 3 accepts the official OBS plugin's unspecified display-aspect field and
uses the validated image dimensions to infer square pixels. Build 4 also accepts
interlaced 8-bit SDR VMX at 480, 576 and 1080 lines and converts it for progressive
display. The default field order is top-first; playback controls offer bottom-first
and reconnect the same source when changed. Spatial interpolation can soften fine
vertical detail. At up to 30 complete field pairs per second both fields are
presented; higher pair rates use the first field to keep output within 60 fps.

The implementation accepts up to 1080p60. Build 2 passed a 30.33-minute
instrumented screening run at 1080p SDR 60 Hz HDMI output and recovered from
controlled video-delay and source-restart faults. A separate post-repair
operator spot check confirmed smooth picture and clean audio. This is one
SDK-generated pattern, not a general production qualification. 4K HDMI scaling
does not enable 4K input decoding.

Copy the final review contact details from the private Submission.local.json into
App Store Connect. Review and replace this draft before submitting.
