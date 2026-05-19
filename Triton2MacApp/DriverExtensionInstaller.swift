import Foundation
import IOKit
import Security
import SystemExtensions

final class DriverExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate {
    static let shared = DriverExtensionInstaller()

    typealias StatusHandler = (_ message: String, _ shouldRestartDaemon: Bool, _ isFinal: Bool) -> Void

    private enum RequestPhase {
        case activation
        case propertiesBeforeDeactivation
        case activationBeforeDeactivation
        case deactivation
    }

    private struct DextIdentity {
        let bundleIdentifier: String
        let shortVersion: String
        let bundleVersion: String
        let cdHash: String?
        let url: URL

        init?(url: URL, cdHashOverride: String? = nil) {
            let infoURL = url.appendingPathComponent("Info.plist")
            guard let info = NSDictionary(contentsOf: infoURL) as? [String: Any],
                  let bundleIdentifier = info["CFBundleIdentifier"] as? String,
                  let bundleVersion = info["CFBundleVersion"] as? String else {
                return nil
            }

            self.bundleIdentifier = bundleIdentifier
            self.shortVersion = info["CFBundleShortVersionString"] as? String ?? ""
            self.bundleVersion = bundleVersion
            self.cdHash = cdHashOverride ?? DextIdentity.codeDirectoryHash(at: url)
            self.url = url
        }

        init(properties: OSSystemExtensionProperties, activeCDHash: String?) {
            self.bundleIdentifier = properties.bundleIdentifier
            self.shortVersion = properties.bundleShortVersion
            self.bundleVersion = properties.bundleVersion
            self.cdHash = DextIdentity.codeDirectoryHash(at: properties.url) ?? activeCDHash
            self.url = properties.url
        }

        var versionSummary: String {
            if shortVersion.isEmpty {
                return bundleVersion
            }
            return "\(shortVersion)/\(bundleVersion)"
        }

        var summary: String {
            if let cdHash {
                return "\(versionSummary), cdhash \(cdHash)"
            }
            return versionSummary
        }

        func matches(_ other: DextIdentity) -> Bool {
            guard bundleIdentifier == other.bundleIdentifier,
                  shortVersion == other.shortVersion,
                  bundleVersion == other.bundleVersion else {
                return false
            }

            if let cdHash, let otherHash = other.cdHash {
                return cdHash.caseInsensitiveCompare(otherHash) == .orderedSame
            }

            return true
        }

        private static func codeDirectoryHash(at url: URL) -> String? {
            var staticCode: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
                  let staticCode else {
                return nil
            }

            var signingInfo: CFDictionary?
            let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
            guard SecCodeCopySigningInformation(staticCode, flags, &signingInfo) == errSecSuccess,
                  let info = signingInfo as? [String: Any] else {
                return nil
            }

            if let unique = info[kSecCodeInfoUnique as String] as? Data {
                return unique.hexString
            }
            if let hashes = info[kSecCodeInfoCdHashes as String] as? [Data],
               let first = hashes.first {
                return first.hexString
            }
            return nil
        }
    }

    private let driverIdentifier = "com.samto6.Triton2Mac.driver"
    private var currentRequest: OSSystemExtensionRequest?
    private var statusHandler: StatusHandler?
    private var requestPhase: RequestPhase?

    private override init() {
        super.init()
    }

    func activate(status: @escaping StatusHandler) {
        guard beginRequestChain(status: status) else { return }
        submitActivation(phase: .activation,
                         message: "Submitting SystemExtensions activation request for \(driverIdentifier)...")
    }

