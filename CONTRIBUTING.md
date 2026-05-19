# Contributing

Triton2Mac v1.0.0 is a source-build DriverKit project. Contributions are
welcome, but most runtime validation requires macOS hardware, Xcode, and a
paid Apple Developer Program membership.

## Prerequisites

- macOS 13 or newer, with Xcode 26.0 or newer and a DriverKit SDK available
  through `xcrun --sdk driverkit --show-sdk-path`.
- CMake 3.15 or newer.
- A Steam Controller (2026, "Triton") connected by wired USB or the Puck
  2.4 GHz dongle. Bluetooth LE is not implemented in v1.0.0.
- For full app and DriverKit extension builds, a paid Apple Developer Program
  membership with DriverKit development signing available.

Set signing values before running the app build scripts:

```bash
export DEVELOPMENT_TEAM=YOURTEAMID
export CODE_SIGN_IDENTITY=YOURCERTSHA1
```

## Useful contributions without hardware

Some contributions do not require a Steam Controller or DriverKit signing:

- Documentation fixes and clearer troubleshooting notes.
- Build-script, CMake, and CI improvements that can be reviewed from logs.
- Decoder test coverage in `tools/decodertest`.
- Small code cleanups that do not change HID transport, DriverKit activation,
  rumble, or controller mappings.

For hardware-specific changes, include the connection type, macOS version, and
what local validation you could run. If you cannot test on hardware, say that
clearly in the pull request.

## Required checks

Run the fast checks before opening a pull request:

```bash
tools/decodertest/build.sh
tools/decodertest/decodertest
cmake -S . -B build/ci-daemon -DCMAKE_BUILD_TYPE=Release
cmake --build build/ci-daemon --target triton2mac --config Release --parallel 3
```

For release-facing changes, also run a signed app build. The default path
signs the helper with `com.apple.developer.driverkit.userclient-access`,
which requires Apple approval for your team and the
`com.samto6.Triton2Mac.daemon` bundle ID. Most contributors do not have
that approval and will hit `Entitlement com.apple.developer.driverkit.userclient-access requires approval from Apple` at the daemon target; use the broad-access
path instead:

```bash
TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1 CONFIGURATION=Release ./build_all.sh
```

If your team has the userclient-access entitlement provisioned for the
helper bundle ID, the default path also works:

```bash
CONFIGURATION=Release ./build_all.sh
```

Before tagging a source release, inspect the built entitlements:

```bash
codesign -d --entitlements - build/Triton2Mac.app/Contents/Library/SystemExtensions/com.samto6.Triton2Mac.driver.dext
codesign -d --entitlements - build/Triton2Mac.app/Contents/Helpers/Triton2MacDaemon.app
```

The broad DriverKit entitlement should appear only in an explicit
`TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1` build. The default build should
instead show the helper's `com.apple.developer.driverkit.userclient-access`
entitlement.

## Security and privacy

Do not post raw HID report dumps, full diagnostic bundles, private logs,
device IDs, serial numbers, pairing identifiers, or exploit details in public
issues or pull requests. See [SECURITY.md](SECURITY.md) for vulnerability
reports and sensitive diagnostics.

Raw HID logging is disabled by default. Only enable `--debug-raw-reports`
when you need protocol-level diagnostics, and redact before sharing.

## Hardware limitations

CI can compile the decoder, daemon, Xcode project, and DriverKit targets, but
it cannot approve or load a system extension or exercise real controller
input. Changes to HID transport, DriverKit activation, rumble, or controller
mappings need local hardware testing before release.
