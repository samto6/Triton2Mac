#include "VirtualTritonDriver.h"
#include <os/log.h>
#include <stdio.h>
#include <string.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IOMemoryDescriptor.h>
#include <DriverKit/IOMemoryMap.h>
#include <DriverKit/OSArray.h>
#include <DriverKit/OSData.h>
#include <DriverKit/OSDictionary.h>
#include <DriverKit/OSNumber.h>
#include <DriverKit/OSString.h>
#include <DriverKit/OSBoolean.h>
#include <DriverKit/OSAction.h>
#include <DriverKit/IOUserClient.h>
#include <HIDDriverKit/IOHIDDeviceKeys.h>
#include <HIDDriverKit/IOHIDDeviceTypes.h>
#include <HIDDriverKit/IOHIDEventServiceKeys.h>
#include <HIDDriverKit/IOHIDUsageTables.h>

// ---------------------------------------------------------------------------
// Packed wire format for the DualSense input report (ID 1).
// Byte layout MUST match the descriptor byte-for-byte or macOS rejects the
// reports silently.
// ---------------------------------------------------------------------------
struct DualSenseUSBInputReport {
    uint8_t  reportId;          // 1
    uint8_t  leftX;
    uint8_t  leftY;
    uint8_t  rightX;
    uint8_t  rightY;
    uint8_t  leftTrigger;
    uint8_t  rightTrigger;
    uint8_t  counter;
    uint8_t  buttonsHat0;       // low nibble = hat, high nibble = face buttons
    uint8_t  buttons1;
    uint8_t  buttons2;
    uint8_t  buttons3;
    uint8_t  packetSequence[4];
    int16_t  gyroX;
    int16_t  gyroY;
    int16_t  gyroZ;
    int16_t  accelX;
    int16_t  accelY;
    int16_t  accelZ;
    uint32_t sensorTimestamp;
    uint8_t  reserved[32];
} __attribute__((packed));

static_assert(sizeof(DualSenseUSBInputReport) == 64,
              "DualSense USB input report must remain 64 bytes");

// External method selectors. The dext and daemon ship co-versioned in the
// same .app bundle; the wire protocol has no external consumers, so the
// table is kept dense.
enum : uint64_t {
    kVirtualTritonSelectorPostReport = 0,
    kVirtualTritonSelectorCopyRumble = 1,
    kVirtualTritonSelectorCount      = 2
};

enum : uint8_t {
    kDualSenseInputReportId           = 0x01,
    kDualSenseOutputReportId          = 0x02,
    kDualSenseSerialFeatureReportId   = 0x09,
    kDualSenseFirmwareFeatureReportId = 0x20,
    kDualSenseNeutralHat              = 0x08
};

enum : uint32_t {
    kVirtualLocationDualSense = 0x4A433202
};

static_assert(sizeof(TritonHapticReportData) == sizeof(uint64_t),
              "TritonHapticReportData must fit in the atomic rumble snapshot");

static uint64_t g_latestRumbleSnapshot = 0;

static uint64_t PackRumbleReport(uint8_t lowFrequency,
                                 uint8_t highFrequency,
                                 uint32_t sequence) {
    const uint64_t active = (lowFrequency || highFrequency) ? 1ull : 0ull;
    return static_cast<uint64_t>(lowFrequency) |
           (static_cast<uint64_t>(highFrequency) << 8) |
           (active << 16) |
           (static_cast<uint64_t>(sequence) << 32);
}

static TritonHapticReportData UnpackRumbleReport(uint64_t snapshot) {
    TritonHapticReportData report = {};
    report.lowFrequency = static_cast<uint8_t>(snapshot & 0xFF);
    report.highFrequency = static_cast<uint8_t>((snapshot >> 8) & 0xFF);
    report.active = static_cast<uint8_t>((snapshot >> 16) & 0x01);
    report.reserved = 0;
    report.sequence = static_cast<uint32_t>(snapshot >> 32);
    return report;
}

// 6-byte synthetic MAC for the DualSense serial. Initialized once per dext
// launch from ASLR-randomized static addresses run through a splitmix64
// mixer, so it differs across launches (and across hosts, since ASLR
// slides are uncorrelated between machines). The serial is cosmetic —
// Steam/SDL/GameController.framework key controllers by VID/PID, not
// serial — but the previous hardcoded `66:55:44:33:22:11` would have
// been identical across every Triton2Mac install, which is a smell
// worth fixing.
//
// DriverKit doesn't expose <mach/mach_time.h>, hardware RNG, or
// /dev/urandom from a dext context, so the entropy budget is whatever
// the runtime address layout gives us. That's sufficient here: this is
// uniqueness, not secrecy.
//
// Thread-safety: DriverKit serializes service init through IOKit's
// matching dispatcher, so the check-then-init pattern is sufficient.
// (g_latestRumbleSnapshot below relies on the same assumption.)
static uint8_t g_dualSenseSerialMAC[6] = {0};
static bool    g_dualSenseSerialReady  = false;

