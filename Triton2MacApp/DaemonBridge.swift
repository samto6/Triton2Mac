import Foundation
import Combine
import AppKit
import Darwin

struct ControllerState: Identifiable {
    let id: String
    var name: String
    var macAddress: String       // optional subtitle text; empty hides it in the UI
    var isConnected: Bool
    var status: String
    var batteryVoltage: Double
    var batteryCurrent: Double
    var batteryTemperature: Double
    var batteryPercentage: Double
    var buttons: UInt32          // W3C standard-gamepad bitmask from the daemon
    var leftStickX: Int16
    var leftStickY: Int16
    var rightStickX: Int16
    var rightStickY: Int16
    var gyroX: Double
    var gyroY: Double
    var gyroZ: Double
    var accelX: Double
    var accelY: Double
    var accelZ: Double
    var triggerL: UInt8
    var triggerR: UInt8
    var packetCount: UInt32
    // Trackpad touch state from the Steam Controller's left/right pads.
    // A configurable mapping engine is a planned post-release follow-up.
    var leftPadX: Int16 = 0
    var leftPadY: Int16 = 0
    var leftPadTouching: Bool = false
    var rightPadX: Int16 = 0
    var rightPadY: Int16 = 0
    var rightPadTouching: Bool = false
}

// Design notes (frozen-UI postmortem)
//
// The UI was freezing because the main thread was doing:
//   1. File I/O (tailing daemon.jsonl every 100 ms)
//   2. JSON parsing for ~240 state events per second
//   3. Appending to a Published string (invalidating every view)
//   4. SwiftUI view updates
//
// Throttling step 3 in isolation does NOT help: steps 1-2 still thrash the
// main run loop. SwiftUI cannot repaint. Apple's Combine / Concurrency docs
// (https://developer.apple.com/documentation/swiftui/managing-model-data-in-your-app)
// explicitly recommend running data ingest on a background queue and
// publishing to main via a throttled pipeline.
//
// So the real fix is architectural:
//   - Log tailing + JSON parsing run on a dedicated serial background queue.
//   - State events are gated at display-rate cadence on that queue. The old
//     15 Hz gate was safe but visibly laggy for button/stick tester UI.
//   - Only the gated, pre-built ControllerState is hopped onto main.
//   - Telemetry log lines go to TelemetryStore, which batch-flushes to main
//     every 200 ms. Settings/Logs views are the only subscribers.
class DaemonBridge: ObservableObject {
    static let shared = DaemonBridge()

    @Published var controllers: [ControllerState] = []
    @Published var isDaemonRunning = false
    @Published var isDriverRequestInProgress = false
    // Kept for source-compat with older views. Never mutated from the
    // packet firehose now; only on driver-install result.
    @Published var driverInstallStatus: String = ""
    @Published var stateRevision: UInt64 = 0
    // Background queue that owns parsing, file tailing, and throttling.
    // Nothing on this queue touches @Published state directly.
    private let ingestQueue = DispatchQueue(label: "local.triton2mac.ingest", qos: .userInitiated)

    private var daemonProcess: Process?
    private var daemonApplication: NSRunningApplication?
    private var outputPipe: Pipe?
    private var pendingOutput = ""
    // State-event rate limiter (accessed only on ingestQueue). Single-
    // controller post-sweep: one timestamp, not a per-side dict.
    private var lastStateIngestAt: Date?
    private let controllerUpdateInterval: TimeInterval = 1.0 / 120.0
    private var shouldRestartAfterTermination = false
    private var logPollTimer: DispatchSourceTimer?
    private let logPollInterval: DispatchTimeInterval = .milliseconds(8)
    private var daemonLogPath: URL?
    private var daemonLogOffset: UInt64 = 0
    private var daemonIPCDirectory: URL?
    // Path the daemon polls for GUI → daemon commands (testVibration,
    // setVibrationIntensity). Stored as URL so we can append with
    // NSFileHandle without re-resolving the Application Support directory
    // each time.
    private var daemonControlPath: URL?
    // Diagnostic counters bumped on ingestQueue; snapshotted for logs.
    private var ingestPacketCount: UInt64 = 0
    private var ingestPacketDrops: UInt64 = 0

