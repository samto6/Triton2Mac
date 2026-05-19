// TritonTransport implementation. See TritonTransport.h for the contract.

#import "TritonTransport.h"

#include "TritonTransportMatcher.h"

#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/hid/IOHIDDevice.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/usb/USB.h>
#include <os/log.h>
#include <vector>
#include <unordered_map>

// ----------------------------------------------------------------------------
// Constants
// ----------------------------------------------------------------------------

static constexpr int kValveVID = triton_transport::kValveVID;

// Feature-report protocol — reference behavior from SDL3's verified driver in
// src/joystick/hidapi/SDL_hidapi_steam_triton.c (the dedicated driver for
// the 2026 controller). Key differences from the 2015-era Steam Controller
// protocol that SteamlessController and the older SDL_hidapi_steam.c use:
//
//   - The 2026 model uses NUMBERED feature reports with report ID = 1.
//     buf[0] = 1, message struct lives at buf[1..]. HIDAPI on macOS
//     translates this into IOHIDDeviceSetReport(... reportID=1 ...).
//   - The 2015 CLEAR_DIGITAL_MAPPINGS (0x81) command does NOT work on the
//     2026 hardware — the device stalls the control pipe
//     (kUSBHostReturnPipeStalled, 0xe0005000).
//   - The 2026 protocol disables lizard mode via SET_SETTINGS_VALUES
//     (0x87) with setting SETTING_LIZARD_MODE (enum index 9) set to
//     LIZARD_MODE_OFF (0).
//   - Heartbeat interval is 3000ms in SDL3, not 800ms.
//
// Wire layout of the lizard-disable feature report (64 bytes total):
//   [0]    report ID                  = 0x01
//   [1]    cmd (header.type)          = 0x87 (ID_SET_SETTINGS_VALUES)
//   [2]    payload length             = sizeof(ControllerSetting) = 3
//   [3]    settingNum (uint8)         = 0x09 (SETTING_LIZARD_MODE)
//   [4-5]  settingValue (uint16 LE)   = 0x0000 (LIZARD_MODE_OFF)
//   [6-63] zero-pad

static constexpr uint8_t kFeatureReportID    = 0x01;
static constexpr uint8_t kCmdSetSettingsValues = 0x87;
static constexpr uint8_t kSettingLizardMode  = 0x09;
static constexpr uint16_t kLizardModeOff     = 0x0000;
static constexpr uint16_t kLizardModeOn      = 0x0001;

static constexpr int kLizardHeartbeatMs    = 3000;
static constexpr size_t kFeatureBufferSize = 64;

// ----------------------------------------------------------------------------
// Per-device context
// ----------------------------------------------------------------------------

struct DeviceCtx {
    IOHIDDeviceRef device = nullptr;
    uint16_t productId = 0;
    std::vector<uint8_t> inputBuffer;
    dispatch_source_t heartbeatTimer = nullptr;
    // Set true on the first input report. The lizard-disable heartbeat
    // is skipped for devices where this stays false — for the Puck dongle
    // (pid 0x1304) we open all 4 controller slots (interfaces 2..5),
    // but only the slot with a paired+powered controller produces input.
    // The empty slots' firmware stalls on every SET_SETTINGS, which
    // floods the log with kUSBHostReturnPipeStalled (0xe0005000) — that
    // noise is what this flag silences.
    bool seenInput = false;
};

// ----------------------------------------------------------------------------
// Helpers
// ----------------------------------------------------------------------------

static int cfNumToInt(CFTypeRef ref) {
    if (!ref) return 0;
    int v = 0;
    CFNumberGetValue((CFNumberRef)ref, kCFNumberIntType, &v);
    return v;
}

static int devicePropInt(IOHIDDeviceRef device, CFStringRef key) {
    return cfNumToInt(IOHIDDeviceGetProperty(device, key));
}

