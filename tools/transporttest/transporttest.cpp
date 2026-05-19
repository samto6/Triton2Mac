// transporttest — assertion-based regression tests for Triton HID matching.

#include "TritonTransportMatcher.h"

#include <cstdio>

static int g_failures = 0;
static int g_passes = 0;

#define EXPECT(cond, fmt, ...) do { \
    if (cond) { ++g_passes; } \
    else { ++g_failures; std::fprintf(stderr, "FAIL [%s:%d] " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); } \
} while (0)

namespace {

void expectAccepted(const char *name,
                    int vid,
                    int pid,
                    int usagePage,
                    int usage,
                    int iface) {
    auto match = triton_transport::evaluateInterface(vid, pid, usagePage, usage, iface);
    EXPECT(match.accepted, "%s should be accepted (reason: %s)", name, match.reason);
}

void expectRejected(const char *name,
                    int vid,
                    int pid,
                    int usagePage,
                    int usage,
                    int iface) {
    auto match = triton_transport::evaluateInterface(vid, pid, usagePage, usage, iface);
    EXPECT(!match.accepted, "%s should be rejected", name);
}

void testWiredUsbMouseCollectionIsAccepted() {
    expectAccepted("wired USB interface 0 mouse collection",
                   0x28DE, 0x1302, 0x0001, 0x0002, 0);
}

void testWiredUsbVendorFallbackIsAccepted() {
    expectAccepted("wired USB vendor page fallback",
                   0x28DE, 0x1302, 0xFF00, 0x0001, 3);
}

void testWiredUsbUnrelatedInterfaceIsRejected() {
    expectRejected("wired USB unrelated interface",
                   0x28DE, 0x1302, 0x0001, 0x0006, 1);
}

void testPuckControllerSlotsAreAccepted() {
    for (int iface = 2; iface <= 5; ++iface) {
        expectAccepted("Puck controller slot",
                       0x28DE, 0x1304, 0x0001, 0x0002, iface);
    }
}

void testPuckNonControllerInterfacesAreRejected() {
    expectRejected("Puck interface 0", 0x28DE, 0x1304, 0x0001, 0x0002, 0);
    expectRejected("Puck interface 1", 0x28DE, 0x1304, 0x0001, 0x0002, 1);
    expectRejected("Puck interface 6", 0x28DE, 0x1304, 0x0001, 0x0002, 6);
}

void testUnsupportedDevicesAreRejected() {
    expectRejected("BLE", 0x28DE, 0x1303, 0x0001, 0x0002, 0);
    expectRejected("non-Triton PID", 0x28DE, 0x9999, 0xFF00, 0x0001, 0);
    expectRejected("non-Valve VID", 0x1234, 0x1302, 0x0001, 0x0002, 0);
}

} // namespace

int main() {
    testWiredUsbMouseCollectionIsAccepted();
    testWiredUsbVendorFallbackIsAccepted();
    testWiredUsbUnrelatedInterfaceIsRejected();
    testPuckControllerSlotsAreAccepted();
    testPuckNonControllerInterfacesAreRejected();
    testUnsupportedDevicesAreRejected();

    std::printf("transporttest: %d passed, %d failed\n", g_passes, g_failures);
    return g_failures == 0 ? 0 : 1;
}