static const uint8_t * GetDualSenseSerialMAC() {
    if (!g_dualSenseSerialReady) {
        // Mix the address of our own static (slid by ASLR) with the
        // address of this function (slid independently by code-segment
        // ASLR). Together these provide enough entropy for a per-launch
        // unique MAC; an attacker who can read these addresses could
        // recover the serial, but the serial isn't a secret.
        uint64_t z = (uint64_t)(uintptr_t)&g_dualSenseSerialMAC ^
                     ((uint64_t)(uintptr_t)&GetDualSenseSerialMAC << 17);
        for (int i = 0; i < 6; ++i) {
            z += 0x9E3779B97F4A7C15ULL;
            uint64_t x = z;
            x ^= x >> 30; x *= 0xBF58476D1CE4E5B9ULL;
            x ^= x >> 27; x *= 0x94D049BB133111EBULL;
            x ^= x >> 31;
            g_dualSenseSerialMAC[i] = (uint8_t)(x & 0xFF);
        }
        // First octet: set the locally-administered bit (0x02), clear
        // the multicast bit (0x01). The result is a legal LAA unicast
        // MAC.
        g_dualSenseSerialMAC[0] = (g_dualSenseSerialMAC[0] | 0x02) & 0xFE;
        g_dualSenseSerialReady = true;
    }
    return g_dualSenseSerialMAC;
}

static void PublishRumbleReport(uint8_t lowFrequency, uint8_t highFrequency, bool force) {
    uint64_t current = __atomic_load_n(&g_latestRumbleSnapshot, __ATOMIC_ACQUIRE);
    for (;;) {
        TritonHapticReportData previous = UnpackRumbleReport(current);
        if (!force &&
            previous.lowFrequency == lowFrequency &&
            previous.highFrequency == highFrequency) {
            return;
        }

        uint64_t next = PackRumbleReport(lowFrequency,
                                         highFrequency,
                                         previous.sequence + 1);
        if (__atomic_compare_exchange_n(&g_latestRumbleSnapshot,
                                        &current,
                                        next,
                                        true,
                                        __ATOMIC_RELEASE,
                                        __ATOMIC_ACQUIRE)) {
            return;
        }
    }
}

enum : uint32_t {
    kTritonButtonSouth     = 0x000001,
    kTritonButtonEast      = 0x000002,
    kTritonButtonWest      = 0x000004,
    kTritonButtonNorth     = 0x000008,
    kTritonButtonL1        = 0x000010,
    kTritonButtonR1        = 0x000020,
    kTritonButtonL2Digital = 0x000040,
    kTritonButtonR2Digital = 0x000080,
    kTritonButtonBack      = 0x000100,
    kTritonButtonStart     = 0x000200,
    kTritonButtonL3        = 0x000400,
    kTritonButtonR3        = 0x000800,
    kTritonButtonDpadUp    = 0x001000,
    kTritonButtonDpadDown  = 0x002000,
    kTritonButtonDpadLeft  = 0x004000,
    kTritonButtonDpadRight = 0x008000,
    kTritonButtonGuide     = 0x010000,
    kTritonButtonCapture   = 0x020000
};

