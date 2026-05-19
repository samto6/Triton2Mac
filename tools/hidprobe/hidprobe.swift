// hidprobe — Steam Controller (2026) HID report probe
//
// Purpose: empirically verify the 0x42 input report layout, HID interface
// surface, and Puck/USB/BT enumeration behavior before committing the decoder.
//
// Build:   ./build.sh   (or:  swiftc -O hidprobe.swift -o hidprobe \
//                        -framework Foundation -framework IOKit)
//
// Run:     ./hidprobe                          # dump all reports as-is
//          ./hidprobe --disable-lizard         # silence kbd/mouse emulation
//          ./hidprobe --disable-lizard --filter 0x42
//          ./hidprobe --diff                   # only show changed bytes
//
// On SIGINT: re-enables lizard mode if it was disabled, so the controller
// goes back to acting as a normal kbd/mouse after the probe exits.

import Foundation
import IOKit
import IOKit.hid

// MARK: - Constants -------------------------------------------------------

let VALVE_VID: Int = 0x28DE
let PID_USB: Int = 0x1302
let PID_BT: Int = 0x1303
let PID_PUCK: Int = 0x1304
let TRITON_PIDS: Set<Int> = [PID_USB, PID_BT, PID_PUCK]
let VENDOR_USAGE_PAGE: Int = 0xFF00
let USB_INTERFACE_NUMBER_KEY = "bInterfaceNumber" as CFString

// Feature report 0x01 commands (from SDL's Triton HIDAPI driver)
let FEATURE_REPORT_ID: UInt8 = 0x01
let CMD_SET_SETTINGS_VALUES: UInt8 = 0x87
// Settings IDs for SET_SETTINGS_VALUES
let SETTING_LIZARD_MODE: UInt8 = 0x09
let LIZARD_MODE_OFF: UInt16 = 0x0000
let LIZARD_MODE_ON: UInt16 = 0x0001

let HEARTBEAT_INTERVAL_MS = 3000

// MARK: - CLI options -----------------------------------------------------

struct Options {
    var disableLizard = false
    var diffOnly = false
    var filterReportId: UInt8? = nil
}

func parseArgs() -> Options {
    var opts = Options()
    var i = 1
    let args = CommandLine.arguments
    while i < args.count {
        switch args[i] {
        case "--disable-lizard":
            opts.disableLizard = true
        case "--diff":
            opts.diffOnly = true
        case "--filter":
            i += 1
            guard i < args.count else { fatalError("--filter requires an argument") }
            let raw = args[i]
            let parsed: UInt8?
            if raw.hasPrefix("0x") {
                parsed = UInt8(raw.dropFirst(2), radix: 16)
            } else {
                parsed = UInt8(raw)
            }
            guard let id = parsed else { fatalError("invalid --filter value: \(raw)") }
            opts.filterReportId = id
        case "-h", "--help":
            print("""
            hidprobe — Steam Controller (2026) HID report dumper

              --disable-lizard       Send SET_SETTINGS LIZARD_MODE=OFF
                                     on connect, heartbeat every 3000ms.
                                     On exit, restore lizard mode.
              --diff                 Only show bytes that changed from the
                                     previous report (per-device).
              --filter 0x42          Only show reports of the given report ID.
              -h, --help             This help.

            Matches VID 0x28DE, PIDs 0x1302 (USB), 0x1303 (BT), 0x1304 (Puck).
            """)
            exit(0)
        default:
            fatalError("unknown argument: \(args[i])")
        }
        i += 1
    }
    return opts
}

// MARK: - Per-device state ------------------------------------------------

final class DeviceContext {
    let device: IOHIDDevice
    let pid: Int
    let transport: String
    let usagePage: Int
    var lastReportByReportId: [UInt8: [UInt8]] = [:]
    var lizardHeartbeatTimer: DispatchSourceTimer?