// Walk up the IORegistry from the IOHIDDevice's service entry to find
// the USB interface number. On macOS 13+ kUSBInterfaceNumber is no
// longer on the IOHIDDevice itself; it lives on a parent IORegistryEntry
// (typically the IOUSBHostInterface). HIDAPI's PR #534 documents this
// regression. Returns -1 if not found (e.g. for Bluetooth-attached HID).
static int deviceInterfaceNumber(IOHIDDeviceRef device) {
    io_service_t service = IOHIDDeviceGetService(device);
    if (service == MACH_PORT_NULL) return -1;

    io_registry_entry_t entry = service;
    IOObjectRetain(entry);

    for (int depth = 0; depth < 8 && entry != MACH_PORT_NULL; ++depth) {
        CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, CFSTR(kUSBInterfaceNumber),
                                                        kCFAllocatorDefault, 0);
        if (ref) {
            int n = -1;
            if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
                CFNumberGetValue((CFNumberRef)ref, kCFNumberIntType, &n);
            }
            CFRelease(ref);
            IOObjectRelease(entry);
            return n;
        }
        io_registry_entry_t parent = MACH_PORT_NULL;
        if (IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) != KERN_SUCCESS) {
            IOObjectRelease(entry);
            return -1;
        }
        IOObjectRelease(entry);
        entry = parent;
    }
    if (entry != MACH_PORT_NULL) IOObjectRelease(entry);
    return -1;
}

static os_log_t log_handle(void) {
    static os_log_t logger = os_log_create("com.samto6.Triton2Mac.daemon", "transport");
    return logger;
}

// Send a SET_SETTINGS_VALUES feature report with a single setting.
//
// Buffer layout (numbered feature report, ID 0x01):
//   [0]    = 0x01 (report ID)
//   [1]    = 0x87 (ID_SET_SETTINGS_VALUES)
//   [2]    = 3    (payload length = sizeof one ControllerSetting)
//   [3]    = settingNum
//   [4..5] = settingValue (uint16 LE)
//   [6..63]= zero-pad
//
// IOHIDDeviceSetReport on macOS expects the buffer to start with the
// report-ID byte when called with a non-zero reportID parameter — this
// matches HIDAPI's behavior for numbered reports (data[0] != 0).
static IOReturn sendSetSetting(IOHIDDeviceRef device, uint8_t settingNum, uint16_t value) {
    uint8_t buf[kFeatureBufferSize] = {0};
    buf[0] = kFeatureReportID;     // 0x01
    buf[1] = kCmdSetSettingsValues; // 0x87
    buf[2] = 3;                    // length = sizeof(ControllerSetting)
    buf[3] = settingNum;
    buf[4] = (uint8_t)(value & 0xFF);
    buf[5] = (uint8_t)((value >> 8) & 0xFF);
    return IOHIDDeviceSetReport(device,
                                kIOHIDReportTypeFeature,
                                (CFIndex)kFeatureReportID,
                                buf,
                                kFeatureBufferSize);
}

// kUSBHostReturnPipeStalled — kIOKit + sub_iokit_usb + 0x1000.
// The Puck's empty controller slots stall every SET_SETTINGS write
// (the firmware has nothing to forward the request to). We suppress
// the log for this specific code since it's expected and benign;
// any other failure code is still logged.
static constexpr IOReturn kPipeStalled = 0xe0005000;

static void sendLizardModeOff(IOHIDDeviceRef device) {
    IOReturn r = sendSetSetting(device, kSettingLizardMode, kLizardModeOff);
    if (r == kIOReturnSuccess) {
        fprintf(stderr, "[transport]   lizard mode disabled\n");
    } else if (r != kPipeStalled) {
        fprintf(stderr,
                "[transport]   SET_SETTINGS LIZARD_MODE=OFF failed: 0x%x\n", r);
    }
}

static void sendLizardModeOn(IOHIDDeviceRef device) {
    IOReturn r = sendSetSetting(device, kSettingLizardMode, kLizardModeOn);
    if (r != kIOReturnSuccess) {
        fprintf(stderr,
                "[transport]   SET_SETTINGS LIZARD_MODE=ON failed: 0x%x\n", r);
    }
}

// ----------------------------------------------------------------------------
// Forward declarations of C callbacks invoked by IOHIDManager
// ----------------------------------------------------------------------------