// ---------------------------------------------------------------------------
// DualSense-compatible HID descriptor: Sony-shaped gamepad (ID 1)
// ---------------------------------------------------------------------------
const uint8_t VirtualDualSenseDescriptor[] = {
    0x05, 0x01,        // Usage Page (Generic Desktop Ctrls)
    0x09, 0x05,        // Usage (Game Pad)
    0xA1, 0x01,        // Collection (Application)

    // Input report 1: 64-byte USB-style DualSense state packet.
    0x85, 0x01,        //   Report ID (1)

    // SDL's PS5 HIDAPI parser consumes these bytes as LX, LY, RX, RY, L2,
    // R2. Chrome's macOS DualSense mapper, however, keys off HID usages and
    // expects raw axes[2]=RX, axes[3]=L2, axes[4]=R2, axes[5]=RY. The usage
    // order below satisfies Chrome without changing the SDL-compatible byte
    // order.
    0x09, 0x30,        //   Usage (X)
    0x09, 0x31,        //   Usage (Y)
    0x09, 0x32,        //   Usage (Z)
    0x09, 0x35,        //   Usage (Rz)
    0x09, 0x33,        //   Usage (Rx)
    0x09, 0x34,        //   Usage (Ry)
    0x15, 0x00,        //   Logical Minimum (0)
    0x26, 0xFF, 0x00,  //   Logical Maximum (255)
    0x75, 0x08,        //   Report Size (8)
    0x95, 0x06,        //   Report Count (6)
    0x81, 0x02,        //   Input (Data,Var,Abs)

    // Packet counter (1 byte)
    0x06, 0x00, 0xFF,  //   Usage Page (Vendor Defined 0xFF00)
    0x09, 0x20,        //   Usage (0x20)
    0x95, 0x01,        //   Report Count (1)
    0x75, 0x08,        //   Report Size (8)
    0x81, 0x02,        //   Input (Data,Var,Abs)

    // D-pad hat in the low nibble of byte 8. Null state allows centered=8.
    0x05, 0x01,        //   Usage Page (Generic Desktop Ctrls)
    0x09, 0x39,        //   Usage (Hat switch)
    0x15, 0x00,        //   Logical Minimum (0)
    0x25, 0x07,        //   Logical Maximum (7)
    0x35, 0x00,        //   Physical Minimum (0)
    0x46, 0x3B, 0x01,  //   Physical Maximum (315)
    0x65, 0x14,        //   Unit (English Rotation, Degrees)
    0x75, 0x04,        //   Report Size (4)
    0x95, 0x01,        //   Report Count (1)
    0x81, 0x42,        //   Input (Data,Var,Abs,Null)
    0x65, 0x00,        //   Unit (None)

    // Face buttons in the high nibble of byte 8.
    0x05, 0x09,        //   Usage Page (Button)
    0x19, 0x01,        //   Usage Minimum (1)
    0x29, 0x04,        //   Usage Maximum (4)
    0x15, 0x00,        //   Logical Minimum (0)
    0x25, 0x01,        //   Logical Maximum (1)
    0x75, 0x01,        //   Report Size (1)
    0x95, 0x04,        //   Report Count (4)
    0x81, 0x02,        //   Input (Data,Var,Abs)

    // Shoulder/menu/stick/PS/touchpad bits in bytes 9 and 10.
    0x19, 0x05,        //   Usage Minimum (5)
    0x29, 0x14,        //   Usage Maximum (20)
    0x95, 0x10,        //   Report Count (16)
    0x75, 0x01,        //   Report Size (1)
    0x81, 0x02,        //   Input (Data,Var,Abs)

    // Remaining bytes: buttons3, packet sequence, inert sensors, timestamp.
    0x06, 0x00, 0xFF,  //   Usage Page (Vendor Defined 0xFF00)
    0x09, 0x21,        //   Usage (0x21)
    0x15, 0x00,        //   Logical Minimum (0)
    0x26, 0xFF, 0x00,  //   Logical Maximum (255)
    0x95, 0x35,        //   Report Count (53)
    0x75, 0x08,        //   Report Size (8)
    0x81, 0x02,        //   Input (Data,Var,Abs)

    // Output report 2: SDL/Apple effects. We parse rumble bytes and ignore LED.
    0x85, 0x02,        //   Report ID (2)
    0x09, 0x22,        //   Usage (0x22)
    0x95, 0x2F,        //   Report Count (47)
    0x75, 0x08,        //   Report Size (8)
    0x91, 0x02,        //   Output (Data,Var,Abs)

    // Feature reports used by common DualSense probing paths.
    0x85, 0x09,        //   Report ID (9)
    0x09, 0x23,        //   Usage (0x23)
    0x95, 0x3F,        //   Report Count (63)
    0x75, 0x08,        //   Report Size (8)
    0xB1, 0x02,        //   Feature (Data,Var,Abs)

    0x85, 0x20,        //   Report ID (32)
    0x09, 0x24,        //   Usage (0x24)
    0x95, 0x3F,        //   Report Count (63)
    0x75, 0x08,        //   Report Size (8)
    0xB1, 0x02,        //   Feature (Data,Var,Abs)

    0xC0               // End Collection
};

static bool HasButton(uint32_t buttons, uint32_t mask) {
    return (buttons & mask) != 0;
}

static uint8_t DualSenseAxisByte(int16_t value) {
    int32_t scaled = static_cast<int32_t>(value) + 32768;
    if (scaled < 0) {
        scaled = 0;
    } else if (scaled > 65535) {
        scaled = 65535;
    }
    return static_cast<uint8_t>(scaled >> 8);
}