    init(device: IOHIDDevice, pid: Int, transport: String, usagePage: Int) {
        self.device = device
        self.pid = pid
        self.transport = transport
        self.usagePage = usagePage
    }
}

// Wrap each DeviceContext in an unmanaged retain for use as IOHID callback
// `context` (raw UnsafeMutableRawPointer). We deliberately leak — the probe
// runs for the lifetime of the process and devices are released by IOKit
// on disconnect anyway.
var deviceContexts: [IOHIDDevice: DeviceContext] = [:]
var globalOpts = Options()

// MARK: - Helpers ---------------------------------------------------------

func nowString() -> String {
    let t = Date().timeIntervalSince1970
    let secs = Int(t)
    let ms = Int((t - Double(secs)) * 1000)
    let h = (secs / 3600) % 24
    let m = (secs / 60) % 60
    let s = secs % 60
    return String(format: "%02d:%02d:%02d.%03d", h, m, s, ms)
}

func hexDump(_ bytes: [UInt8]) -> String {
    return bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

func diffHexDump(prev: [UInt8]?, curr: [UInt8]) -> String {
    guard let prev = prev else { return hexDump(curr) }
    var out: [String] = []
    for i in 0..<curr.count {
        if i < prev.count && prev[i] == curr[i] {
            out.append("..")
        } else {
            out.append(String(format: "%02x", curr[i]))
        }
    }
    return out.joined(separator: " ")
}

func cfNumberAsInt(_ ref: AnyObject?) -> Int? {
    guard let cf = ref else { return nil }
    var value: Int = 0
    let n = cf as! CFNumber
    if CFNumberGetValue(n, .intType, &value) {
        return value
    }
    return nil
}

func deviceStringProp(_ device: IOHIDDevice, _ key: CFString) -> String {
    if let s = IOHIDDeviceGetProperty(device, key) as? String { return s }
    return "?"
}

func deviceInterfaceNumber(_ device: IOHIDDevice) -> Int {
    let service = IOHIDDeviceGetService(device)
    if service == IO_OBJECT_NULL { return -1 }

    var entry = service
    IOObjectRetain(entry)

    for _ in 0..<8 {
        if let unmanagedRef = IORegistryEntryCreateCFProperty(entry,
                                                              USB_INTERFACE_NUMBER_KEY,
                                                              kCFAllocatorDefault,
                                                              0) {
            let ref = unmanagedRef.takeRetainedValue()
            var n: Int32 = -1
            if CFGetTypeID(ref) == CFNumberGetTypeID() {
                CFNumberGetValue((ref as! CFNumber), .sInt32Type, &n)
            }
            IOObjectRelease(entry)
            return Int(n)
        }

        var parent: io_registry_entry_t = IO_OBJECT_NULL
        if IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) != KERN_SUCCESS {
            IOObjectRelease(entry)
            return -1
        }
        IOObjectRelease(entry)
        entry = parent
    }

    if entry != IO_OBJECT_NULL {
        IOObjectRelease(entry)
    }
    return -1
}

func tritonInterfaceMatch(vid: Int,
                          pid: Int,
                          usagePage: Int,
                          usage: Int,
                          interfaceNumber: Int) -> (accepted: Bool, reason: String) {
    _ = usage

    if vid != VALVE_VID {
        return (false, "not Valve VID")
    }

    switch pid {
    case PID_USB:
        if interfaceNumber == 0 {
            return (true, "wired USB controller interface 0")
        }
        if usagePage == VENDOR_USAGE_PAGE {
            return (true, "wired USB vendor-page fallback")
        }
        return (false, "wired USB non-controller interface")
    case PID_PUCK:
        if interfaceNumber >= 2 && interfaceNumber <= 5 {
            return (true, "Puck controller slot interface")
        }
        return (false, "Puck non-controller interface")
    case PID_BT:
        return (false, "BLE transport is not supported")
    default:
        return (false, "not a supported Triton PID")
    }
}

