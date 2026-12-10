# ezcap-mac (app)

A Mac app for the **ezcap401 (GameDock Extreme Pro)**: check and change the
card's settings, with an explanation next to each one, and see its video at the
full rate.

| Pane | What it does |
|---|---|
| Overview | Firmware, USB link, HDMI input (mode, colour format, pixel clock, HDR), the EDID the source sees, and advice |
| USB Link | The card's force-speed setting (Automatic / USB 2 / 10 Gb/s); waits for it to reconnect and reports the speed |
| EDID | The live EDID, presets built from the card's Default EDID, the 7 built-in tables, custom files, hot-plug, keep-after-replug |
| Video Formats | Every USB format, including the ones macOS hides (RGB24, P010), with bandwidth; Preview and Measure buttons |
| Preview | Live video through macOS or raw through the helper, with fps, latency and MB/s |
| Recommended Setups | One click: EDID plus capture mode for common setups |
| Help | What every term means |
| Diagnostics | Background helper, firmware safety switch, read-only probe, log, report |

Changes are only allowed on tested firmware (2422.02.02.01) unless you allow
them in Diagnostics. EDIDs are loaded into the card's memory; its flash is never
written.

## Screenshots

| Overview | USB Link |
|---|---|
| ![Overview](../screenshots/overview.png) | ![USB Link](../screenshots/usb-link.png) |
| **EDID** | **Video Formats** |
| ![EDID](../screenshots/edid.png) | ![Video Formats](../screenshots/video-formats.png) |
| **Preview** (raw RGB24 at 1440p: 90 fps, full colour) | **Recommended Setups** |
| ![Preview](../screenshots/preview.png) | ![Recommended Setups](../screenshots/recommended-setups.png) |
| **Help** | **Diagnostics** |
| ![Help](../screenshots/help.png) | ![Diagnostics](../screenshots/diagnostics.png) |

## Parts

- `EzcapKit/`: the card protocol, EDID decoding and presets, USB format parsing.
  Unit tested (`swift test`), including presets checked byte for byte against
  `edid/make-novrr.py`.
- `EzcapMac/`: the SwiftUI app.
- `Helper/`: the launchd job for the capture helper, built from `../ezcap-uvc.c`.
  Registered with SMAppService, launchd starts it when the app connects, so raw
  capture needs no password after a one-time approval. Until it's approved, the
  app starts a one-off helper with an administrator prompt.

## Build

Needs Xcode signed in to an Apple Developer account (Xcode › Settings ›
Accounts), XcodeGen and libusb. Put your team ID in `app/.team` (or set
`DEVELOPMENT_TEAM`); it's the OU field of your Apple Development certificate:

```sh
brew install xcodegen libusb
echo YOURTEAMID > app/.team
sh app/scripts/build-app.sh install   # build, and copy to /Applications
sh app/scripts/build-dmg.sh           # build a drag-to-install DMG in app/build/
```

The app is signed for development, so it runs on Macs registered in that
account. Sharing builds with other people needs a Developer ID certificate and
notarization. The bundle IDs (`com.alex0com.ezcap-mac…`) belong to one account;
to build under your own account, change them in `project.yml`, `Info.plist`,
`Helper/` and the app's constants.

First run: Diagnostics › Install Helper, then allow it in System Settings ›
General › Login Items & Extensions, so raw capture doesn't ask for a password.

Other apps (OBS, Zoom, KVM apps) use the card through macOS as “ezcap
GameDock Extreme Pro”. While raw capture runs in ezcap-mac, they lose it.

Quit other apps that control the card (ezcap-mac CLI, KVM Serial) while using
this one: the card has one command mailbox.