    func deactivate(status: @escaping StatusHandler) {
        guard beginRequestChain(status: status) else { return }

        status("Checking installed DriverKit extension before deactivation...", false, false)
        let request = OSSystemExtensionRequest.propertiesRequest(
            forExtensionWithIdentifier: driverIdentifier,
            queue: .main
        )
        request.delegate = self
        requestPhase = .propertiesBeforeDeactivation
        currentRequest = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest,
                 foundProperties properties: [OSSystemExtensionProperties]) {
        guard requestPhase == .propertiesBeforeDeactivation else { return }
        continueDeactivation(afterInspecting: properties)
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFinishWithResult result: OSSystemExtensionRequest.Result) {
        switch requestPhase {
        case .activation:
            finish(activationStatus(for: result), shouldRestartDaemon: result == .completed)

        case .activationBeforeDeactivation:
            switch result {
            case .completed:
                sendStatus(syncCompletionStatus(),
                           shouldRestartDaemon: false,
                           isFinal: false)
                submitDeactivation()
            case .willCompleteAfterReboot:
                finish("Driver extension sync accepted; reboot to finish replacing the old driver, then relaunch Triton2Mac and click Deactivate again.",
                       shouldRestartDaemon: false)
            @unknown default:
                finish("Driver extension sync finished with result \(result.rawValue); relaunch Triton2Mac and try Deactivate again.",
                       shouldRestartDaemon: false)
            }

        case .deactivation:
            finish(deactivationStatus(for: result), shouldRestartDaemon: false)

        case .propertiesBeforeDeactivation, .none:
            finish("Driver extension request finished with result \(result.rawValue).",
                   shouldRestartDaemon: false)
        }
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFailWithError error: Error) {
        let nsError = error as NSError
        let isBenignActivationError = nsError.domain == "OSSystemExtensionErrorDomain"
            && (nsError.code == OSSystemExtensionError.extensionNotFound.rawValue
                || nsError.code == OSSystemExtensionError.requestCanceled.rawValue
                || nsError.code == OSSystemExtensionError.requestSuperseded.rawValue)

        switch requestPhase {
        case .activation:
            if isBenignActivationError, isDriverAlreadyLive() {
                finish("Driver extension activated.", shouldRestartDaemon: true)
            } else {
                finish(errorStatus(error, action: "activation"), shouldRestartDaemon: false)
            }

        case .propertiesBeforeDeactivation:
            sendStatus("Could not inspect the installed DriverKit extension (\(error.localizedDescription)); trying direct deactivation...",
                       shouldRestartDaemon: false,
                       isFinal: false)
            submitDeactivation()

        case .activationBeforeDeactivation:
            if isBenignActivationError, stagedDriverIsLive() {
                sendStatus("Driver extension already matches the bundled build; submitting deactivation request...",
                           shouldRestartDaemon: false,
                           isFinal: false)
                submitDeactivation()
            } else {
                finish(errorStatus(error, action: "sync before deactivation"),
                       shouldRestartDaemon: false)
            }

        case .deactivation:
            finish(errorStatus(error, action: "deactivation"), shouldRestartDaemon: false)

        case .none:
            finish("Driver extension request failed: \(error.localizedDescription)",
                   shouldRestartDaemon: false)
        }
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        let message: String
        if requestPhase == .activationBeforeDeactivation {
            message = "Driver extension sync is waiting for approval in System Settings before deactivation can continue."
        } else {
            message = "Driver extension is waiting for approval in System Settings."
        }
        sendStatus(message, shouldRestartDaemon: false, isFinal: false)
    }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        switch requestPhase {
        case .activationBeforeDeactivation:
            sendStatus("Replacing the installed DriverKit extension with the bundled build before deactivation...",
                       shouldRestartDaemon: false,
                       isFinal: false)
        default:
            sendStatus("Replacing existing DriverKit extension with the bundled build...",
                       shouldRestartDaemon: false,
                       isFinal: false)
        }
        return .replace
    }

    private func beginRequestChain(status: @escaping StatusHandler) -> Bool {
        guard currentRequest == nil else {
            status("A DriverKit system extension request is already in progress.", false, true)
            return false
        }

        statusHandler = status
        requestPhase = nil
        return true
    }

    private func continueDeactivation(afterInspecting properties: [OSSystemExtensionProperties]) {
        guard let staged = stagedDextIdentity() else {
            finish("Driver extension deactivation failed: macOS could not find \(driverIdentifier) in this app bundle. Verify you are running /Applications/Triton2Mac.app and that Contents/Library/SystemExtensions/\(driverIdentifier).dext exists and verifies.",
                   shouldRestartDaemon: false)
            return
        }

        guard let installedProperties = bestInstalledProperties(from: properties) else {
            if isDriverAlreadyLive() {
                sendStatus("DriverKit extension is live but installed metadata was empty; trying direct deactivation...",
                           shouldRestartDaemon: false,
                           isFinal: false)
                submitDeactivation()
            } else {
                finish("Driver extension is already inactive.", shouldRestartDaemon: false)
            }
            return
        }

        let installed = DextIdentity(properties: installedProperties,
                                     activeCDHash: activeDriverCDHash())
        if staged.matches(installed) {
            sendStatus("Installed DriverKit extension matches the bundled build; submitting deactivation request...",
                       shouldRestartDaemon: false,
                       isFinal: false)
            submitDeactivation()
            return
        }

        sendStatus("Installed DriverKit extension differs from the bundled build (installed \(installed.summary); bundled \(staged.summary)). Syncing before deactivation...",
                   shouldRestartDaemon: false,
                   isFinal: false)
        submitActivation(phase: .activationBeforeDeactivation,
                         message: "Submitting SystemExtensions activation request to sync the bundled driver before deactivation...")
    }

    private func submitActivation(phase: RequestPhase, message: String) {
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: driverIdentifier,
            queue: .main
        )
        request.delegate = self
        requestPhase = phase
        currentRequest = request

        sendStatus(message, shouldRestartDaemon: false, isFinal: false)
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    private func submitDeactivation() {
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: driverIdentifier,
            queue: .main
        )
        request.delegate = self
        requestPhase = .deactivation
        currentRequest = request

        sendStatus("Submitting SystemExtensions deactivation request for \(driverIdentifier)...",
                   shouldRestartDaemon: false,
                   isFinal: false)
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    private func finish(_ message: String, shouldRestartDaemon: Bool) {
        sendStatus(message, shouldRestartDaemon: shouldRestartDaemon, isFinal: true)
        currentRequest = nil
        requestPhase = nil
        statusHandler = nil
    }

    private func sendStatus(_ message: String, shouldRestartDaemon: Bool, isFinal: Bool) {
        statusHandler?(message, shouldRestartDaemon, isFinal)
    }

    private func activationStatus(for result: OSSystemExtensionRequest.Result) -> String {
        switch result {
        case .completed:
            return "Driver extension activated."
        case .willCompleteAfterReboot:
            return "Driver extension accepted; macOS says a reboot is required before it becomes active."
        @unknown default:
            return "Driver extension activation finished with result \(result.rawValue)."
        }
    }

    private func deactivationStatus(for result: OSSystemExtensionRequest.Result) -> String {
        switch result {
        case .completed:
            return "Driver extension deactivated."
        case .willCompleteAfterReboot:
            return "Driver extension deactivation accepted; reboot to finish unloading it."
        @unknown default:
            return "Driver extension deactivation finished with result \(result.rawValue)."
        }
    }

    private func syncCompletionStatus() -> String {
        if stagedDriverIsLive() {
            return "Driver extension synced with the bundled build; submitting deactivation request..."
        }
        if isDriverAlreadyLive() {
            return "macOS accepted the sync request, but the active driver still differs from the bundled build; submitting deactivation anyway..."
        }
        return "Driver extension sync request completed; submitting deactivation request..."
    }

    private func errorStatus(_ error: Error, action: String) -> String {
        let nsError = error as NSError
        if nsError.domain == "OSSystemExtensionErrorDomain",
           nsError.code == OSSystemExtensionError.extensionNotFound.rawValue {
            return "Driver extension \(action) failed: macOS could not find \(driverIdentifier) in this app bundle. Verify you are running /Applications/Triton2Mac.app and that Contents/Library/SystemExtensions/\(driverIdentifier).dext exists and verifies."
        }
        return "Driver extension \(action) failed: \(error.localizedDescription)"
    }

    private func bestInstalledProperties(from properties: [OSSystemExtensionProperties]) -> OSSystemExtensionProperties? {
        let candidates = properties.filter { $0.bundleIdentifier == driverIdentifier }
        return candidates.first(where: { $0.isEnabled })
            ?? candidates.first(where: { $0.isAwaitingUserApproval })
            ?? candidates.first(where: { !$0.isUninstalling })
            ?? candidates.first
    }

    private func stagedDextIdentity() -> DextIdentity? {
        let extensionsDir = Bundle.main.bundleURL
            .appendingPathComponent("Contents")
            .appendingPathComponent("Library")
            .appendingPathComponent("SystemExtensions")

        let candidates = [
            extensionsDir.appendingPathComponent("\(driverIdentifier).dext"),
            extensionsDir.appendingPathComponent("VirtualTritonDriver.dext")
        ]

        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let identity = DextIdentity(url: url) {
                return identity
            }
        }
        return nil
    }

    private func stagedDriverIsLive() -> Bool {
        guard let staged = stagedDextIdentity(),
              let stagedHash = staged.cdHash,
              let activeHash = activeDriverCDHash() else {
            return false
        }

        return stagedHash.caseInsensitiveCompare(activeHash) == .orderedSame
    }

    // MARK: - IOKit probe
    //
    // Mirrors DriverKitClient's lookup: the dext publishes IOUserService with
    // IOUserClass=VirtualTritonDriver, IOUserServerName=<bundle id>. If the
    // matching service exists in IOKit right now, the driver is loaded and
    // usable regardless of what the SystemExtensions request delegate reports.
    private func isDriverAlreadyLive() -> Bool {
        guard let service = firstOurDriverService() else { return false }
        IOObjectRelease(service)
        return true
    }

    private func activeDriverCDHash() -> String? {
        guard let service = firstOurDriverService() else { return nil }
        defer { IOObjectRelease(service) }

        guard let raw = IORegistryEntryCreateCFProperty(service,
                                                        "IOUserServerCDHash" as CFString,
                                                        kCFAllocatorDefault,
                                                        0) else {
            return nil
        }
        let value = raw.takeRetainedValue()
        return value as? String
    }

    private func firstOurDriverService() -> io_service_t? {
        guard let matching = IOServiceMatching("VirtualTritonDriver") else {
            return nil
        }
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS, iterator != 0 else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            if isOurDriverService(service) {
                return service
            }
            IOObjectRelease(service)
        }
        return nil
    }

    private func isOurDriverService(_ service: io_service_t) -> Bool {
        return servicePropertyEquals(service, key: "CFBundleIdentifier", expected: driverIdentifier)
            && servicePropertyEquals(service, key: "IOUserServerName", expected: driverIdentifier)
    }

    private func servicePropertyEquals(_ service: io_service_t,
                                       key: String,
                                       expected: String) -> Bool {
        guard let raw = IORegistryEntryCreateCFProperty(service,
                                                        key as CFString,
                                                        kCFAllocatorDefault,
                                                        0) else {
            return false
        }
        let value = raw.takeRetainedValue()
        guard let str = value as? String else { return false }
        return str == expected
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