static uint8_t DualSenseHat(uint32_t buttons) {
    const bool up    = HasButton(buttons, kTritonButtonDpadUp);
    const bool down  = HasButton(buttons, kTritonButtonDpadDown);
    const bool left  = HasButton(buttons, kTritonButtonDpadLeft);
    const bool right = HasButton(buttons, kTritonButtonDpadRight);

    if ((up && down) || (left && right)) {
        return kDualSenseNeutralHat;
    }
    if (up && right) {
        return 1;
    }
    if (right && down) {
        return 3;
    }
    if (down && left) {
        return 5;
    }
    if (left && up) {
        return 7;
    }
    if (up) {
        return 0;
    }
    if (right) {
        return 2;
    }
    if (down) {
        return 4;
    }
    if (left) {
        return 6;
    }
    return kDualSenseNeutralHat;
}

static kern_return_t CopyBytesToDescriptor(IOMemoryDescriptor * report,
                                           const void * bytes,
                                           size_t byteCount) {
    if (!report || !bytes) {
        return kIOReturnBadArgument;
    }

    uint64_t descriptorLength = 0;
    kern_return_t ret = report->GetLength(&descriptorLength);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if (descriptorLength == 0) {
        return kIOReturnNoMemory;
    }

    uint64_t copyLength = byteCount;
    if (copyLength > descriptorLength) {
        copyLength = descriptorLength;
    }

    IOMemoryMap * map = nullptr;
    ret = report->CreateMapping(kIOMemoryMapCacheModeDefault, 0, 0, copyLength, 0, &map);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if (!map || map->GetAddress() == 0 || map->GetLength() < copyLength) {
        if (map) {
            map->release();
        }
        return kIOReturnNoMemory;
    }

    memcpy((void *)map->GetAddress(), bytes, copyLength);
    map->release();
    return kIOReturnSuccess;
}

static kern_return_t CopyBytesFromDescriptor(IOMemoryDescriptor * report,
                                             void * bytes,
                                             size_t byteCapacity,
                                             size_t * copiedCount) {
    if (!report || !bytes || !copiedCount) {
        return kIOReturnBadArgument;
    }

    *copiedCount = 0;

    uint64_t descriptorLength = 0;
    kern_return_t ret = report->GetLength(&descriptorLength);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if (descriptorLength == 0) {
        return kIOReturnBadArgument;
    }

    uint64_t copyLength = byteCapacity;
    if (copyLength > descriptorLength) {
        copyLength = descriptorLength;
    }

    IOMemoryMap * map = nullptr;
    ret = report->CreateMapping(kIOMemoryMapCacheModeDefault, 0, 0, copyLength, 0, &map);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if (!map || map->GetAddress() == 0 || map->GetLength() < copyLength) {
        if (map) {
            map->release();
        }
        return kIOReturnNoMemory;
    }

    memcpy(bytes, (const void *)map->GetAddress(), copyLength);
    *copiedCount = static_cast<size_t>(copyLength);
    map->release();
    return kIOReturnSuccess;
}

// ===========================================================================
// VirtualTritonDriver — root service matching on IOUserResources
// ===========================================================================

bool VirtualTritonDriver::init() {
    return super::init();
}

void VirtualTritonDriver::free() {
    super::free();
}

kern_return_t VirtualTritonDriver::Start_Impl(IOService * provider) {
    os_log(OS_LOG_DEFAULT, "VirtualTritonDriver::Start enter");

    // SUPERDISPATCH bypasses the IIG RPC table so the call resolves to the
    // actual base-class Start instead of looping back through our own
    // override. Without it we got EXC_BAD_ACCESS / SIGBUS from stack
    // overflow — the dext crashed before RegisterService ran. Karabiner's
    // IMPL(...) macro expands to the same SUPERDISPATCH pattern.
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "VirtualTritonDriver::super::Start failed 0x%x", ret);
        return ret;
    }

    ret = RegisterService();
    os_log(OS_LOG_DEFAULT, "VirtualTritonDriver::RegisterService returned 0x%x", ret);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    os_log(OS_LOG_DEFAULT, "VirtualTritonDriver::Start success, waiting for UserClient");
    return kIOReturnSuccess;
}

