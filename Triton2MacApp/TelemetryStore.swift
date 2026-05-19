import Foundation
import AppKit

// Isolated from DaemonBridge so log spam does not invalidate controller views.
// Only SettingsView / LogsView subscribes to this. High-frequency telemetry
// lines used to re-render Gamepad/Gyro/Mouse views at 100s of Hz and made
// them feel frozen even though underlying data was updating fine.
class TelemetryStore: ObservableObject {
    static let shared = TelemetryStore()

    @Published private(set) var displayedOutput: String = ""
    @Published private(set) var driverInstallStatus: String = ""
    @Published private(set) var telemetryLineCount: Int = 0

    // Ring buffer so memory stays bounded without publishing on every append.
    private let queue = DispatchQueue(label: "com.samto6.Triton2Mac.telemetry")
    private var pendingLines: [String] = []
    private var flushScheduled = false
    private let maxStoredLines = 600
    private let coalesceInterval: TimeInterval = 0.2
    private var logPath: URL?

    private init() {}

    var telemetryLogPath: String {
        queue.sync {
            logPath?.path ?? "~/Library/Application Support/Triton2Mac/ipc/<uuid>/daemon.jsonl"
        }
    }

    func setLogPath(_ url: URL) {
        queue.async {
            self.logPath = url
        }
    }

    func append(_ line: String) {
        guard !line.isEmpty else { return }
        queue.async {
            self.pendingLines.append(line)
            if self.pendingLines.count > self.maxStoredLines * 2 {
                self.pendingLines.removeFirst(self.pendingLines.count - self.maxStoredLines)
            }
            self.scheduleFlushLocked()
        }
    }

    func updateDriverStatus(_ status: String) {
        DispatchQueue.main.async {
            self.driverInstallStatus = status
        }
    }

    func clear() {
        queue.async {
            self.pendingLines.removeAll()
            self.flushScheduled = false
        }
        DispatchQueue.main.async {
            self.displayedOutput = ""
            self.telemetryLineCount = 0
        }
    }

    func copyToClipboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(displayedOutput, forType: .string)
    }

    func revealLog() {
        let url = queue.sync { logPath }
        guard let url else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func scheduleFlushLocked() {
        if flushScheduled { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + coalesceInterval) { [weak self] in
            self?.flushLocked()
        }
    }

    private func flushLocked() {
        flushScheduled = false
        guard !pendingLines.isEmpty else { return }
        let batch = pendingLines
        pendingLines.removeAll(keepingCapacity: true)
        DispatchQueue.main.async {
            var combined = self.displayedOutput + batch.joined(separator: "\n") + "\n"
            if combined.count > 40_000 {
                combined = String(combined.suffix(40_000))
            }
            self.displayedOutput = combined
            self.telemetryLineCount &+= batch.count
        }
    }
}
