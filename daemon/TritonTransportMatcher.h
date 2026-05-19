// Pure matching rules for Steam Controller (2026) HID interfaces.
//
// Kept independent of IOKit so daemon transport matching can be regression
// tested without real hardware.

#pragma once

namespace triton_transport {

static constexpr int kValveVID = 0x28DE;
static constexpr int kPID_USB = 0x1302;
static constexpr int kPID_BT = 0x1303;
static constexpr int kPID_Puck = 0x1304;
static constexpr int kVendorUsagePage = 0xFF00;

struct InterfaceMatch {
    bool accepted;
    const char *reason;
};

inline InterfaceMatch evaluateInterface(int vid,
                                        int pid,
                                        int usagePage,
                                        int usage,
                                        int interfaceNumber) {
    (void)usage;

    if (vid != kValveVID) {
        return {false, "not Valve VID"};
    }

    switch (pid) {
        case kPID_USB:
            // macOS may expose the wired controller's protocol surface as
            // interface 0 with a Generic Desktop Mouse primary collection
            // (usagePage=0x01, usage=0x02). Older/other firmware may expose a
            // vendor-page collection instead, so keep that fallback.
            if (interfaceNumber == 0) {
                return {true, "wired USB controller interface 0"};
            }
            if (usagePage == kVendorUsagePage) {
                return {true, "wired USB vendor-page fallback"};
            }
            return {false, "wired USB non-controller interface"};

        case kPID_Puck:
            // The Puck exposes four paired-controller slots on interfaces 2-5.
            // Interface 6 is dongle management, and 0/1 are not controller
            // protocol endpoints.
            if (interfaceNumber >= 2 && interfaceNumber <= 5) {
                return {true, "Puck controller slot interface"};
            }
            return {false, "Puck non-controller interface"};

        case kPID_BT:
            return {false, "BLE transport is not supported"};

        default:
            return {false, "not a supported Triton PID"};
    }
}

} // namespace triton_transport