kern_return_t VirtualTritonDriver::Stop_Impl(IOService * provider) {
    os_log(OS_LOG_DEFAULT, "VirtualTritonDriver::Stop");
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t VirtualTritonDriver::NewUserClient_Impl(uint32_t type, IOUserClient ** userClient) {
    if (!userClient) {
        return kIOReturnBadArgument;
    }

    // The Info.plist defines a UserClientProperties child personality with
    // IOUserClass=VirtualTritonUserClient; Create() looks that up and
    // instantiates the right class on our behalf.
    IOService * service = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &service);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "VirtualTritonDriver::Create UserClient failed 0x%x", ret);
        return ret;
    }

    VirtualTritonUserClient * client = OSDynamicCast(VirtualTritonUserClient, service);
    if (!client) {
        if (service) {
            service->release();
        }
        return kIOReturnUnsupported;
    }

    // type is unused — the dext publishes one DualSense personality and has
    // no mode switch. Cast silences unused-parameter warnings.
    (void)type;
    *userClient = client;
    return kIOReturnSuccess;
}

// ===========================================================================
// VirtualTritonDualSenseDevice — Sony-shaped gamepad for SDL/GameController
// ===========================================================================

bool VirtualTritonDualSenseDevice::init() {
    return super::init();
}

void VirtualTritonDualSenseDevice::free() {
    super::free();
}

kern_return_t VirtualTritonDualSenseDevice::Start_Impl(IOService * provider) {
    os_log(OS_LOG_DEFAULT, "VirtualTritonDualSenseDevice::Start");

    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "VirtualTritonDualSenseDevice::super::Start failed 0x%x", ret);
        return ret;
    }

    ret = RegisterService();
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "VirtualTritonDualSenseDevice::RegisterService failed 0x%x", ret);
        return ret;
    }

    os_log(OS_LOG_DEFAULT, "VirtualTritonDualSenseDevice ready");
    return kIOReturnSuccess;
}

kern_return_t VirtualTritonDualSenseDevice::Stop_Impl(IOService * provider) {
    os_log(OS_LOG_DEFAULT, "VirtualTritonDualSenseDevice::Stop");
    return Stop(provider, SUPERDISPATCH);
}

OSData * VirtualTritonDualSenseDevice::newReportDescriptor() {
    return OSData::withBytes(VirtualDualSenseDescriptor, sizeof(VirtualDualSenseDescriptor));
}

OSDictionary * VirtualTritonDualSenseDevice::newDeviceDescription() {
    OSDictionary * description = OSDictionary::withCapacity(10);
    if (!description) {
        return nullptr;
    }

    OSNumber * vendor       = OSNumber::withNumber(static_cast<uint32_t>(0x054C), 32); // Sony
    OSNumber * product      = OSNumber::withNumber(static_cast<uint32_t>(0x0CE6), 32); // DualSense
    OSNumber * version      = OSNumber::withNumber(static_cast<uint32_t>(0x0100), 32);
    OSNumber * location     = OSNumber::withNumber(kVirtualLocationDualSense, 32);
    OSString * transport    = OSString::withCString("USB");
    OSString * manufacturer = OSString::withCString("Sony Interactive Entertainment");
    OSString * productName  = OSString::withCString("DualSense Wireless Controller");

    // Serial reads byte-5-first because the on-wire DualSense feature report
    // 0x09 stores the MAC little-end-first (see getReport below). SDL3 and
    // Steam display the reversed string when probing the controller.
    const uint8_t * mac = GetDualSenseSerialMAC();
    char serialBuf[18];
    snprintf(serialBuf, sizeof(serialBuf),
             "%02x:%02x:%02x:%02x:%02x:%02x",
             mac[5], mac[4], mac[3], mac[2], mac[1], mac[0]);
    OSString * serial       = OSString::withCString(serialBuf);

    if (vendor)       { description->setObject(kIOHIDVendorIDKey,       vendor);       vendor->release(); }
    if (product)      { description->setObject(kIOHIDProductIDKey,      product);      product->release(); }
    if (version)      { description->setObject(kIOHIDVersionNumberKey,  version);      version->release(); }
    if (location)     { description->setObject(kIOHIDLocationIDKey,     location);     location->release(); }
    if (transport)    { description->setObject(kIOHIDTransportKey,      transport);    transport->release(); }
    if (manufacturer) { description->setObject(kIOHIDManufacturerKey,   manufacturer); manufacturer->release(); }
    if (productName)  { description->setObject(kIOHIDProductKey,        productName);  productName->release(); }
    if (serial)       { description->setObject(kIOHIDSerialNumberKey,   serial);       serial->release(); }

    return description;
}