// MARK: - Lizard mode control --------------------------------------------

func sendSetSetting(_ device: IOHIDDevice,
                    setting: UInt8,
                    value: UInt16,
                    label: String) {
    var buf = [UInt8](repeating: 0, count: 64)
    buf[0] = FEATURE_REPORT_ID
    buf[1] = CMD_SET_SETTINGS_VALUES
    buf[2] = 3
    buf[3] = setting
    buf[4] = UInt8(value & 0xFF)
    buf[5] = UInt8((value >> 8) & 0xFF)
    let r = buf.withUnsafeBufferPointer { ptr -> IOReturn in
        IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(FEATURE_REPORT_ID), ptr.baseAddress!, ptr.count)
    }
    if r != kIOReturnSuccess {
        FileHandle.standardError.write("[\(nowString())] WARN: SET_SETTINGS \(label) failed: 0x\(String(r, radix: 16))\n".data(using: .utf8)!)
    }
}

func sendLizardModeOff(_ device: IOHIDDevice) {
    sendSetSetting(device, setting: SETTING_LIZARD_MODE,
                   value: LIZARD_MODE_OFF,
                   label: "LIZARD_MODE=OFF")
}

func sendLizardModeOn(_ device: IOHIDDevice) {
    sendSetSetting(device, setting: SETTING_LIZARD_MODE,
                   value: LIZARD_MODE_ON,
                   label: "LIZARD_MODE=ON")
}

func startLizardHeartbeat(_ ctx: DeviceContext) {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
    timer.schedule(deadline: .now() + .milliseconds(HEARTBEAT_INTERVAL_MS),
                   repeating: .milliseconds(HEARTBEAT_INTERVAL_MS))
    timer.setEventHandler {
        sendLizardModeOff(ctx.device)
    }
    timer.resume()
    ctx.lizardHeartbeatTimer = timer
}

// MARK: - Callbacks -------------------------------------------------------

let inputReportCallback: IOHIDReportCallback = { ctxPtr, result, sender, reportType, reportId, report, reportLength in
    guard let ctxPtr = ctxPtr else { return }
    let device = Unmanaged<IOHIDDevice>.fromOpaque(ctxPtr).takeUnretainedValue()
    guard let ctx = deviceContexts[device] else { return }

    let bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))
    let rid = bytes.first ?? 0  // first byte is usually the report ID

    if let filt = globalOpts.filterReportId, filt != rid {
        return
    }

    let line: String
    if globalOpts.diffOnly {
        let prev = ctx.lastReportByReportId[rid]
        line = "[\(nowString())] PID=0x\(String(format: "%04x", ctx.pid)) len=\(reportLength) id=0x\(String(format: "%02x", rid)) | \(diffHexDump(prev: prev, curr: bytes))"
    } else {
        line = "[\(nowString())] PID=0x\(String(format: "%04x", ctx.pid)) len=\(reportLength) id=0x\(String(format: "%02x", rid)) | \(hexDump(bytes))"
    }
    print(line)
    fflush(stdout)
    ctx.lastReportByReportId[rid] = bytes
}