static void deviceMatchingCallback_C(void *ctx,
                                     IOReturn result,
                                     void *sender,
                                     IOHIDDeviceRef device);

static void deviceRemovalCallback_C(void *ctx,
                                    IOReturn result,
                                    void *sender,
                                    IOHIDDeviceRef device);

static void inputReportCallback_C(void *ctx,
                                  IOReturn result,
                                  void *sender,
                                  IOHIDReportType type,
                                  uint32_t reportID,
                                  uint8_t *report,
                                  CFIndex reportLength);

// ----------------------------------------------------------------------------
// TritonTransport implementation
// ----------------------------------------------------------------------------

// Threading invariant: every read or write of `_devices` is performed
// under `@synchronized(self)`. The map is touched from three contexts —
// the main run loop (IOHIDManager device-matched / removed / input
// callbacks), the transport's `_queue` (the per-device heartbeat timer
// body), and the haptic pump's queue (`sendOutputReport`). Without the
// lock, an iterator from one queue could be invalidated by a concurrent
// insert/erase on another.
@interface TritonTransport () {
    IOHIDManagerRef _manager;
    dispatch_queue_t _queue;
    std::unordered_map<IOHIDDeviceRef, DeviceCtx> _devices;
    TritonReportCallback _reportCallback;
    TritonStatusCallback _statusCallback;
}
@end

// C callbacks need a way back into the Obj-C object. We pin a single instance
// via a global since the daemon only ever has one transport. (Simpler than
// chasing IOHIDManager's context-pointer API and matches JoyCon2Mac's pattern
// for BLE callbacks.)
static TritonTransport *gTransportInstance = nil;

@implementation TritonTransport

- (instancetype)init {
    if ((self = [super init])) {
        _manager = nullptr;
        _queue = dispatch_queue_create("com.samto6.Triton2Mac.transport", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)setReportCallback:(TritonReportCallback)callback {
    _reportCallback = callback;
}

- (void)setStatusCallback:(TritonStatusCallback)callback {
    _statusCallback = callback;
}

- (BOOL)start {
    if (_manager) return YES;
    gTransportInstance = self;

    _manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!_manager) {
        os_log_error(log_handle(), "IOHIDManagerCreate failed");
        return NO;
    }

    // Match by VID; PID and per-transport interface filtering happens in the
    // matching callback so we can ignore unrelated Valve HID surfaces.
    int vid = kValveVID;
    CFNumberRef vidRef = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &vid);
    const void *keys[] = { CFSTR(kIOHIDVendorIDKey) };
    const void *vals[] = { vidRef };
    CFDictionaryRef matchDict = CFDictionaryCreate(kCFAllocatorDefault,
                                                   keys, vals, 1,
                                                   &kCFTypeDictionaryKeyCallBacks,
                                                   &kCFTypeDictionaryValueCallBacks);
    IOHIDManagerSetDeviceMatching(_manager, matchDict);
    CFRelease(matchDict);
    CFRelease(vidRef);

    IOHIDManagerRegisterDeviceMatchingCallback(_manager, &deviceMatchingCallback_C, (__bridge void *)self);
    IOHIDManagerRegisterDeviceRemovalCallback(_manager, &deviceRemovalCallback_C, (__bridge void *)self);
    IOHIDManagerScheduleWithRunLoop(_manager, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);

    IOReturn openResult = IOHIDManagerOpen(_manager, kIOHIDOptionsTypeNone);
    if (openResult != kIOReturnSuccess) {
        os_log_error(log_handle(), "IOHIDManagerOpen failed: 0x%x", openResult);
        CFRelease(_manager);
        _manager = nullptr;
        return NO;
    }

    os_log(log_handle(), "transport started, matching VID=0x%04x", kValveVID);
    return YES;
}