    private init() {
        startDaemon()
    }

    deinit {
        stopDaemon()
    }

    // MARK: - Lifecycle

    // Generation counter — every time we (re)start, we bump this. Any
    // stale termination callback from a previously-stopped daemon checks
    // its captured generation against the current one and ignores itself
    // if they don't match. That kept a dying Stop from nuking a fresh Start.
    private var daemonGeneration: UInt64 = 0

    private struct DaemonIPCPaths {
        let daemonLogPath: URL
        let controlPath: URL
    }

    private func prepareDaemonIPCFiles() throws -> DaemonIPCPaths {
        cleanupDaemonIPCDirectory()

        let supportDir = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("Triton2Mac", isDirectory: true)
        let ipcRoot = supportDir.appendingPathComponent("ipc", isDirectory: true)
        let launchDir = ipcRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directoryAttributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(at: launchDir,
                                                withIntermediateDirectories: true,
                                                attributes: directoryAttributes)
        _ = launchDir.path.withCString { chmod($0, 0o700) }

        let logPath = launchDir.appendingPathComponent("daemon.jsonl")
        try createSecureEmptyIPCFile(at: logPath)
        daemonIPCDirectory = launchDir
        daemonLogPath = logPath
        daemonLogOffset = 0

        let controlPath = launchDir.appendingPathComponent("control.jsonl")
        try createSecureEmptyIPCFile(at: controlPath)
        daemonControlPath = controlPath

        TelemetryStore.shared.setLogPath(logPath)
        controllers.removeAll()
        ingestQueue.async { [weak self] in
            self?.lastStateIngestAt = nil
            self?.ingestPacketCount = 0
            self?.ingestPacketDrops = 0
        }

        return DaemonIPCPaths(daemonLogPath: logPath,
                              controlPath: controlPath)
    }

    private func createSecureEmptyIPCFile(at url: URL) throws {
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: attributes) else {
            throw NSError(domain: "local.triton2mac.ipc",
                          code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create \(url.path)"])
        }
        _ = url.path.withCString { chmod($0, 0o600) }
    }

    private func cleanupDaemonIPCDirectory() {
        guard let directory = daemonIPCDirectory else { return }
        try? FileManager.default.removeItem(at: directory)
        daemonIPCDirectory = nil
        daemonLogPath = nil
        daemonControlPath = nil
        daemonLogOffset = 0
    }

    func startDaemon() {
        if let daemonProcess, daemonProcess.isRunning {
            isDaemonRunning = true
            return
        }
        if let daemonApplication, !daemonApplication.isTerminated {
            isDaemonRunning = true
            return
        }

        // Belt-and-braces: kill any stragglers before starting a fresh daemon.
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "local.triton2mac.daemon") {
            Darwin.kill(app.processIdentifier, SIGKILL)
        }

        shouldRestartAfterTermination = false
        daemonProcess = nil
        daemonApplication = nil
        outputPipe = nil
        controllers.removeAll()
        ingestQueue.async { [weak self] in
            self?.lastStateIngestAt = nil
        }
        daemonGeneration &+= 1
        let myGeneration = daemonGeneration

