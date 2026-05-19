# Changelog

## Unreleased

Pre-application gap closure for Apple DriverKit entitlement request.

### Bundle identifiers

- App, daemon, and DriverKit extension renamed to a real reverse-DNS
  domain ahead of registering App IDs at developer.apple.com:
  - `local.triton2mac.app` → `com.samto6.Triton2Mac`
  - `local.triton2mac.daemon` → `com.samto6.Triton2Mac.daemon`
  - `local.triton2mac.driver` → `com.samto6.Triton2Mac.driver`
- Daemon's `userclient-access` entitlement, dext's internal bundle-ID
  gate, dext IIG framework name, daemon IOService match, and the Swift
  installer's `OSSystemExtensionRequest` identifier all updated to the
  new dext bundle ID.
- The Swift dext path lookup retains `local.triton2mac.driver.dext` and
  `VirtualTritonDriver.dext` as fallbacks for in-place upgrades.
- `TRITON2MAC_{APP,DAEMON,DRIVER}_BUNDLE_ID` now fail fast when changed:
  this release path intentionally supports only the fixed `com.samto6`
  identifiers until the plists and runtime DriverKit gates are templated
  together.

### Entitlements

- Strict and local-development dext entitlement files use the HID-family
  DriverKit set: `com.apple.developer.driverkit`,
  `com.apple.developer.driverkit.family.hid.device`,
  `com.apple.developer.driverkit.family.hid.virtual.device`, and
  `com.apple.developer.driverkit.transport.hid`. The dext matches
  `IOUserResources` and publishes a virtual `IOUserHIDDevice`; the helper
  daemon talks to the physical Steam Controller through `IOHIDManager`.

### Build pipeline

- Hardened Runtime is explicitly enabled on the host app, helper daemon, and
  DriverKit extension. `codesign` invocations in `build_all.sh` and
  `build_gui.sh` pass `-o runtime`. Required for notarization.
- New `DISTRIBUTION_SIGN_IDENTITY` env var on `build_all.sh` opts into
  Developer ID signing only when the app, daemon, and dext distribution
  provisioning profile specifiers are also supplied. It refuses to coexist
  with `TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1`.
- `build_all.sh` preserves the Xcode/profile-backed app entitlements when
  re-signing the outer app after embedding the dext.
- `tools/verify_distribution.sh` now parses signed entitlements and embedded
  provisioning profiles structurally. It checks hardened runtime, secure
  timestamps, absence of `get-task-allow`, absence of
  `allow-any-userclient-access`, the HID-family entitlement set on the dext
  (`driverkit`, `family.hid.device`, `family.hid.virtual.device`,
  `transport.hid`), daemon-to-dext `userclient-access`, profile application
  identifiers, Developer ID Application authority, bundle IDs, and strict
  codesign verification.
- New `tools/package_dmg.sh` creates and signs a DMG for direct distribution;
  new `tools/notarize_release.sh` runs the full notarization pipeline —
  submitting a zipped `.app` to `notarytool`, stapling the app, packaging the
  DMG around the stapled app, then submitting and stapling the DMG.

## v1.0.0 - 2026-05-18

First public source-build release. This version lets a Steam Controller
(2026, "Triton") appear on macOS as a virtual DualSense-compatible gamepad
over wired USB or the Puck 2.4 GHz dongle.

This release is developer-facing: building and installing it requires Xcode,
DriverKit signing, and a paid Apple Developer Program membership.

### Features

- Virtual DualSense gamepad for the Steam Controller (2026 "Triton")
  over wired USB (PID `0x1302`) and the Puck 2.4 GHz dongle
  (PID `0x1304`).
- Buttons, dpad, sticks, analog triggers, paddles, and the DualSense
  touchpad click are mapped.
- 6-axis IMU data (gyro and accelerometer) is exposed through the
  DualSense motion layout.
- Battery telemetry: percentage, voltage, and temperature in the
  Controllers tab.
- Live trackpad touch indicators in the SwiftUI app.
- Game-driven rumble, with a user-side intensity slider (0% to 200%) and a
  Test Vibration button.
- SwiftUI companion app with Controllers, Gamepad, Trackpads, Gyro, and
  Settings tabs.
- JSON IPC channel between daemon and app for live telemetry and
  app-to-daemon control commands.

### Security and privacy

- Default builds restrict DriverKit user-client access to the helper app.
  The dext ships without
  `com.apple.developer.driverkit.allow-any-userclient-access`, the DriverKit
  user-client gate is compiled on, and the helper is signed with
  `com.apple.developer.driverkit.userclient-access` for
  `local.triton2mac.driver`.
- Broad local-development DriverKit access is still available for builders
  whose Apple Developer team does not have helper-specific user-client
  approval. It must be enabled explicitly with
  `TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1`.
- JSON IPC files are created in an owner-only per-launch directory under
  `~/Library/Application Support/Triton2Mac/ipc/<uuid>/`.
- Daemon stderr logs default to an owner-only file at
  `~/Library/Logs/Triton2Mac/triton2macd.log`. Raw HID hex dumps require the
  explicit `--debug-raw-reports` flag.

### Technical notes

- Triton2Mac is forked from
  [OZORDI/JoyCon2Mac](https://github.com/OZORDI/JoyCon2Mac). The Steam
  Controller decoder, transport path, DriverKit IPC struct, SwiftUI app, and
  JSON IPC channel were rewritten for the 2026 controller.
- The controller protocol work follows SDL3's
  `SDL_hidapi_steam_triton.c`, including the motion-axis layout.
- Rumble is sent through the 2026 Triton's rumble output report (`0x80`).
- R5 is mapped to the DualSense touchpad click so games can use it as a map
  or auxiliary button.
- Battery current is decoded and emitted on the JSON IPC channel but is not
  shown in the v1.0.0 UI.

### Known limitations

- Bluetooth LE transport (PID `0x1303`) is not implemented.
- Trackpad mapping is not configurable; the pads only surface touch
  state.
- Paddle re-binding is not supported.
- Distribution is developer-signed only. End users currently need a paid
  Apple Developer Program membership to build from source; the free Apple ID
  tier cannot provision DriverKit entitlements. Wider
  notarized binary distribution depends on Apple approving the
  production DriverKit entitlement.
- Bundle identifiers are `local.triton2mac.*` for this source release.
  They are developer-signed local-build IDs, not final notarized distribution
  IDs.
- The normal build path requires both `DEVELOPMENT_TEAM` and
  `CODE_SIGN_IDENTITY`. Unsigned DriverKit builds are developer-only
  and gated behind `TRITON2MAC_ALLOW_UNSIGNED_DRIVER=1` for SIP-disabled
  testing.

### Acknowledgments

Thanks to OZORDI/JoyCon2Mac for the architectural foundation, the
libsdl-org/SDL team for the authoritative 2026 Triton protocol
implementation in `SDL_hidapi_steam_triton.c`, and
ddeverill/SteamlessController for an independent reference
implementation of the same 2026 protocol on Windows.