- (void)stop {
    if (!_manager) return;
    os_log(log_handle(), "transport stopping");

    // Snapshot devices under the lock so we can iterate without holding
    // it through teardownDevice (which re-acquires recursively).
    std::vector<IOHIDDeviceRef> devicesToClose;
    @synchronized(self) {
        devicesToClose.reserve(_devices.size());
        for (auto &kv : _devices) devicesToClose.push_back(kv.first);
    }

    for (auto device : devicesToClose) {
        [self teardownDevice:device restoreLizard:YES];
    }

    IOHIDManagerUnscheduleFromRunLoop(_manager, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    IOHIDManagerClose(_manager, kIOHIDOptionsTypeNone);
    CFRelease(_manager);
    _manager = nullptr;
    gTransportInstance = nil;
}

#pragma mark - Per-device lifecycle

- (void)handleDeviceMatched:(IOHIDDeviceRef)device {
    int vid = devicePropInt(device, CFSTR(kIOHIDVendorIDKey));
    int pid = devicePropInt(device, CFSTR(kIOHIDProductIDKey));
    int usagePage = devicePropInt(device, CFSTR(kIOHIDPrimaryUsagePageKey));
    int usage = devicePropInt(device, CFSTR(kIOHIDPrimaryUsageKey));
    int ifaceNum = deviceInterfaceNumber(device);

    fprintf(stderr,
            "[transport] match candidate vid=0x%04x pid=0x%04x usagePage=0x%x usage=0x%x iface=%d\n",
            vid, pid, usagePage, usage, ifaceNum);

    triton_transport::InterfaceMatch match =
        triton_transport::evaluateInterface(vid, pid, usagePage, usage, ifaceNum);
    if (!match.accepted) {
        fprintf(stderr, "[transport]   skipping: %s\n", match.reason);
        return;
    }

    // Per-PID interface filter, per SDL3's verified
    // SDL_hidapi_steam_triton.c driver and observed macOS enumeration:
    //
    //   USB (0x1302): accept interface 0. macOS can expose this as a
    //     Generic Desktop Mouse collection (usagePage=0x1, usage=0x2)
    //     even though the Triton protocol reports and SET_SETTINGS feature
    //     reports live on that same HID surface. Keep vendor-page matching as
    //     a fallback for firmware/OS combinations that expose 0xff00.
    //
    //   Puck (0x1304): 4 paired-controller slots on USB interfaces 2..5;
    //     macOS enumerates them as Generic-Desktop Mouse collections
    //     (usagePage=0x1) because that's the primary collection of the
    //     descriptor, but the controller's vendor protocol — including
    //     SET_SETTINGS_VALUES and the 0x42 input reports — is accessible
    //     on those same interfaces. Interface 6 is the dongle's own
    //     management interface and only emits 0x79 status reports; SDL3
    //     ignores it.
    //
    //   BLE (0x1303): not yet supported.
    fprintf(stderr, "[transport] opening pid=0x%04x iface=%d (%s)\n",
            pid, ifaceNum, match.reason);

    IOReturn openResult = IOHIDDeviceOpen(device, kIOHIDOptionsTypeSeizeDevice);
    if (openResult != kIOReturnSuccess) {
        fprintf(stderr,
                "[transport]   seize open failed (0x%x), retrying non-exclusive\n",
                openResult);
        openResult = IOHIDDeviceOpen(device, kIOHIDOptionsTypeNone);
        if (openResult != kIOReturnSuccess) {
            fprintf(stderr,
                    "[transport]   non-exclusive open ALSO failed (0x%x); skipping device\n",
                    openResult);
            if (openResult == kIOReturnNotPermitted) {
                fprintf(stderr,
                        "[transport]   ↳ kIOReturnNotPermitted usually means Input Monitoring permission is missing.\n");
                fprintf(stderr,
                        "[transport]     System Settings → Privacy & Security → Input Monitoring → add\n");
                fprintf(stderr,
                        "[transport]     /Applications/Triton2Mac.app/Contents/Helpers/Triton2MacDaemon.app and toggle on.\n");
            }
            return;
        }
        fprintf(stderr, "[transport]   non-exclusive open OK\n");
    } else {
        fprintf(stderr, "[transport]   seize open OK\n");
    }

    // Log report descriptor sizes — useful for debugging feature report
    // failures (the buffer length we send to IOHIDDeviceSetReport may
    // need to match the descriptor-declared size exactly).
    int maxIn  = devicePropInt(device, CFSTR(kIOHIDMaxInputReportSizeKey));
    int maxOut = devicePropInt(device, CFSTR(kIOHIDMaxOutputReportSizeKey));
    int maxFea = devicePropInt(device, CFSTR(kIOHIDMaxFeatureReportSizeKey));
    fprintf(stderr,
            "[transport]   report sizes: in=%d out=%d feature=%d\n",
            maxIn, maxOut, maxFea);

    DeviceCtx ctx;
    ctx.device = device;
    ctx.productId = (uint16_t)pid;

    int maxInputSize = devicePropInt(device, CFSTR(kIOHIDMaxInputReportSizeKey));
    if (maxInputSize <= 0) maxInputSize = 64;
    ctx.inputBuffer.assign((size_t)maxInputSize, 0);

    // Send lizard-disable before registering input callback so the first
    // reports we capture are real gamepad reports, not initial kbd/mouse
    // noise.
    sendLizardModeOff(device);

    // 3-second heartbeat refreshes the SETTING_LIZARD_MODE=OFF setting.
    // Per SDL3's SDL_hidapi_steam_triton.c the firmware re-engages
    // lizard mode if the setting isn't refreshed periodically.
    dispatch_source_t timer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, kLizardHeartbeatMs * NSEC_PER_MSEC),
                              kLizardHeartbeatMs * NSEC_PER_MSEC,
                              200 * NSEC_PER_MSEC);
    IOHIDDeviceRef deviceRef = device;  // capture for block
    __weak TritonTransport *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        // Only heartbeat slots that have produced input. The Puck's empty
        // slots stall every SET_SETTINGS; skipping them keeps the log
        // clean and saves the wasted USB traffic.
        TritonTransport *strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL shouldHeartbeat = NO;
        @synchronized(strongSelf) {
            auto it = strongSelf->_devices.find(deviceRef);
            if (it != strongSelf->_devices.end() && it->second.seenInput) {
                shouldHeartbeat = YES;
            }
        }
        if (shouldHeartbeat) sendLizardModeOff(deviceRef);
    });
    ctx.heartbeatTimer = timer;

    // Insert the entry and read back its inputBuffer's stable pointer
    // under one lock so a concurrent teardown can't move-out the vector
    // between insert and pointer-read. The pointer remains valid until
    // teardownDevice unregisters the callback (which IOKit serializes
    // against in-flight callback delivery).
    uint8_t *bufPtr = nullptr;
    size_t   bufLen = 0;
    @synchronized(self) {
        _devices[device] = std::move(ctx);
        bufPtr = _devices[device].inputBuffer.data();
        bufLen = _devices[device].inputBuffer.size();
    }
    dispatch_resume(timer);

    IOHIDDeviceRegisterInputReportCallback(
        device,
        bufPtr,
        (CFIndex)bufLen,
        &inputReportCallback_C,
        (__bridge void *)self);

    if (_statusCallback) {
        uint16_t pid16 = (uint16_t)pid;
        TritonStatusCallback cb = _statusCallback;
        dispatch_async(_queue, ^{
            cb(pid16, true);
        });
    }
}