        startDirectDaemon(generation: myGeneration)
    }

    private func startDirectDaemon(generation myGeneration: UInt64) {
        let process = Process()
        let pipe = Pipe()

        let helperDaemon = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/Triton2MacDaemon.app/Contents/MacOS/triton2mac")
        guard FileManager.default.isExecutableFile(atPath: helperDaemon.path) else {
            let message = "Driver/app assembly error: missing bundled daemon helper at \(helperDaemon.path). Rebuild with build_all.sh."
            driverInstallStatus = message
            TelemetryStore.shared.updateDriverStatus(message)
            TelemetryStore.shared.append("[daemon] \(message)")
            isDaemonRunning = false
            return
        }

        process.executableURL = helperDaemon
        let ipcPaths: DaemonIPCPaths
        do {
            ipcPaths = try prepareDaemonIPCFiles()
        } catch {
            TelemetryStore.shared.append("Failed to prepare daemon IPC files: \(error)")
            return
        }

        let processArguments = [
            "--json",
            "--json-file", ipcPaths.daemonLogPath.path,
            "--control-file", ipcPaths.controlPath.path
        ]
        process.arguments = processArguments
        process.standardOutput = pipe
        process.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let output = String(data: data, encoding: .utf8) else {
                return
            }
            self?.ingestQueue.async {
                self?.parseDaemonOutputOnIngestQueue(output)
            }
        }

        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                // If a newer generation has already started, this termination
                // belongs to an older instance. Swallow it.
                if myGeneration != self.daemonGeneration { return }
                let shouldRestart = self.shouldRestartAfterTermination
                self.shouldRestartAfterTermination = false
                self.daemonProcess = nil
                self.daemonApplication = nil
                self.outputPipe = nil
                self.stopLogPolling()
                self.cleanupDaemonIPCDirectory()
                self.isDaemonRunning = false
                let termination = "Daemon exited: status=\(process.terminationStatus) reason=\(process.terminationReason.rawValue)"
                TelemetryStore.shared.append("[daemon] \(termination)")
                if shouldRestart {
                    self.startDaemon()
                } else {
                    self.markControllersDisconnected(status: "daemonStopped")
                }
            }
        }

        do {
            try process.run()
            daemonProcess = process
            outputPipe = pipe
            isDaemonRunning = true
            startLogPolling()
            TelemetryStore.shared.append("[daemon] launched \(helperDaemon.path)")
        } catch {
            stopLogPolling()
            cleanupDaemonIPCDirectory()
            TelemetryStore.shared.append("Failed to start daemon \(helperDaemon.path): \(error)")
        }
    }

    private var daemonTerminationObservation: NSKeyValueObservation?

    private func observeDaemonTermination(app: NSRunningApplication, generation: UInt64) {
        daemonTerminationObservation?.invalidate()
        daemonTerminationObservation = app.observe(\.isTerminated, options: [.new]) { [weak self] _, change in
            guard let self, change.newValue == true else { return }
            DispatchQueue.main.async {
                if generation != self.daemonGeneration { return }
                self.handleDaemonTerminated()
            }
        }
    }

    func stopDaemon() {
        isDaemonRunning = false
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        daemonTerminationObservation?.invalidate()
        daemonTerminationObservation = nil

        if let daemonApplication {
            let pid = daemonApplication.processIdentifier
            Darwin.kill(pid, SIGTERM)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if Darwin.kill(pid, 0) == 0 {
                    Darwin.kill(pid, SIGKILL)
                }
            }
            self.daemonApplication = nil
            stopLogPolling()
            markControllersDisconnected(status: "daemonStopped")
            return
        }

        guard let process = daemonProcess else {
            outputPipe = nil
            stopLogPolling()
            cleanupDaemonIPCDirectory()
            markControllersDisconnected(status: "daemonStopped")
            return
        }

        if process.isRunning {
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) { [weak process] in
                if let process, process.isRunning {
                    process.interrupt()
                }
            }
        }
    }

    func shutdownForApplicationTermination() {
        stopDaemon()
        stopLogPolling()
        cleanupDaemonIPCDirectory()
    }

    func restartDaemon() {
        if daemonApplication != nil {
            shouldRestartAfterTermination = true
            stopDaemon()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                if self?.shouldRestartAfterTermination == true {
                    self?.shouldRestartAfterTermination = false
                    self?.startDaemon()
                }
            }
        } else if let process = daemonProcess, process.isRunning {
            shouldRestartAfterTermination = true
            stopDaemon()
        } else {
            startDaemon()
        }
    }

    // MARK: - Log tailing (background)

    private func startLogPolling() {
        stopLogPolling()
        let timer = DispatchSource.makeTimerSource(queue: ingestQueue)
        timer.schedule(deadline: .now() + logPollInterval, repeating: logPollInterval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.pollDaemonLogOnIngestQueue()
        }
        logPollTimer = timer
        timer.resume()
    }

    private func stopLogPolling() {
        logPollTimer?.cancel()
        logPollTimer = nil
    }

    private func pollDaemonLogOnIngestQueue() {
        // Runs on ingestQueue.
        if let daemonApplication, daemonApplication.isTerminated {
            DispatchQueue.main.async { [weak self] in self?.handleDaemonTerminated() }
            return
        }

        guard let daemonLogPath else { return }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: daemonLogPath.path),
              let fileSize = attributes[.size] as? UInt64 else {
            return
        }
        if fileSize < daemonLogOffset {
            daemonLogOffset = 0
        }
        guard fileSize > daemonLogOffset,
              let handle = try? FileHandle(forReadingFrom: daemonLogPath) else {
            return
        }
        do {
            try handle.seek(toOffset: daemonLogOffset)
            let data = handle.readDataToEndOfFile()
            daemonLogOffset = try handle.offset()
            try handle.close()
            if let output = String(data: data, encoding: .utf8), !output.isEmpty {
                parseDaemonOutputOnIngestQueue(output)
            }
        } catch {
            try? handle.close()
        }
    }

    // MARK: - Parsing (background)

    private func parseDaemonOutputOnIngestQueue(_ output: String) {
        // Runs on ingestQueue.
        //
        // Careful: on bursty input, doing `pendingOutput += output` followed
        // by repeated `range(of: "\n")` + `removeSubrange(...)` is O(n^2) on
        // Swift strings. A 50-line batch of ~120-byte JSONL records becomes
        // ~millions of char copies, which is what was stalling the ingest
        // queue and occasionally freezing the UI.
        //
        // Instead: split the incoming chunk on newlines first (linear), and
        // only carry the trailing partial line across batches.
        let combined = pendingOutput + output
        var lines = combined.components(separatedBy: "\n")
        // Last element is whatever came after the final '\n' (may be empty
        // if the daemon flushed a full line, or a partial line mid-write).
        pendingOutput = lines.removeLast()

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                parseDaemonLineOnIngestQueue(trimmed)
            }
        }

        // Defensive: if a pathological write left us with a very long
        // partial line, clamp it rather than let it grow unbounded.
        if pendingOutput.count > 64 * 1024 {
            pendingOutput = ""
        }
    }

    private func parseDaemonLineOnIngestQueue(_ line: String) {
        guard line.hasPrefix("{"), let data = line.data(using: .utf8) else {
            TelemetryStore.shared.append(line)
            return
        }

        // Fast path: peek at "event" without full JSON parse so we can drop
        // state packets that are inside the display-rate throttle window.
        // Single-controller post-sweep, so the rate limit is one timestamp.
        let maybeState = line.contains("\"event\":\"state\"")
        if maybeState {
            let now = Date()
            if let last = lastStateIngestAt,
               now.timeIntervalSince(last) < controllerUpdateInterval {
                ingestPacketDrops &+= 1
                return
            }
            lastStateIngestAt = now
            ingestPacketCount &+= 1
        }

        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = object["event"] as? String else {
            TelemetryStore.shared.append(line)
            return
        }

        switch event {
        case "daemon":
            let status = stringValue(object["status"], default: "unknown")
            let detail = stringValue(object["detail"], default: "")
            TelemetryStore.shared.append("[daemon] \(status)\(detail.isEmpty ? "" : " - \(detail)")")
            DispatchQueue.main.async { [weak self] in
                if status == "started" {
                    self?.isDaemonRunning = true
                    // Push persisted user preferences to the freshly-
                    // started daemon. Reactive (not delay-based) so we
                    // don't race the IPC setup.
                    self?.sendStoredVibrationIntensity()
                } else if status == "exiting" {
                    self?.isDaemonRunning = false
                }
            }
        case "telemetry":
            let phase = stringValue(object["phase"], default: "unknown")
            let detail = stringValue(object["detail"], default: "")
            let name = stringValue(object["name"], default: "")
            TelemetryStore.shared.append("[telemetry] \(phase)\(name.isEmpty ? "" : " \(name)")\(detail.isEmpty ? "" : " - \(detail)")")
        case "controller":
            let snapshot = buildControllerStatus(from: object)
            pendingStatusSnapshots[snapshot.id] = snapshot
            scheduleMainApplyLocked()
        case "state":
            let snapshot = buildControllerState(from: object)
            pendingStateSnapshots[snapshot.id] = snapshot
            scheduleMainApplyLocked()
        default:
            return
        }
    }

    // MARK: - Snapshot builders (background)

    private func buildControllerState(from object: [String: Any]) -> ControllerState {
        // Post-sweep schema is single-controller; the daemon no longer
        // emits a `side` field. Internally we still key controllers by
        // an id string ("primary") so the existing per-id snapshot map +
        // rate limiter machinery keeps working without a deeper refactor.
        // The legacy `side` ControllerState property keeps "right" so any
        // remaining call sites that branched on it stay on the path that
        // worked before the sweep.
        let name = stringValue(object["name"], default: "Steam Controller")
        return ControllerState(
            id: "primary",
            name: name,
            macAddress: "",   // empty → ControllersView hides the subtitle row
            isConnected: true,
            status: "streaming",
            batteryVoltage: doubleValue(object["batteryVoltage"]),
            batteryCurrent: doubleValue(object["batteryCurrent"]),
            batteryTemperature: doubleValue(object["batteryTemperature"]),
            batteryPercentage: doubleValue(object["batteryPercentage"], default: -1),
            buttons: uint32Value(object["buttons"]),
            leftStickX: int16Value(object["leftStickX"]),
            leftStickY: int16Value(object["leftStickY"]),
            rightStickX: int16Value(object["rightStickX"]),
            rightStickY: int16Value(object["rightStickY"]),
            gyroX: doubleValue(object["gyroX"]),
            gyroY: doubleValue(object["gyroY"]),
            gyroZ: doubleValue(object["gyroZ"]),
            accelX: doubleValue(object["accelX"]),
            accelY: doubleValue(object["accelY"]),
            accelZ: doubleValue(object["accelZ"]),
            triggerL: uint8Value(object["triggerL"]),
            triggerR: uint8Value(object["triggerR"]),
            packetCount: uint32Value(object["packetCount"]),
            leftPadX: int16Value(object["leftPadX"]),
            leftPadY: int16Value(object["leftPadY"]),
            leftPadTouching: boolValue(object["leftPadTouching"]),
            rightPadX: int16Value(object["rightPadX"]),
            rightPadY: int16Value(object["rightPadY"]),
            rightPadTouching: boolValue(object["rightPadTouching"])
        )
    }

    private struct ControllerStatusSnapshot {
        let id: String
        let status: String
        let message: String
        let name: String
        let isConnected: Bool
    }

    private func buildControllerStatus(from object: [String: Any]) -> ControllerStatusSnapshot {
        // Daemon no longer emits `side` post-sweep; key everything off the
        // single "primary" slot. Name defaults to "Steam Controller" if
        // the daemon doesn't supply one.
        let rawStatus = stringValue(object["status"], default: "scanning")
        let name = stringValue(object["name"], default: "Steam Controller")
        let message = stringValue(object["message"], default: "")
        let connectedStatuses = ["bleConnected", "servicesReady", "initializing", "ready", "streaming", "commandTimeout"]
        return ControllerStatusSnapshot(
            id: "primary",
            status: rawStatus,
            message: message,
            name: name,
            isConnected: connectedStatuses.contains(rawStatus)
        )
    }

    // MARK: - Main-thread appliers
    //
    // We coalesce snapshots on the ingest queue into a small dictionary and
    // flush to the Published array at display-rate cadence. Gamepad/mouse
    // tester feedback must feel immediate, but we still avoid one main-thread
    // publish per BLE packet.
    private var pendingStateSnapshots: [String: ControllerState] = [:]
    private var pendingStatusSnapshots: [String: ControllerStatusSnapshot] = [:]
    private var mainApplyScheduled: Bool = false
    private let mainApplyInterval: TimeInterval = 1.0 / 120.0

    private func scheduleMainApplyLocked() {
        // Called on ingestQueue.
        if mainApplyScheduled { return }
        mainApplyScheduled = true
        let deadline = DispatchTime.now() + mainApplyInterval
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            self?.flushPendingToMain()
        }
    }

    private func flushPendingToMain() {
        // Called on main. Move ingest-side pending dicts over in one hop.
        let (states, statuses): ([String: ControllerState], [String: ControllerStatusSnapshot]) = ingestQueue.sync {
            let s = pendingStateSnapshots
            let u = pendingStatusSnapshots
            pendingStateSnapshots.removeAll(keepingCapacity: true)
            pendingStatusSnapshots.removeAll(keepingCapacity: true)
            mainApplyScheduled = false
            return (s, u)
        }

        if states.isEmpty && statuses.isEmpty { return }

        var updated = controllers
        var changed = false

        for (_, status) in statuses {
            if let index = updated.firstIndex(where: { $0.id == status.id }) {
                if updated[index].isConnected != status.isConnected {
                    updated[index].isConnected = status.isConnected
                    changed = true
                }
                if shouldReplaceStatus(current: updated[index].status, incoming: status.status) {
                    updated[index].status = status.status
                    changed = true
                }
                if !status.name.isEmpty {
                    // Post-sweep: respect whatever the daemon emits as `name`
                    // (defaults to "Steam Controller"). No more Joy-Con-keyed
                    // overrides.
                    updated[index].name = status.name
                    // macAddress carries the controller event's `message`
                    // field when present (extra status context); empty
                    // otherwise so the card doesn't show a redundant
                    // duplicate of `name`.
                    updated[index].macAddress = status.message
                    changed = true
                }
            } else {
                updated.append(
                    ControllerState(
                        id: "primary",
                        name: status.name.isEmpty ? "Steam Controller" : status.name,
                        macAddress: status.message,
                        isConnected: status.isConnected,
                        status: status.status,
                        batteryVoltage: 0, batteryCurrent: 0, batteryTemperature: 0, batteryPercentage: -1,
                        buttons: 0,
                        leftStickX: 0, leftStickY: 0, rightStickX: 0, rightStickY: 0,
                        gyroX: 0, gyroY: 0, gyroZ: 0,
                        accelX: 0, accelY: 0, accelZ: 0,
                        triggerL: 0, triggerR: 0,
                        packetCount: 0
                    )
                )
                updated.sort { $0.id < $1.id }
                changed = true
            }
        }

        for (_, snapshot) in states {
            var merged = snapshot
            if let index = updated.firstIndex(where: { $0.id == merged.id }) {
                if updated[index].status == "ready" { merged.status = "ready" }
                updated[index] = merged
            } else {
                updated.append(merged)
                updated.sort { $0.id < $1.id }
            }
            changed = true
        }

        if changed {
            controllers = updated
            stateRevision &+= 1
        }
    }

    // MARK: - Control commands

    /// Fire a short rumble pulse on the connected controller. Backed by
    /// the daemon's HapticPump (see `daemon/HapticPump.mm`), which sends
    /// a 0x80 HID output report at half-power for 300 ms. No-op when no
    /// controller is connected. Bypasses the user's intensity setting.
    func testVibration() {
        sendControlCommand(["cmd": "testVibration"])
    }

    /// Set the user-side rumble intensity multiplier. `scale` is clamped
    /// to [0.0, 2.0] daemon-side (0 = off, 1 = pass-through, 2 = boost
    /// to clamp). Applied to game-driven rumble; test pulses unaffected.
    func setVibrationIntensity(_ scale: Double) {
        sendControlCommand(["cmd": "setVibrationIntensity", "value": scale])
    }

    /// Push the user's persisted intensity preference to the daemon.
    /// Called shortly after a fresh daemon start so games receive the
    /// correct rumble level from the first event onward.
    fileprivate func sendStoredVibrationIntensity() {
        let stored = UserDefaults.standard.object(forKey: "vibrationIntensity") as? Double ?? 1.0
        setVibrationIntensity(stored)
    }

    /// Append one JSON command line to the control file. The daemon polls
    /// the file at 10 Hz and applies each complete newline-terminated
    /// object exactly once, so ordering is preserved and partial writes
    /// aren't picked up until the newline is flushed.
    private func sendControlCommand(_ payload: [String: Any]) {
        guard let daemonControlPath else {
            TelemetryStore.shared.append("[control] daemon not running; dropping command")
            return
        }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        guard let bytes = line.data(using: .utf8) else { return }
        do {
            let handle = try FileHandle(forWritingTo: daemonControlPath)
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
            try handle.close()
        } catch {
            TelemetryStore.shared.append("[control] write failed: \(error.localizedDescription)")
        }
    }

    var telemetryLogPath: String {
        TelemetryStore.shared.telemetryLogPath
    }

    func revealTelemetryLog() {
        TelemetryStore.shared.revealLog()
    }

    func copyTelemetryToClipboard() {
        TelemetryStore.shared.copyToClipboard()
    }

    func clearTelemetryView() {
        TelemetryStore.shared.clear()
    }

    // Expose counters for diagnostic overlay.
    func ingestDiagnostics() -> (kept: UInt64, dropped: UInt64) {
        ingestQueue.sync { (ingestPacketCount, ingestPacketDrops) }
    }

    private func embeddedDriverExtensionURL() -> URL? {
        let extensionsDir = Bundle.main.bundleURL
            .appendingPathComponent("Contents")
            .appendingPathComponent("Library")
            .appendingPathComponent("SystemExtensions")

        let candidates = [
            extensionsDir.appendingPathComponent("local.triton2mac.driver.dext"),
            extensionsDir.appendingPathComponent("VirtualTritonDriver.dext")
        ]

        return candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        })
    }

    func installAndLoadDriver() {
        guard !isDriverRequestInProgress else { return }

        // Apple requires the dext filename, CFBundleExecutable, and
        // CFBundleIdentifier to all agree. Our build pipeline now names the
        // bundle after the identifier (local.triton2mac.driver.dext). We
        // still fall back to the old "VirtualTritonDriver.dext" path for
        // .apps produced by pre-rename builds that someone might have
        // hanging around, but new builds will resolve the first URL.
        guard let embeddedDextURL = embeddedDriverExtensionURL() else {
            let msg = "Driver extension is missing from Contents/Library/SystemExtensions."
            driverInstallStatus = msg
            TelemetryStore.shared.updateDriverStatus(msg)
            TelemetryStore.shared.append(msg)
            return
        }

        let initial = "Submitting driver activation request..."
        isDriverRequestInProgress = true
        driverInstallStatus = initial
        TelemetryStore.shared.updateDriverStatus(initial)
        TelemetryStore.shared.append("Activating DriverKit extension from \(embeddedDextURL.path)")

        DriverExtensionInstaller.shared.activate { [weak self] status, shouldRestartDaemon, isFinal in
            DispatchQueue.main.async {
                if isFinal {
                    self?.isDriverRequestInProgress = false
                }
                self?.driverInstallStatus = status
                TelemetryStore.shared.updateDriverStatus(status)
                TelemetryStore.shared.append("[driver] \(status)")
                if isFinal, shouldRestartDaemon {
                    self?.restartDaemon()
                }
            }
        }
    }

    func deactivateDriver() {
        guard !isDriverRequestInProgress else { return }

        guard let embeddedDextURL = embeddedDriverExtensionURL() else {
            let msg = "Driver extension is missing from Contents/Library/SystemExtensions; macOS cannot match this app to the installed extension for deactivation."
            driverInstallStatus = msg
            TelemetryStore.shared.updateDriverStatus(msg)
            TelemetryStore.shared.append(msg)
            return
        }

        let initial = "Stopping daemon before driver deactivation..."
        isDriverRequestInProgress = true
        driverInstallStatus = initial
        TelemetryStore.shared.updateDriverStatus(initial)
        TelemetryStore.shared.append("Deactivating DriverKit extension from \(embeddedDextURL.path)")
        stopDaemon()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.isDriverRequestInProgress else { return }
            DriverExtensionInstaller.shared.deactivate { [weak self] status, _, isFinal in
                DispatchQueue.main.async {
                    if isFinal {
                        self?.isDriverRequestInProgress = false
                    }
                    self?.driverInstallStatus = status
                    TelemetryStore.shared.updateDriverStatus(status)
                    TelemetryStore.shared.append("[driver] \(status)")
                }
            }
        }
    }

    private func markControllersDisconnected(status: String) {
        var updated = controllers
        for index in updated.indices {
            updated[index].isConnected = false
            updated[index].status = status
        }
        controllers = updated
        stateRevision &+= 1
    }

    private func handleDaemonTerminated() {
        // Invalidate the KVO observation BEFORE releasing the
        // NSRunningApplication. Without this, dropping the last strong
        // reference triggers NSRunningApplication.dealloc, which tries
        // to clean up its observer list — and the still-live Swift KVO
        // helper's removeObserver lookup hits an inconsistency and
        // raises NSInvalidArgumentException
        // ("unrecognized selector sent to NSIndirectTaggedPointerString").
        // Order matters here: invalidate first, then nil out.
        daemonTerminationObservation?.invalidate()
        daemonTerminationObservation = nil
        daemonApplication = nil
        daemonProcess = nil
        outputPipe = nil
        stopLogPolling()
        cleanupDaemonIPCDirectory()
        isDaemonRunning = false
        TelemetryStore.shared.append("[daemon] helper process terminated")
        if shouldRestartAfterTermination {
            shouldRestartAfterTermination = false
            startDaemon()
        } else {
            markControllersDisconnected(status: "daemonStopped")
        }
    }

    private func statusRank(_ status: String) -> Int {
        switch status {
        case "daemonStopped": return -1
        case "scanning": return 0
        case "queued": return 1
        case "connecting": return 2
        case "bleConnected": return 3
        case "servicesReady": return 4
        case "initializing": return 5
        case "commandTimeout", "writeFailed": return 6
        case "streaming": return 7
        case "ready": return 8
        case "connectFailed", "disconnected": return 100
        default: return 0
        }
    }

    private func shouldReplaceStatus(current: String, incoming: String) -> Bool {
        if ["connectFailed", "disconnected", "daemonStopped"].contains(incoming) {
            return true
        }
        if current == "daemonStopped" {
            return true
        }
        return statusRank(incoming) >= statusRank(current)
    }

    private func stringValue(_ value: Any?, default defaultValue: String) -> String {
        value as? String ?? defaultValue
    }

    private func intValue(_ value: Any?, default defaultValue: Int = 0) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) ?? defaultValue }
        return defaultValue
    }

    private func uint32Value(_ value: Any?) -> UInt32 {
        UInt32(max(0, intValue(value)))
    }

    private func uint8Value(_ value: Any?) -> UInt8 {
        UInt8(max(0, min(255, intValue(value))))
    }

    private func int16Value(_ value: Any?) -> Int16 {
        Int16(max(Int(Int16.min), min(Int(Int16.max), intValue(value))))
    }

    private func doubleValue(_ value: Any?, default defaultValue: Double = 0) -> Double {
        if let value = value as? Double { return value }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) ?? defaultValue }
        return defaultValue
    }

    private func boolValue(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        if let value = value as? Int { return value != 0 }
        return false
    }

    private func dataFromHexString(_ hex: String) -> Data {
        var bytes = Data()
        var highNibble: UInt8?

        for character in hex {
            guard let nibble = character.hexDigitValue else { continue }
            let value = UInt8(nibble)
            if let high = highNibble {
                bytes.append((high << 4) | value)
                highNibble = nil
            } else {
                highNibble = value
            }
        }

        return bytes
    }
}