let deviceMatchingCallback: IOHIDDeviceCallback = { _, result, sender, device in
    let vid = cfNumberAsInt(IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString)) ?? 0
    let pid = cfNumberAsInt(IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString)) ?? 0
    let usagePage = cfNumberAsInt(IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString)) ?? 0
    let usage = cfNumberAsInt(IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString)) ?? 0
    let ifaceNum = deviceInterfaceNumber(device)
    let transport = deviceStringProp(device, kIOHIDTransportKey as CFString)
    let product = deviceStringProp(device, kIOHIDProductKey as CFString)

    // Filter: only Triton VID/PIDs
    guard vid == VALVE_VID, TRITON_PIDS.contains(pid) else { return }

    print("""
    [\(nowString())] MATCH product=\"\(product)\" vid=0x\(String(format: "%04x", vid)) pid=0x\(String(format: "%04x", pid)) transport=\(transport) usagePage=0x\(String(format: "%02x", usagePage)) usage=0x\(String(format: "%02x", usage)) iface=\(ifaceNum)
    """)
    fflush(stdout)

    let match = tritonInterfaceMatch(vid: vid,
                                     pid: pid,
                                     usagePage: usagePage,
                                     usage: usage,
                                     interfaceNumber: ifaceNum)
    if !match.accepted {
        print("[\(nowString())]   (skipping: \(match.reason))")
        return
    }
    print("[\(nowString())]   accepted: \(match.reason)")

    let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
    if openResult != kIOReturnSuccess {
        FileHandle.standardError.write("[\(nowString())] WARN: open(seize) failed (0x\(String(openResult, radix: 16))), retrying non-exclusive\n".data(using: .utf8)!)
        let openResult2 = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult2 != kIOReturnSuccess {
            FileHandle.standardError.write("[\(nowString())] ERR: open failed (0x\(String(openResult2, radix: 16))); skipping device\n".data(using: .utf8)!)
            return
        }
    }

    let ctx = DeviceContext(device: device, pid: pid, transport: transport, usagePage: usagePage)
    deviceContexts[device] = ctx

    if globalOpts.disableLizard {
        sendLizardModeOff(device)
        startLizardHeartbeat(ctx)
        print("[\(nowString())]   lizard disabled, heartbeat \(HEARTBEAT_INTERVAL_MS)ms")
    }

    var reportSize = 64
    if let n = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) {
        if let v = cfNumberAsInt(n) { reportSize = v }
    }
    print("[\(nowString())]   maxInputReportSize=\(reportSize)")

    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: reportSize)
    let ctxOpaque = Unmanaged.passUnretained(device).toOpaque()
    IOHIDDeviceRegisterInputReportCallback(device, buffer, reportSize, inputReportCallback, ctxOpaque)
}

let deviceRemovalCallback: IOHIDDeviceCallback = { _, _, _, device in
    if let ctx = deviceContexts[device] {
        ctx.lizardHeartbeatTimer?.cancel()
        deviceContexts.removeValue(forKey: device)
    }
    print("[\(nowString())] REMOVED device")
}

// MARK: - Main ------------------------------------------------------------

globalOpts = parseArgs()

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let matchDict: CFDictionary = [
    kIOHIDVendorIDKey: VALVE_VID
] as CFDictionary
IOHIDManagerSetDeviceMatching(manager, matchDict)
IOHIDManagerRegisterDeviceMatchingCallback(manager, deviceMatchingCallback, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, deviceRemovalCallback, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

let openManagerResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
if openManagerResult != kIOReturnSuccess {
    FileHandle.standardError.write("ERR: IOHIDManagerOpen failed: 0x\(String(openManagerResult, radix: 16))\n".data(using: .utf8)!)
    exit(1)
}

// Clean shutdown on SIGINT — restore lizard if we disabled it.
signal(SIGINT, SIG_IGN)
let sigSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.main)
sigSrc.setEventHandler {
    print("\n[\(nowString())] SIGINT received, shutting down")
    if globalOpts.disableLizard {
        for ctx in deviceContexts.values {
            ctx.lizardHeartbeatTimer?.cancel()
            sendLizardModeOn(ctx.device)
            print("[\(nowString())]   restored lizard mode on pid=0x\(String(format: "%04x", ctx.pid))")
        }
    }
    exit(0)
}
sigSrc.resume()

print("[\(nowString())] hidprobe started — waiting for Steam Controller (VID=0x28DE, PIDs=0x1302/03/04)")
print("[\(nowString())] options: disable-lizard=\(globalOpts.disableLizard) diff=\(globalOpts.diffOnly) filter=\(globalOpts.filterReportId.map { String(format: "0x%02x", $0) } ?? "none")")
CFRunLoopRun()