- (void)teardownDevice:(IOHIDDeviceRef)device restoreLizard:(BOOL)restoreLizard {
    DeviceCtx ctx;
    BOOL found = NO;
    @synchronized(self) {
        auto it = _devices.find(device);
        if (it == _devices.end()) return;
        ctx = std::move(it->second);
        _devices.erase(it);
        found = YES;
    }
    if (!found) return;  // defensive; the early return above already handled it

    if (ctx.heartbeatTimer) {
        dispatch_source_cancel(ctx.heartbeatTimer);
        ctx.heartbeatTimer = nullptr;
    }

    // Unregister the callback before tearing down the buffer. IOHID's
    // declaration marks the report buffer nonnull even for unregister calls,
    // so pass the still-owned buffer back with a null callback.
    if (!ctx.inputBuffer.empty()) {
        IOHIDDeviceRegisterInputReportCallback(device,
                                               ctx.inputBuffer.data(),
                                               (CFIndex)ctx.inputBuffer.size(),
                                               nullptr,
                                               nullptr);
    }

    if (restoreLizard) {
        sendLizardModeOn(device);
    }

    IOHIDDeviceClose(device, kIOHIDOptionsTypeNone);

    if (_statusCallback) {
        uint16_t pid16 = ctx.productId;
        TritonStatusCallback cb = _statusCallback;
        dispatch_async(_queue, ^{
            cb(pid16, false);
        });
    }
}

