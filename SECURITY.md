# Security Policy

## Supported versions

Security fixes are handled on the current public source release unless a newer
supported branch is documented in this file.

| Version | Supported |
| --- | --- |
| v1.0.x | Yes |

## Reporting a vulnerability

Please use GitHub private vulnerability reporting for suspected security
issues. If private vulnerability reporting is unavailable, open a minimal
public issue asking for a private contact path.

Do not include exploit details, raw HID reports, full diagnostic bundles,
private logs, device IDs, serial numbers, or pairing identifiers in public
issues, pull requests, or comments.

Useful private reports include:

- The affected Triton2Mac version or commit.
- macOS version and connection type.
- A short description of the impact.
- Minimal steps to reproduce, if you can share them safely.
- Redacted logs or diagnostics that are necessary to understand the issue.

## Sensitive diagnostics

Raw HID logging is disabled by default. If you enable `--debug-raw-reports`
for protocol work, redact the output before sharing it.

The daemon log may include local paths, device state, or runtime details. Share
only the smallest relevant excerpt in public issues.