kern_return_t VirtualTritonDualSenseDevice::setReport(IOMemoryDescriptor * report, IOHIDReportType reportType, IOOptionBits options, uint32_t completionTimeout, OSAction * action) {
    (void)completionTimeout;
    (void)action;

    if (reportType != kIOHIDReportTypeOutput) {
        return kIOReturnUnsupported;
    }

    uint8_t data[64] = {};
    size_t dataLength = 0;
    kern_return_t ret = CopyBytesFromDescriptor(report, data, sizeof(data), &dataLength);
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    size_t effectsOffset = 0;
    uint8_t reportId = static_cast<uint8_t>(options & 0xFF);
    if (dataLength > 0 && data[0] == kDualSenseOutputReportId) {
        reportId = data[0];
        effectsOffset = 1;
    } else if (reportId == 0) {
        reportId = kDualSenseOutputReportId;
    }

    if (reportId != kDualSenseOutputReportId) {
        return kIOReturnSuccess;
    }

    if (dataLength < effectsOffset + 4) {
        return kIOReturnBadArgument;
    }

    const uint8_t highFrequency = data[effectsOffset + 2];
    const uint8_t lowFrequency  = data[effectsOffset + 3];
    PublishRumbleReport(lowFrequency, highFrequency, false);
    return kIOReturnSuccess;
}

kern_return_t VirtualTritonDualSenseDevice::getReport(IOMemoryDescriptor * report, IOHIDReportType reportType, IOOptionBits options, uint32_t completionTimeout, OSAction * action) {
    (void)completionTimeout;
    (void)action;

    if (reportType != kIOHIDReportTypeFeature) {
        return kIOReturnUnsupported;
    }

    uint8_t feature[64] = {};
    uint8_t reportId = static_cast<uint8_t>(options & 0xFF);
    if (reportId == 0) {
        reportId = kDualSenseSerialFeatureReportId;
    }

    feature[0] = reportId;
    if (reportId == kDualSenseSerialFeatureReportId) {
        memcpy(&feature[1], GetDualSenseSerialMAC(), 6);
    } else if (reportId == kDualSenseFirmwareFeatureReportId) {
        feature[44] = 0x24;
        feature[45] = 0x02;
    }

    return CopyBytesToDescriptor(report, feature, sizeof(feature));
}

kern_return_t VirtualTritonDualSenseDevice::dispatchDualSenseReport(TritonReportData reportData) {
    static uint8_t reportCounter = 0;
    static uint32_t packetSequence = 0;

    const uint32_t buttons = reportData.buttons;

    DualSenseUSBInputReport report = {};
    report.reportId      = kDualSenseInputReportId;
    report.leftX         = DualSenseAxisByte(reportData.stickLX);
    report.leftY         = DualSenseAxisByte(reportData.stickLY);
    report.rightX        = DualSenseAxisByte(reportData.stickRX);
    report.rightY        = DualSenseAxisByte(reportData.stickRY);
    // Steam Controller has true analog triggers (int16 0..0x7FFF). The
    // daemon already pre-scales to uint8 0..255 in TritonReportData;
    // forward verbatim. The previous JoyCon2Mac digital-only fallback
    // (HasButton(buttons, kTritonButtonL2Digital) ? 0xFF : 0x00) was for
    // Joy-Cons which only have button-style triggers and would lose all
    // pressure information from a real analog trigger.
    report.leftTrigger   = reportData.triggerL;
    report.rightTrigger  = reportData.triggerR;
    report.counter       = reportCounter++;
    report.buttonsHat0   = DualSenseHat(buttons);

    if (HasButton(buttons, kTritonButtonWest)) {
        report.buttonsHat0 |= 0x10; // Square
    }
    if (HasButton(buttons, kTritonButtonSouth)) {
        report.buttonsHat0 |= 0x20; // Cross
    }
    if (HasButton(buttons, kTritonButtonEast)) {
        report.buttonsHat0 |= 0x40; // Circle
    }
    if (HasButton(buttons, kTritonButtonNorth)) {
        report.buttonsHat0 |= 0x80; // Triangle
    }

    if (HasButton(buttons, kTritonButtonL1)) {
        report.buttons1 |= 0x01;
    }
    if (HasButton(buttons, kTritonButtonR1)) {
        report.buttons1 |= 0x02;
    }
    if (HasButton(buttons, kTritonButtonL2Digital)) {
        report.buttons1 |= 0x04;
    }
    if (HasButton(buttons, kTritonButtonR2Digital)) {
        report.buttons1 |= 0x08;
    }
    if (HasButton(buttons, kTritonButtonBack)) {
        report.buttons1 |= 0x10;
    }
    if (HasButton(buttons, kTritonButtonStart)) {
        report.buttons1 |= 0x20;
    }
    if (HasButton(buttons, kTritonButtonL3)) {
        report.buttons1 |= 0x40;
    }
    if (HasButton(buttons, kTritonButtonR3)) {
        report.buttons1 |= 0x80;
    }

    if (HasButton(buttons, kTritonButtonGuide)) {
        report.buttons2 |= 0x01;
    }
    if (HasButton(buttons, kTritonButtonCapture)) {
        report.buttons2 |= 0x02;
    }

    memcpy(report.packetSequence, &packetSequence, sizeof(report.packetSequence));
    packetSequence++;

    // IMU: daemon has already remapped axes into DualSense convention,
    // so a straight assignment is correct.
    report.gyroX  = reportData.gyroX;
    report.gyroY  = reportData.gyroY;
    report.gyroZ  = reportData.gyroZ;
    report.accelX = reportData.accelX;
    report.accelY = reportData.accelY;
    report.accelZ = reportData.accelZ;

    IOBufferMemoryDescriptor * md = nullptr;
    kern_return_t ret = IOBufferMemoryDescriptor::Create(kIOMemoryDirectionInOut, sizeof(report), 0, &md);
    if (ret == kIOReturnSuccess && md != nullptr) {
        IOAddressSegment range = {};
        if (md->GetAddressRange(&range) == kIOReturnSuccess &&
            range.address != 0 && range.length >= sizeof(report)) {
            memcpy((void *)range.address, &report, sizeof(report));
            md->SetLength(sizeof(report));
            ret = handleReport(0, md, sizeof(report), kIOHIDReportTypeInput, 0);
        }
        md->release();
    }
    return ret;
}