- (void)handleDeviceRemoved:(IOHIDDeviceRef)device {
    os_log(log_handle(), "device removed");
    // On hot-unplug we can't talk to the device, so skip the lizard-restore.
    [self teardownDevice:device restoreLizard:NO];
}

- (void)handleInputReport:(const uint8_t *)data length:(size_t)length device:(IOHIDDeviceRef)device {
    uint16_t pid = 0;
    BOOL wasFirstInput = NO;
    @synchronized(self) {
        auto it = _devices.find(device);
        if (it == _devices.end()) return;
        if (!it->second.seenInput) {
            it->second.seenInput = true;
            wasFirstInput = YES;
        }
        pid = it->second.productId;
    }
    if (wasFirstInput) {
        fprintf(stderr,
                "[transport]   pid=0x%04x slot is active (first input report); "
                "heartbeat for this device is now enabled\n",
                pid);
    }
    uint8_t reportId = (length > 0) ? data[0] : 0;

    if (!_reportCallback) return;
    _reportCallback(pid, reportId, data, length);
}

- (BOOL)sendOutputReport:(uint8_t)reportId
                 payload:(const uint8_t *)bytes
                  length:(size_t)len {
    if (!bytes || len == 0) return NO;

    // Pick the first device that has produced input — the "active slot"
    // (Puck dongle exposes 4 controller slots; only the populated one is
    // worth talking to, and a wired controller has just the one slot).
    // Retain the selected IOHIDDeviceRef under the lock so hot-unplug cannot
    // invalidate the pointer while IOHIDDeviceSetReport is in flight.
    IOHIDDeviceRef target = nullptr;
    @synchronized(self) {
        for (auto &kv : _devices) {
            if (kv.second.seenInput) {
                target = kv.first;
                CFRetain(target);
                break;
            }
        }
    }
    if (!target) return NO;

    IOReturn r = IOHIDDeviceSetReport(target,
                                      kIOHIDReportTypeOutput,
                                      (CFIndex)reportId,
                                      bytes, (CFIndex)len);
    CFRelease(target);
    if (r != kIOReturnSuccess) {
        // Rate-limit the error log so a wedged output path doesn't flood
        // the daemon log. Same pattern as DriverKitClient's other
        // post-failure logs.
        static std::atomic<int> errorCount{0};
        if ((errorCount.fetch_add(1) % 120) == 0) {
            fprintf(stderr,
                    "[transport] sendOutputReport id=0x%02x len=%zu failed: 0x%x\n",
                    reportId, len, r);
        }
        return NO;
    }
    return YES;
}

#pragma mark - C trampolines

static void deviceMatchingCallback_C(void *ctx,
                                     IOReturn result,
                                     void *sender,
                                     IOHIDDeviceRef device) {
    (void)result; (void)sender;
    TritonTransport *self = (__bridge TritonTransport *)ctx;
    [self handleDeviceMatched:device];
}

static void deviceRemovalCallback_C(void *ctx,
                                    IOReturn result,
                                    void *sender,
                                    IOHIDDeviceRef device) {
    (void)result; (void)sender;
    TritonTransport *self = (__bridge TritonTransport *)ctx;
    [self handleDeviceRemoved:device];
}

static void inputReportCallback_C(void *ctx,
                                  IOReturn result,
                                  void *sender,
                                  IOHIDReportType type,
                                  uint32_t reportID,
                                  uint8_t *report,
                                  CFIndex reportLength) {
    (void)result; (void)type; (void)reportID;
    TritonTransport *self = (__bridge TritonTransport *)ctx;
    // `sender` is the IOHIDDeviceRef for this callback.
    IOHIDDeviceRef device = (IOHIDDeviceRef)sender;
    [self handleInputReport:report length:(size_t)reportLength device:device];
}

@end
