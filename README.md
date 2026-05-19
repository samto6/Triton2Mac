# Triton2Mac

> Use a Valve Steam Controller (2026) on macOS as a virtual DualSense
> gamepad for Steam, SDL3, browsers, and native
> apps that use Apple's Game Controller framework.

![Triton2Mac Gamepad view showing live DualSense input from a Steam Controller](.github/assets/gamepad.png)

[![CI](https://github.com/samto6/Triton2Mac/actions/workflows/ci.yml/badge.svg)](https://github.com/samto6/Triton2Mac/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Platform: macOS 13+](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey)

## What is Triton2Mac?

Triton2Mac is a macOS app, user-space daemon, and DriverKit system extension
for the 2026 Valve Steam Controller, also known by the codename "Triton". It
reads the controller over USB or Valve's Puck 2.4 GHz dongle and publishes
a virtual DualSense-compatible gamepad that games and controller APIs already
understand.

## Release status

Triton2Mac v1.0.0 is a developer-facing source-build release. It is intended
for developers and advanced users who are comfortable building, signing, and
approving macOS DriverKit system extensions.

- Wired USB and Valve's Puck 2.4 GHz dongle are supported.
- Bluetooth LE is not supported yet.
- There is no notarized drag-and-drop app yet.
- Building and installing the DriverKit extension requires a paid Apple
  Developer Program membership.

## Features

- **Virtual DualSense output.** Games see a DualSense-compatible controller
  rather than a keyboard, mouse, or generic HID device.
- **Controller input.** Face buttons, dpad, shoulders, analog triggers,
  sticks, stick clicks, Steam, View, Menu, and paddles are mapped. The
  current fixed paddle bindings map L4/R4 to L3/R3 stick clicks, L5 to
  View/Share, and R5 to the DualSense touchpad click.
- **Motion input.** Gyro and accelerometer data are exposed using the
  DualSense motion layout.
- **Rumble.** Game-driven rumble is forwarded to the controller, with a
  user-side intensity slider and Test Vibration button.
- **Telemetry UI.** The app shows controller presence, battery percentage,
  voltage, temperature, packet counts, live gamepad state, trackpad touches,
  and IMU motion.
- **No Accessibility permission for game input.** Input flows through a
  DriverKit HID device, not `CGEventPost`.

<img src=".github/assets/gyro.png" alt="Gyro view: live 3D orientation, gyroscope and accelerometer telemetry" width="600">

## Hardware support

| Transport | PID | Status |
| --- | --- | --- |
| Wired USB | `0x1302` | Supported |
| Puck 2.4 GHz dongle | `0x1304` | Supported |
| Bluetooth LE | `0x1303` | Not supported |

VID across all three transports is `0x28DE` (Valve).

## Requirements

### To run

- macOS 13 or up. The bundled DriverKit extension targets DriverKit 22.0,
  which corresponds to macOS 13.
- A Steam Controller (2026) connected by wired USB or Valve's Puck 2.4 GHz
  dongle.

### To build from source

- Xcode 26.0 or newer, with a DriverKit SDK available through
  `xcrun --sdk driverkit --show-sdk-path`.
- CMake 3.15 or newer.
- A paid Apple Developer Program membership for DriverKit signing.

### Tested configurations

v1.0.0 was only runtime-tested on macOS 26.x, with the wired USB and Puck
2.4 GHz transports. The dext uses baseline DriverKit APIs and builds cleanly
for macOS 13+, so macOS 13, 14, and 15 should also work — but they have not
been verified on hardware yet. Reports from those versions are welcome.

## Quick start

```bash
git clone https://github.com/samto6/Triton2Mac.git
cd Triton2Mac

export DEVELOPMENT_TEAM=YOURTEAMID
export CODE_SIGN_IDENTITY=YOURCERTSHA1

# Most local builders need this for local DriverKit access.
# Do not redistribute builds made with this broad development entitlement.
export TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1

./build_all.sh
sudo rm -rf /Applications/Triton2Mac.app
sudo ditto build/Triton2Mac.app /Applications/Triton2Mac.app
open /Applications/Triton2Mac.app
```

Approve the system extension in **System Settings -> Privacy & Security**,
then plug in the controller.

After approval, Steam, SDL3, browsers, and native
apps that use Apple's Game Controller framework should see a
DualSense-compatible gamepad.

## Install

### 1. Configure signing

Set your 10-character Apple Developer Team ID and the SHA-1 of your Apple
Development certificate:

```bash
export DEVELOPMENT_TEAM=YOURTEAMID
export CODE_SIGN_IDENTITY=YOURCERTSHA1
```

Useful ways to find those values:

```bash
defaults read com.apple.dt.Xcode IDEProvisioningTeamManagerLastSelectedTeamID
security find-identity -v -p codesigning
```

### 2. Understand the signing model

DriverKit system extensions must be signed with an Apple Developer Program
team. Triton2Mac uses bundle identifiers under `com.samto6.Triton2Mac.*` and
ships from source pending Apple's approval of the production DriverKit
entitlements needed for a notarized binary release.

The default build is the stricter production-style configuration. It signs
the helper with `com.apple.developer.driverkit.userclient-access`, which
requires Apple approval for your team and helper bundle ID.

Most local builders do not have that approval. For local development without
it, set:

```bash
export TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1
```

That mode is useful for building and testing on your own Mac. Do not
redistribute builds made with the broad local-development entitlement.

### 3. Build

```bash
./build_all.sh
```

The built app lands at `build/Triton2Mac.app`.

### 4. Install and approve the extension

```bash
sudo rm -rf /Applications/Triton2Mac.app
sudo ditto build/Triton2Mac.app /Applications/Triton2Mac.app
open /Applications/Triton2Mac.app
```

When macOS prompts for system extension approval, open **System Settings ->
Privacy & Security** and allow the Triton2Mac driver extension. Relaunch the
app after approval.

Confirm the extension is active:

```bash
systemextensionsctl list | grep Triton2Mac
```

You should see `com.samto6.Triton2Mac.driver` marked `[activated enabled]`.

### 5. Connect the controller

Plug in over USB or through Valve's Puck dongle. The **Controllers** tab
should show a Steam Controller with live battery and packet data. Use the
**Gamepad** and **Gyro** tabs to verify input.

## Troubleshooting

**Build failed: signing requires a development team.**
Export `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY`, then rebuild.

**The app opens, but the controller does not register.**
Check that the extension is approved and active:

```bash
systemextensionsctl list | grep triton
```

Then check the daemon log:

```bash
tail -f ~/Library/Logs/Triton2Mac/triton2macd.log
```

Look for `device pid=0x1302 connected` for USB or
`device pid=0x1304 connected` for the Puck dongle.

For wired USB on macOS, a healthy match may be logged as interface `0` with
`usagePage=0x1 usage=0x2`; that is the controller protocol surface even
though it looks like a Generic Desktop Mouse collection.

**The Puck dongle logs `kIOReturnNotPermitted`.**
macOS may require Input Monitoring permission for the helper because the Puck
exposes controller slots as mouse-class HID interfaces. Open **System
Settings -> Privacy & Security -> Input Monitoring**, add
`/Applications/Triton2Mac.app/Contents/Helpers/Triton2MacDaemon.app`, enable
it, and relaunch Triton2Mac.

**A browser gamepad tester shows buttons but no gyro.**
That is expected for many W3C Gamepad API testers on macOS. Test motion in
Steam Big Picture, SDL3's `testcontroller`, or a WebHID-based DualSense
tester such as [`ds.daidr.me`](https://ds.daidr.me).

**An extension upgrade gets stuck after rebuilding.**
Quit Triton2Mac and check `systemextensionsctl list`. If the old extension is
stuck in `[terminating for upgrade via delegate]`, find the running process
with `pgrep -fl Triton2Mac.driver` and terminate that specific PID, then
relaunch the app.

**Deactivate says the driver must be synced or a reboot is required.**
The loaded DriverKit extension can lag behind the dext currently bundled in
`/Applications/Triton2Mac.app`, especially after repeated local rebuilds. The
Settings-tab **Deactivate** button replaces the loaded extension with the
bundled build first, then deactivates it. If macOS reports that replacement
will complete after reboot, reboot, relaunch Triton2Mac, and click
**Deactivate** again.

## Known limitations

- Bluetooth LE transport is not implemented.
- Trackpads currently surface raw X/Y and touch state only.
- Paddle re-binding is not implemented.
- DriverKit entitlements are pending Apple approval. Until they are granted,
  builds are signed with an Apple Development certificate and require a paid
  Apple Developer Program membership to compile. A notarized binary release
  ships once the production entitlements are approved. See [Install](#install)
  for signing details.

Likely future areas include Bluetooth LE transport, notarized binary
distribution, configurable trackpads, paddle bindings, per-app profiles, and
richer gyro modes. These are not committed release timelines.

## How it works

Triton2Mac has three pieces:

- `triton2mac`, a user-space daemon that reads Steam Controller HID reports,
  decodes controller state, and forwards rumble commands.
- `com.samto6.Triton2Mac.driver`, a DriverKit system extension that publishes
  a virtual DualSense-compatible HID gamepad.
- `Triton2Mac.app`, a SwiftUI app that manages the daemon, installs the
  extension, and shows live controller telemetry.

The controller protocol work follows SDL3's
[`SDL_hidapi_steam_triton.c`](https://github.com/libsdl-org/SDL/blob/main/src/joystick/hidapi/SDL_hidapi_steam_triton.c).
Triton2Mac is forked from
[OZORDI/JoyCon2Mac](https://github.com/OZORDI/JoyCon2Mac); the DriverKit
architecture, app, daemon, and virtual DualSense path build on that foundation,
with additional reference from
[pqrs-org/Karabiner-DriverKit-VirtualHIDDevice](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice).

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for prerequisites and required checks.
The fast decoder test is:

```bash
tools/decodertest/build.sh
tools/decodertest/decodertest
```

For low-level HID report inspection, see
[tools/hidprobe/README.md](tools/hidprobe/README.md).

## Uninstall

Use the app to unload the DriverKit system extension before deleting files:

1. Open `/Applications/Triton2Mac.app`.
2. In **Settings -> Virtual Driver**, click **Deactivate**.
3. If macOS says a reboot is required, reboot, relaunch Triton2Mac, and click
   **Deactivate** again.
4. Confirm the extension no longer appears as active:

   ```bash
   systemextensionsctl list | grep triton
   ```

Then quit Triton2Mac and remove the app and local app data:

```bash
sudo rm -R /Applications/Triton2Mac.app
rm -R ~/Library/Application\ Support/Triton2Mac
```

Do not use `systemextensionsctl uninstall` as the normal uninstall path. On
SIP-enabled macOS it currently reports that the tool cannot perform that
operation.

## Acknowledgments

- [OZORDI/JoyCon2Mac](https://github.com/OZORDI/JoyCon2Mac): the
  architectural base for the app, daemon, DriverKit extension, and virtual
  DualSense compatibility path.
- [libsdl-org/SDL](https://github.com/libsdl-org/SDL): authoritative
  protocol reference for the 2026 Steam Controller.
- [pqrs-org/Karabiner-DriverKit-VirtualHIDDevice](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice):
  reference pattern for virtual HID DriverKit devices.
- [ddeverill/SteamlessController](https://github.com/ddeverill/SteamlessController):
  independent documentation of the 2026 Steam Controller HID protocol
  (Windows/ViGEmBus implementation).

## Trademarks

DualSense is a trademark of Sony Interactive Entertainment. Steam Controller
is a trademark of Valve Corporation. Triton2Mac is not affiliated with,
endorsed by, or sponsored by either company.

## License

[MIT](LICENSE). Third-party notices and upstream attribution are preserved in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