// ===========================================================================
// VirtualTritonUserClient — bridges the daemon to the DualSense HID device
// ===========================================================================
//
// Owns the DualSense HID child while the daemon is connected. Lifecycle
// follows Karabiner's pattern: Create() the device, retain via ivars,
// terminate + release on user-client teardown.

struct VirtualTritonUserClient_IVars {
    VirtualTritonDualSenseDevice * dualSenseDevice;
    bool authorized;
};

static kern_return_t ensureDualSenseDevice(VirtualTritonUserClient * self);

template <typename Device>
static void terminateAndReleaseDevice(Device *& device) {
    if (!device) {
        return;
    }

    device->Terminate(0);
    device->release();
    device = nullptr;
}

static void releaseDualSenseDevice(VirtualTritonUserClient * self) {
    if (self && self->ivars && self->ivars->dualSenseDevice) {
        terminateAndReleaseDevice(self->ivars->dualSenseDevice);
    }
}

static void releaseHIDDevices(VirtualTritonUserClient * self) {
    if (!self || !self->ivars) {
        return;
    }
    releaseDualSenseDevice(self);
}

#if TRITON2MAC_REQUIRE_DRIVERKIT_USERCLIENT_ACCESS
static constexpr const char * kTritonDriverBundleIdentifier =
    "com.samto6.Triton2Mac.driver";
static constexpr const char * kDriverKitUserClientAccessEntitlement =
    "com.apple.developer.driverkit.userclient-access";

static bool hasDaemonClientEntitlement(VirtualTritonUserClient * self) {
    if (!self) {
        return false;
    }

    OSDictionary * entitlements = nullptr;
    kern_return_t ret = self->CopyClientEntitlements(&entitlements);
    if (ret != kIOReturnSuccess || !entitlements) {
        os_log(OS_LOG_DEFAULT,
               "VirtualTritonUserClient: CopyClientEntitlements failed 0x%x", ret);
        return false;
    }

    OSObject * value = entitlements->getObject(kDriverKitUserClientAccessEntitlement);
    bool authorized = false;
    if (OSArray * allowedDrivers = OSDynamicCast(OSArray, value)) {
        const uint32_t count = allowedDrivers->getCount();
        for (uint32_t i = 0; i < count; ++i) {
            OSString * driverId = OSDynamicCast(OSString, allowedDrivers->getObject(i));
            if (driverId && driverId->isEqualTo(kTritonDriverBundleIdentifier)) {
                authorized = true;
                break;
            }
        }
    }
    entitlements->release();
    return authorized;
}
#endif

bool VirtualTritonUserClient::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(VirtualTritonUserClient_IVars, 1);
    return ivars != nullptr;
}

void VirtualTritonUserClient::free() {
    releaseHIDDevices(this);
    IOSafeDeleteNULL(ivars, VirtualTritonUserClient_IVars, 1);
    super::free();
}

kern_return_t VirtualTritonUserClient::Start_Impl(IOService * provider) {
    os_log(OS_LOG_DEFAULT, "VirtualTritonUserClient::Start");
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "VirtualTritonUserClient::super::Start failed 0x%x", ret);
        return ret;
    }

