// GamepadView — DualSense-shaped live readout for the Triton's virtual
// gamepad. Replaced the Joy-Con-shaped original during the UI surgical
// sweep. Reads from `daemonBridge.controllers.first.buttons` (W3C
// bitmask emitted by JSONIPC.mm) plus the existing stick / trigger
// fields.
//
// W3C button bit positions (also documented in daemon/main.mm
// w3cButtonsFromTriton):
//   0 South / Cross       8  Back / Share
//   1 East / Circle       9  Start / Options
//   2 West / Square      10  L3 (left-stick click)
//   3 North / Triangle   11  R3 (right-stick click)
//   4 L1                 12  Dpad Up
//   5 R1                 13  Dpad Down
//   6 L2 (digital)       14  Dpad Left
//   7 R2 (digital)       15  Dpad Right
//                        16  PS / Guide
//                        17  DualSense touchpad click

import SwiftUI

struct GamepadView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge

    private var controller: ControllerState? { daemonBridge.controllers.first }

    private var buttons: UInt32 { controller?.buttons ?? 0 }
    private func pressed(_ bit: Int) -> Bool { (buttons >> bit) & 1 == 1 }

    var body: some View {
        Group {
            if controller == nil {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        controllerSurface
                        shoulderTriggerSection
                        systemButtonsSection
                    }
                    .padding(20)
                }
            }
        }
        .transaction { transaction in
            transaction.animation = nil
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "gamecontroller")
                .font(.system(size: 48, weight: .medium))
                .foregroundColor(.secondary)
            Text("No Controller Connected")
                .font(.title3.weight(.semibold))
            Text("Plug in the Steam Controller via USB or the Puck dongle.")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Controller surface

    private var controllerSurface: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Combined Output").font(.headline)
                Spacer()
                Text(packetSummary)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.35), lineWidth: 1)

                // DualSense-style layout: dpad and face buttons in a top row,
                // both sticks in a bottom row. Mirrors the physical controller
                // and keeps each column visually balanced.
                VStack(spacing: 28) {
                    HStack(alignment: .center, spacing: 60) {
                        dpad
                        Spacer()
                        faceButtons
                    }
                    HStack(alignment: .top, spacing: 60) {
                        StickIndicator(
                            title: "Left Stick",
                            x: controller?.leftStickX ?? 0,
                            y: controller?.leftStickY ?? 0,
                            clicked: pressed(10),
                            color: .blue
                        )
                        Spacer()
                        StickIndicator(
                            title: "Right Stick",
                            x: controller?.rightStickX ?? 0,
                            y: controller?.rightStickY ?? 0,
                            clicked: pressed(11),
                            color: .orange
                        )
                    }
                }
                .padding(.vertical, 22)
                .padding(.horizontal, 60)
            }
        }
    }

    // MARK: - Dpad (W3C bits 12-15)

    private var dpad: some View {
        VStack(spacing: 4) {
            ButtonIndicator(isPressed: pressed(12), label: "↑")
            HStack(spacing: 4) {
                ButtonIndicator(isPressed: pressed(14), label: "←")
                Spacer().frame(width: 36, height: 36)
                ButtonIndicator(isPressed: pressed(15), label: "→")
            }
            ButtonIndicator(isPressed: pressed(13), label: "↓")
        }
    }

    // MARK: - Face buttons (W3C bits 0-3, DualSense glyphs/colors)

    private var faceButtons: some View {
        VStack(spacing: 4) {
            ButtonIndicator(isPressed: pressed(3), label: "△", color: .green, fontSize: 18)
            HStack(spacing: 4) {
                ButtonIndicator(isPressed: pressed(2), label: "□", color: .pink)
                Spacer().frame(width: 36, height: 36)
                ButtonIndicator(isPressed: pressed(1), label: "○", color: .red)
            }
            ButtonIndicator(isPressed: pressed(0), label: "✕", color: .blue)
        }
    }

    // MARK: - Shoulders + triggers

    private var shoulderTriggerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Shoulders & Triggers").font(.headline)
            HStack(spacing: 18) {
                shoulderColumn(label: "L1", pressed: pressed(4),
                               triggerLabel: "L2",
                               triggerValue: controller?.triggerL ?? 0,
                               triggerDigital: pressed(6))
                shoulderColumn(label: "R1", pressed: pressed(5),
                               triggerLabel: "R2",
                               triggerValue: controller?.triggerR ?? 0,
                               triggerDigital: pressed(7))
            }
        }
    }

    private func shoulderColumn(label: String,
                                pressed pressedDigital: Bool,
                                triggerLabel: String,
                                triggerValue: UInt8,
                                triggerDigital: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ButtonIndicator(isPressed: pressedDigital, label: label)
                Text(label).font(.caption).foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(triggerLabel).font(.caption.weight(.semibold))
                    Spacer()
                    Text(String(format: "%3d / 255", triggerValue))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                GeometryReader { proxy in
                    let fraction = CGFloat(triggerValue) / 255.0
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.18))
                        RoundedRectangle(cornerRadius: 4)
                            .fill(triggerDigital ? Color.accentColor : Color.accentColor.opacity(0.7))
                            .frame(width: max(2, proxy.size.width * fraction))
                    }
                }
                .frame(height: 10)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor))
        )
    }

    // MARK: - System buttons (Back, Start, PS, Touchpad-click)

    private var systemButtonsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("System Buttons").font(.headline)
            HStack(spacing: 12) {
                systemButton("Share", bit: 8)
                systemButton("Options", bit: 9)
                systemButton("PS", bit: 16, color: .accentColor)
                systemButton("Touchpad", bit: 17, color: .purple)
            }
        }
    }

    // Wider pill that fits longer labels like "Options" / "Touchpad" on
    // one line. Avoids the duplicate caption-under-button arrangement.
    private func systemButton(_ name: String, bit: Int, color: Color = .secondary) -> some View {
        let on = pressed(bit)
        return Text(name)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .frame(minWidth: 76, minHeight: 32)
            .padding(.horizontal, 12)
            .foregroundColor(on ? .white : .primary)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(on ? color : Color.secondary.opacity(0.18))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(on ? color : Color.secondary.opacity(0.45), lineWidth: 1)
            )
    }

    // MARK: - Summary

    private var packetSummary: String {
        let count = controller?.packetCount ?? 0
        return "Packet #\(count)"
    }
}

