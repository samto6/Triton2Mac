# hidprobe

Standalone HID probe for the Steam Controller (2026). Reads raw input reports
from the controller protocol HID interface and dumps them to stdout. On macOS,
wired USB may enumerate as interface `0` with a Generic Desktop Mouse primary
collection rather than usage page `0xFF00`.

Independent of the rest of Triton2Mac: no DriverKit extension or daemon is
needed. Use it to inspect the actual `0x42` report layout on real hardware
and to regression test decoder assumptions.

Do not post raw HID dumps publicly. Redact device IDs, serial numbers, pairing
identifiers, and any private logs before sharing diagnostics.

## Build

```bash
./build.sh
```

Builds with `swiftc` against the system frameworks (Foundation, IOKit). No
external dependencies, no signing required.

## Permissions

hidprobe opens HID devices through `IOHIDManager`, which macOS gates behind
Input Monitoring. Because hidprobe is an unsigned local binary, macOS attributes
the permission to the terminal app that launches it, not to hidprobe itself.

If the first run prints

```
ERR: IOHIDManagerOpen failed: 0x-1ffffd1e
```

that value is `kIOReturnNotPermitted`. Open **System Settings -> Privacy &
Security -> Input Monitoring**, add and enable your terminal app (for example
`/System/Applications/Utilities/Terminal.app` or `/Applications/iTerm.app`),
then fully quit and relaunch the terminal before re-running hidprobe.

## Run

```bash
./hidprobe                            # dump every report as-is
./hidprobe --disable-lizard           # silence the controller's firmware
                                      # kbd/mouse emulation, heartbeat 3000ms,
                                      # restored on Ctrl-C
./hidprobe --disable-lizard --filter 0x42
                                      # only show 0x42 (main gamepad) reports
./hidprobe --diff                     # show only bytes that changed from
                                      # the previous report, useful for
                                      # finding button bit positions
```

## Validation checklist

Run with `--disable-lizard --filter 0x42` and the controller plugged in via
USB. Check:

1. **Interface match** - wired USB should be accepted as `iface=0` even when
   `usagePage=0x01 usage=0x02`.
2. **Report length** - the expected `0x42` report length is 54 bytes total.
   The `len=` field in the output prints the actual length. If it is
   different, the decoder must adapt.
3. **Bit positions for each button** - hold one button at a time, watch
   which byte/bit toggles. With `--diff`, only the changed byte shows as
   hex; rest is `..`. Cross-check against the documented layout.
4. **Stick range** - push each stick to the extremes, note min/max for
   bytes 10-17.
5. **Trigger range** - pull each trigger fully, note bytes 6-9.
6. **Trackpad x/y** - touch each pad, note bytes 18-29.
7. **Sequence counter** - byte 1 should increment monotonically with each
   report. Gaps mean dropped reports.
8. **Battery status** - separate report `0x43`, 15 bytes total. Fields
   match `tritonDecodeBattery`.
9. **IMU quaternion** - report `0x42` uses timestamp at bytes 30-33,
   accel at 34-39, gyro at 40-45, and quaternion at 46-53.

## Output format

```
[HH:MM:SS.mmm] PID=0xXXXX len=N id=0xRR | byte0 byte1 byte2 ...
```

In `--diff` mode, unchanged bytes appear as `..`.