#if TRITON2MAC_REQUIRE_DRIVERKIT_USERCLIENT_ACCESS
    if (!hasDaemonClientEntitlement(this)) {
        os_log(OS_LOG_DEFAULT,
               "VirtualTritonUserClient::Start denied: missing %s",
               kDriverKitUserClientAccessEntitlement);
        Stop(provider, SUPERDISPATCH);
        return kIOReturnNotPermitted;
    }
#endif
    ivars->authorized = true;

    ret = ensureDualSenseDevice(this);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "VirtualTritonUserClient::ensureDualSenseDevice failed 0x%x", ret);
        releaseHIDDevices(this);
        Stop(provider, SUPERDISPATCH);
        return ret;
    }
    PublishRumbleReport(0, 0, true);
    os_log(OS_LOG_DEFAULT, "VirtualTritonUserClient::Start ready");
    return kIOReturnSuccess;
}

kern_return_t VirtualTritonUserClient::Stop_Impl(IOService * provider) {
    PublishRumbleReport(0, 0, true);
    releaseHIDDevices(this);
    if (ivars) {
        ivars->authorized = false;
    }
    return Stop(provider, SUPERDISPATCH);
}

static kern_return_t ensureDualSenseDevice(VirtualTritonUserClient * self) {
    if (!self || !self->ivars) {
        return kIOReturnBadArgument;
    }
    if (self->ivars->dualSenseDevice != nullptr) {
        return kIOReturnSuccess;
    }

    IOService * created = nullptr;
    kern_return_t kr = self->Create(self, "DualSenseDeviceProperties", &created);
    if (kr != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT,
               "VirtualTritonUserClient: Create(DualSenseDeviceProperties) failed 0x%x", kr);
        return kr;
    }
    VirtualTritonDualSenseDevice * dev = OSDynamicCast(VirtualTritonDualSenseDevice, created);
    if (!dev) {
        os_log(OS_LOG_DEFAULT,
               "VirtualTritonUserClient: DualSense device class mismatch after Create");
        if (created) created->release();
        return kIOReturnUnsupported;
    }

    self->ivars->dualSenseDevice = dev;
    return kIOReturnSuccess;
}

static kern_return_t PostDualSenseReport(OSObject * target, void * reference, IOUserClientMethodArguments * arguments) {
    (void)reference;
    VirtualTritonUserClient * client = OSDynamicCast(VirtualTritonUserClient, target);
    if (!client || !arguments || !arguments->structureInput) {
        return kIOReturnBadArgument;
    }
    const void * bytes = arguments->structureInput->getBytesNoCopy(0, sizeof(TritonReportData));
    if (!bytes) {
        return kIOReturnBadArgument;
    }
    TritonReportData report = {};
    memcpy(&report, bytes, sizeof(report));

    kern_return_t kr = ensureDualSenseDevice(client);
    if (kr != kIOReturnSuccess || !client->ivars || !client->ivars->dualSenseDevice) {
        return kr != kIOReturnSuccess ? kr : kIOReturnNotAttached;
    }
    return client->ivars->dualSenseDevice->dispatchDualSenseReport(report);
}

static kern_return_t CopyRumbleReport(OSObject * target, void * reference, IOUserClientMethodArguments * arguments) {
    (void)target;
    (void)reference;

    if (!arguments) {
        return kIOReturnBadArgument;
    }

    TritonHapticReportData report =
        UnpackRumbleReport(__atomic_load_n(&g_latestRumbleSnapshot, __ATOMIC_ACQUIRE));

    if (arguments->structureOutputDescriptor) {
        return CopyBytesToDescriptor(arguments->structureOutputDescriptor,
                                     &report,
                                     sizeof(report));
    }

    arguments->structureOutput = OSData::withBytes(&report, sizeof(report));
    if (!arguments->structureOutput) {
        return kIOReturnNoMemory;
    }
    return kIOReturnSuccess;
}

kern_return_t VirtualTritonUserClient::ExternalMethod(
    uint64_t selector,
    IOUserClientMethodArguments * arguments,
    const IOUserClientMethodDispatch * dispatch,
    OSObject * target,
    void * reference) {
    static const IOUserClientMethodDispatch dispatchTable[kVirtualTritonSelectorCount] = {
        { PostDualSenseReport, 0, 0, sizeof(TritonReportData), 0, 0 },
        { CopyRumbleReport,    0, 0, 0,                        0, sizeof(TritonHapticReportData) },
    };

    if (selector >= kVirtualTritonSelectorCount) {
        return kIOReturnUnsupported;
    }
    if (!ivars || !ivars->authorized) {
        return kIOReturnNotPermitted;
    }
    return super::ExternalMethod(selector, arguments, &dispatchTable[selector], this, nullptr);
}