// MARK: - Reusable indicators

private struct ButtonIndicator: View {
    var isPressed: Bool
    var label: String
    var color: Color = .accentColor
    // Per-glyph size override. The outline triangle U+25B3 has noticeably
    // smaller intrinsic metrics than the other shape glyphs at the same
    // point size, so the Triangle button uses a larger value to match.
    var fontSize: CGFloat = 14

    var body: some View {
        Text(label)
            .font(.system(size: fontSize, weight: .semibold, design: .rounded))
            .frame(width: 36, height: 36)
            .foregroundColor(isPressed ? .white : .primary)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isPressed ? color : Color.secondary.opacity(0.18))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isPressed ? color : Color.secondary.opacity(0.45), lineWidth: 1)
            )
    }
}

private struct StickIndicator: View {
    var title: String
    var x: Int16
    var y: Int16
    var clicked: Bool
    var color: Color

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.caption.weight(.semibold))
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.4), lineWidth: 1)
                    .frame(width: 90, height: 90)
                if clicked {
                    Circle()
                        .stroke(color, lineWidth: 2)
                        .frame(width: 90, height: 90)
                }
                Circle()
                    .fill(color)
                    .frame(width: 14, height: 14)
                    .offset(stickOffset)
            }
            HStack(spacing: 10) {
                Text(String(format: "X %6d", x))
                Text(String(format: "Y %6d", y))
            }
            .font(.system(.caption, design: .monospaced))
            .foregroundColor(.secondary)
        }
    }

    private var stickOffset: CGSize {
        let scale: CGFloat = 38.0
        // Stick Y is already negated upstream (handleReport flips Steam
        // Controller's +up to HID convention +down). For the visualizer
        // we want +up to display upward, so flip back here.
        let nx = max(-1, min(1, CGFloat(x) / 32767.0))
        let ny = max(-1, min(1, CGFloat(y) / 32767.0))
        return CGSize(width: nx * scale, height: ny * scale)
    }
}

#if DEBUG
#Preview {
    GamepadView()
        .environmentObject(DaemonBridge.shared)
        .frame(width: 800, height: 600)
}
#endif
