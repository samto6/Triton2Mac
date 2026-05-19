import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    // Rumble intensity multiplier. 0 disables; 1.0 pass-through; 2.0 boost.
    // Daemon-side clamp matches; the slider UI matches.
    @AppStorage("vibrationIntensity") private var vibrationIntensity: Double = 1.0

    // Read from Info.plist so the About section can't drift from CFBundleShortVersionString / CFBundleVersion.
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }
    private var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    var body: some View {
        Form {
            Section("Daemon") {
                HStack {
                    Text("Status:")
                    Spacer()
                    Circle()
                        .fill(daemonBridge.isDaemonRunning ? Color.green : Color.red)
                        .frame(width: 10, height: 10)
                    Text(daemonBridge.isDaemonRunning ? "Running" : "Stopped")
                        .foregroundColor(.secondary)
                }
                
                HStack {
                    Button("Restart Daemon") {
                        daemonBridge.restartDaemon()
                    }

                    Button("View Logs") {
                        showLogs()
                    }
                }

                // Test Vibration fires a 300 ms half-power rumble pulse
                // via the daemon's HapticPump. Useful for confirming the
                // rumble pipeline end-to-end without launching a game.
                // Bypasses the intensity slider so it always feels the
                // same regardless of the user's game-rumble preference.
                SettingsActionRow(
                    icon: "waveform.path",
                    title: "Test Vibration",
                    subtitle: "Fire a 300 ms rumble pulse on the connected controller.",
                    buttonTitle: "Test",
                    role: nil,
                    action: { daemonBridge.testVibration() }
                )

                // Per-user rumble intensity multiplier. 0% disables game
                // rumble entirely; 100% passes the game's request through;
                // 200% boosts (clamping at the controller's max). Persisted
                // via @AppStorage and pushed to the daemon on every change
                // and on daemon restart.
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "speaker.wave.2")
                            .foregroundColor(.accentColor)
                            .frame(width: 20)
                        Text("Vibration Intensity")
                        Spacer()
                        Text("\(Int(vibrationIntensity * 100))%")
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    // .onChange fires on every step including the final
                    // release value, so we get live-during-drag feedback
                    // without an extra .onEditingChanged closure (which
                    // would double-write on release).
                    Slider(value: $vibrationIntensity, in: 0...2, step: 0.05)
                        .onChange(of: vibrationIntensity) { _ in
                            daemonBridge.setVibrationIntensity(vibrationIntensity)
                        }
                    Text("0% disables rumble; 200% boosts game-supplied amplitudes to the controller’s max.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("Virtual Driver") {
                SettingsActionRow(
                    icon: "puzzlepiece.extension",
                    title: "Virtual DualSense Gamepad",
                    subtitle: "Install and load the local DriverKit extension so macOS and games can see Triton2Mac as a real HID device.",
                    buttonTitle: "Install/Load",
                    role: nil,
                    isDisabled: daemonBridge.isDriverRequestInProgress,
                    action: daemonBridge.installAndLoadDriver
                )

                SettingsActionRow(
                    icon: "xmark.circle",
                    title: "Deactivate Driver Extension",
                    subtitle: "Ask macOS to unload Triton2Mac's DriverKit extension. A reboot may be required.",
                    buttonTitle: "Deactivate",
                    role: .destructive,
                    isDisabled: daemonBridge.isDriverRequestInProgress,
                    action: daemonBridge.deactivateDriver
                )

                if !daemonBridge.driverInstallStatus.isEmpty {
                    Text(daemonBridge.driverInstallStatus)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section("Telemetry") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Log File")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(daemonBridge.telemetryLogPath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                }

                HStack {
                    Button("Reveal Log File") {
                        daemonBridge.revealTelemetryLog()
                    }

                    Button("Copy Visible Logs") {
                        daemonBridge.copyTelemetryToClipboard()
                    }

                    Button("Clear View") {
                        daemonBridge.clearTelemetryView()
                    }
                }
            }
            
            Section("Data") {
                SettingsActionRow(
                    icon: "square.and.arrow.up",
                    title: "Export Configuration",
                    subtitle: "Save current preferences as JSON.",
                    buttonTitle: "Export",
                    role: nil,
                    action: exportConfig
                )

                SettingsActionRow(
                    icon: "square.and.arrow.down",
                    title: "Import Configuration",
                    subtitle: "Load preferences from a JSON file.",
                    buttonTitle: "Import",
                    role: nil,
                    action: importConfig
                )

                Divider()

                SettingsActionRow(
                    icon: "arrow.counterclockwise",
                    title: "Defaults",
                    subtitle: "Restore app preferences to their initial values.",
                    buttonTitle: "Reset",
                    role: .destructive,
                    action: resetToDefaults
                )
            }
            
            Section("About") {
                HStack {
                    Text("Version:")
                    Spacer()
                    Text(appVersion)
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("Build:")
                    Spacer()
                    Text(appBuild)
                        .foregroundColor(.secondary)
                }
                
                Link("GitHub Repository", destination: URL(string: "https://github.com/samto6/Triton2Mac")!)

                Link("Report Issue", destination: URL(string: "https://github.com/samto6/Triton2Mac/issues")!)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 500, minHeight: 600)
    }
    
    func showLogs() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Daemon Logs"
        window.contentView = NSHostingView(rootView: LogsView().environmentObject(daemonBridge))
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
    
    func exportConfig() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "triton2mac_config.json"
        panel.allowedContentTypes = [.json]
        
        panel.begin { response in
            if response == .OK, let url = panel.url {
                // Export configuration
                let config: [String: Any] = [
                    "vibrationIntensity": vibrationIntensity
                ]
                
                if let data = try? JSONSerialization.data(withJSONObject: config, options: .prettyPrinted) {
                    try? data.write(to: url)
                }
            }
        }
    }
    
    func importConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        
        panel.begin { response in
            if response == .OK, let url = panel.url {
                // Import configuration. Unknown keys (e.g. sdlOnlyMode from a
                // pre-cleanup release) are silently ignored — JSONSerialization
                // doesn't fail on extra keys.
                if let data = try? Data(contentsOf: url),
                   let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    vibrationIntensity = config["vibrationIntensity"] as? Double ?? 1.0
                    daemonBridge.setVibrationIntensity(vibrationIntensity)
                }
            }
        }
    }

    func resetToDefaults() {
        let alert = NSAlert()
        alert.messageText = "Reset to Defaults?"
        alert.informativeText = "This will reset supported Triton2Mac settings to their default values."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        
        if alert.runModal() == .alertFirstButtonReturn {
            vibrationIntensity = 1.0
            daemonBridge.setVibrationIntensity(vibrationIntensity)
        }
    }
}

struct SettingsActionRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let buttonTitle: String
    let role: ButtonRole?
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(role == .destructive ? .red : .accentColor)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill((role == .destructive ? Color.red : Color.accentColor).opacity(0.12))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 16)

            Button(role: role, action: action) {
                Text(buttonTitle)
                    .frame(minWidth: 72)
            }
            .disabled(isDisabled)
        }
        .padding(.vertical, 4)
    }
}

struct LogsView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    @ObservedObject private var telemetry = TelemetryStore.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Triton2Mac Telemetry")
                        .font(.headline)
                    Text(daemonBridge.telemetryLogPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("Reveal") {
                    daemonBridge.revealTelemetryLog()
                }
                Button("Copy") {
                    daemonBridge.copyTelemetryToClipboard()
                }
                Button("Clear") {
                    daemonBridge.clearTelemetryView()
                }
            }
            .padding(12)

            Divider()

            ScrollView {
                ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(telemetry.displayedOutput)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding()
                            .id("bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onChange(of: telemetry.telemetryLineCount) { _ in
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .background(Color(NSColor.textBackgroundColor))
        }
    }
}

#if DEBUG
#Preview {
    SettingsView()
        .environmentObject(DaemonBridge.shared)
}
#endif
