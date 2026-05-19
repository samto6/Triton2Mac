// TrackpadsView — live touch state for the Steam Controller's left and
// right trackpads. Replaced the old Joy-Con MouseView (optical-sensor
// mouse mode picker) during the UI surgical sweep.
//
// Scope today is read-only display: each pad shows its current X / Y in
// raw pad units (int16, ~±15000 full swipe) and a touch indicator that
// lights up when the user's finger is on the pad. A configurable
// mapping layer for the pads (with per-app profiles) is a planned
// post-release follow-up.

import SwiftUI

struct TrackpadsView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge

    private var controller: ControllerState? {
        daemonBridge.controllers.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                if controller == nil {
                    emptyState
                } else {
                    HStack(alignment: .top, spacing: 20) {
                        padPanel(title: "Left Trackpad",
                                 x: controller?.leftPadX ?? 0,
                                 y: controller?.leftPadY ?? 0,
                                 touching: controller?.leftPadTouching ?? false)
                        padPanel(title: "Right Trackpad",
                                 x: controller?.rightPadX ?? 0,
                                 y: controller?.rightPadY ?? 0,
                                 touching: controller?.rightPadTouching ?? false)
                    }
                }

                comingSoonFooter
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Trackpads")
                .font(.title2.weight(.semibold))
            Text("Live touch state from both pads. Configurable mapping coming after release.")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No controller connected")
                .font(.headline)
            Text("Plug in the Steam Controller via USB or the Puck dongle and try again.")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(NSColor.controlBackgroundColor))
        )
    }

    private var comingSoonFooter: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wand.and.stars")
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                Text("Trackpad mapping configuration is a planned follow-up")
                    .font(.subheadline.weight(.semibold))
                Text("A configurable mapping layer on top of the live touch data shown above is in the works.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.accentColor.opacity(0.08))
        )
    }

    private func padPanel(title: String, x: Int16, y: Int16, touching: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                touchPill(touching: touching)
            }

            padCanvas(x: x, y: y, touching: touching)

            HStack(spacing: 24) {
                coordinatePair(label: "X", value: x)
                coordinatePair(label: "Y", value: y)
            }
            .font(.system(.body, design: .monospaced))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(NSColor.controlBackgroundColor))
        )
    }

    private func touchPill(touching: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(touching ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
            Text(touching ? "Touching" : "Idle")
                .font(.caption.weight(.medium))
                .foregroundColor(touching ? .primary : .secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(Color.secondary.opacity(0.12))
        )
    }

    private func padCanvas(x: Int16, y: Int16, touching: Bool) -> some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            let halfRange: CGFloat = 15000  // typical full-swipe range
            let normX = max(-1, min(1, CGFloat(x) / halfRange))
            let normY = max(-1, min(1, CGFloat(y) / halfRange))
            // Pad +Y is up; screen +Y is down — flip so the indicator
            // matches the physical finger position.
            let center = CGPoint(x: size / 2, y: size / 2)
            let dot = CGPoint(x: center.x + normX * (size / 2 - 12),
                              y: center.y - normY * (size / 2 - 12))
            // Steam Controller (2026) trackpads are physically square with
            // rounded corners — match the boundary shape so the visualizer
            // mirrors the real hardware.
            let cornerRadius = size * 0.12
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(Color.secondary.opacity(0.5), lineWidth: 1)
                    .frame(width: size, height: size)
                if touching {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 14, height: 14)
                        .position(dot)
                }
            }
            .frame(width: size, height: size)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 180)
    }

    private func coordinatePair(label: String, value: Int16) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
            Text(String(format: "%6d", value))
        }
    }
}

#if DEBUG
#Preview {
    TrackpadsView()
        .environmentObject(DaemonBridge.shared)
        .frame(width: 800, height: 600)
}
#endif
