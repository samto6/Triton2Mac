# Changelog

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
