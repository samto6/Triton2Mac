// decodertest — assertion-based regression tests for TritonDecoder.
//
// Build:  ./build.sh   (or:  clang++ -std=c++17 -I../../daemon \
//                                    ../../daemon/TritonDecoder.cpp \
//                                    decodertest.cpp -o decodertest)
//
// Run:    ./decodertest
//
// Tests are golden-byte-array inputs that exercise each documented field.
// Each FAIL prints the offending case; the runner returns non-zero on
// any failure so this can hook into CI later.

#include "TritonDecoder.h"

#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>

static int g_failures = 0;
static int g_passes = 0;

#define EXPECT(cond, fmt, ...) do { \
    if (cond) { ++g_passes; } \
    else { ++g_failures; std::fprintf(stderr, "FAIL [%s:%d] " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); } \
} while (0)

namespace {

// Construct a baseline 54-byte 0x42 report: report ID set, sequence
// counter at 0, all other bytes zero.
std::array<uint8_t, TRITON_REPORT_SIZE> baseReport() {
    std::array<uint8_t, TRITON_REPORT_SIZE> r{};
    r[0] = TRITON_REPORT_ID_INPUT;
    r[1] = 0;
    return r;
}

void writeI16LE(uint8_t *p, int16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

void writeU16LE(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

void testRejectsShortReport() {
    uint8_t buf[10] = {0x42};
    TritonState st;
    EXPECT(!tritonDecode(buf, sizeof(buf), st), "short report should be rejected");
}

void testRejectsWrongReportId() {
    auto r = baseReport();
    r[0] = 0x41;  // not 0x42
    TritonState st;
    EXPECT(!tritonDecode(r.data(), r.size(), st), "wrong report id should be rejected");
}

void testAcceptsLongerReport() {
    std::array<uint8_t, TRITON_REPORT_SIZE + 16> r{};
    r[0] = TRITON_REPORT_ID_INPUT;
    r[1] = 42;
    TritonState st;
    EXPECT(tritonDecode(r.data(), r.size(), st), "longer-than-spec report should be accepted");
    EXPECT(st.sequence == 42, "sequence counter parsed (got %u, want 42)", st.sequence);
}

void testZeroStateIsNeutral() {
    auto r = baseReport();
    TritonState st;
    EXPECT(tritonDecode(r.data(), r.size(), st), "baseline decode");
    EXPECT(st.buttons == 0, "no buttons set in zero report (got 0x%x)", st.buttons);
    EXPECT(st.leftStickX == 0 && st.leftStickY == 0, "left stick centered");
    EXPECT(st.rightStickX == 0 && st.rightStickY == 0, "right stick centered");
    EXPECT(st.leftTrigger == 0 && st.rightTrigger == 0, "triggers released");
    EXPECT(!st.leftPad.touching && !st.rightPad.touching, "trackpads not touching");
}

void testEachFaceButtonIndependently() {
    struct Case { uint8_t byte2; uint32_t bit; const char *name; };
    Case cases[] = {
        {0x01, TRITON_BTN_A, "A"},
        {0x02, TRITON_BTN_B, "B"},
        {0x04, TRITON_BTN_X, "X"},
        {0x08, TRITON_BTN_Y, "Y"},
    };
    for (auto &c : cases) {
        auto r = baseReport();
        r[2] = c.byte2;
        TritonState st;
        EXPECT(tritonDecode(r.data(), r.size(), st), "%s decode", c.name);
        EXPECT(st.buttons == c.bit, "%s sets exactly its bit (got 0x%x want 0x%x)", c.name, st.buttons, c.bit);
    }
}

void testDpad() {
    struct Case { uint8_t byte3; uint32_t bit; const char *name; };
    Case cases[] = {
        {0x04, TRITON_BTN_DPAD_DOWN,  "DpadDown"},
        {0x08, TRITON_BTN_DPAD_RIGHT, "DpadRight"},
        {0x10, TRITON_BTN_DPAD_LEFT,  "DpadLeft"},
        {0x20, TRITON_BTN_DPAD_UP,    "DpadUp"},
    };
    for (auto &c : cases) {
        auto r = baseReport();
        r[3] = c.byte3;
        TritonState st;
        tritonDecode(r.data(), r.size(), st);
        EXPECT(st.buttons == c.bit, "%s bit only (got 0x%x want 0x%x)", c.name, st.buttons, c.bit);
    }
}

void testPaddles() {
    auto r = baseReport();
    r[2] = 0x80;  // R4
    r[3] = 0x01;  // R5
    r[4] = 0x02 | 0x04;  // L4 | L5
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    uint32_t want = TRITON_BTN_R4 | TRITON_BTN_R5 | TRITON_BTN_L4 | TRITON_BTN_L5;
    EXPECT(st.buttons == want, "all four paddles (got 0x%x want 0x%x)", st.buttons, want);
}

void testTriggers() {
    auto r = baseReport();
    writeI16LE(&r[6], 0x4000);   // left trigger half
    writeI16LE(&r[8], 0x7FFF);   // right trigger full
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    EXPECT(st.leftTrigger == 0x4000, "left trigger half (got %d)", st.leftTrigger);
    EXPECT(st.rightTrigger == 0x7FFF, "right trigger full (got %d)", st.rightTrigger);
    // right-trigger-full digital flag is in b4 bit 0x80; not synthesized from analog
    // for right side (only left), so we set it directly in this test.
    auto r2 = baseReport();
    r2[4] = 0x80;
    TritonState st2;
    tritonDecode(r2.data(), r2.size(), st2);
    EXPECT((st2.buttons & TRITON_BTN_RT_FULL) != 0, "RT_FULL flag set when bit 0x80 in byte 4");
}

void testLeftTriggerFullSynthesizesDigitalFlag() {
    auto r = baseReport();
    writeI16LE(&r[6], 0x7F00);   // at synthesized threshold
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    EXPECT((st.buttons & TRITON_BTN_LT_FULL) != 0, "LT_FULL synthesized at threshold");
}

void testSticks() {
    auto r = baseReport();
    writeI16LE(&r[10], 0x7FFF);    // left X full right
    writeI16LE(&r[12], -32768);    // left Y full down
    writeI16LE(&r[14], -16384);    // right X half left
    writeI16LE(&r[16], 16384);     // right Y half up
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    EXPECT(st.leftStickX == 32767,   "lsx (got %d)", st.leftStickX);
    EXPECT(st.leftStickY == -32768,  "lsy (got %d)", st.leftStickY);
    EXPECT(st.rightStickX == -16384, "rsx (got %d)", st.rightStickX);
    EXPECT(st.rightStickY == 16384,  "rsy (got %d)", st.rightStickY);
}

void testTrackpads() {
    auto r = baseReport();
    writeI16LE(&r[18], 200);
    writeI16LE(&r[20], -150);
    writeU16LE(&r[22], 42);     // left pressure
    writeI16LE(&r[24], -10000);
    writeI16LE(&r[26], 20000);
    writeU16LE(&r[28], 0);      // right pressure zero
    r[5] = 0x02;                // left pad active flag
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    EXPECT(st.leftPad.x == 200 && st.leftPad.y == -150, "left pad xy");
    EXPECT(st.leftPad.pressure == 42, "left pad pressure (got %u)", st.leftPad.pressure);
    EXPECT(st.leftPad.touching, "left pad touching (pressure>0 or active flag)");
    EXPECT(st.rightPad.x == -10000 && st.rightPad.y == 20000, "right pad xy");
    EXPECT(st.rightPad.pressure == 0, "right pad pressure 0");
    EXPECT(!st.rightPad.touching, "right pad not touching when pressure=0 and no flag");
}

void testGripsAndTouchFlags() {
    auto r = baseReport();
    r[4] = 0x10;             // RS touch
    r[5] = 0x01 | 0x10 | 0x20;  // LS touch + grip RT + grip LT
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    EXPECT((st.buttons & TRITON_BTN_RS_TOUCH), "RS touch");
    EXPECT((st.buttons & TRITON_BTN_LS_TOUCH), "LS touch");
    EXPECT((st.buttons & TRITON_BTN_GRIP_RT), "grip RT");
    EXPECT((st.buttons & TRITON_BTN_GRIP_LT), "grip LT");
}

void testIMU() {
    // Authoritative layout per SDL3 TritonMTUIMU_t at offset 30:
    //   [30..33] timestamp, [34..39] accelX/Y/Z, [40..45] gyroX/Y/Z,
    //   [46..53] quaternion W/X/Y/Z
    auto r = baseReport();
    r[30] = 0x78; r[31] = 0x56; r[32] = 0x34; r[33] = 0x12;
    writeI16LE(&r[34], 1024);    // accelX
    writeI16LE(&r[36], -2048);   // accelY
    writeI16LE(&r[38], 4096);    // accelZ
    writeI16LE(&r[40], 8000);    // gyroX
    writeI16LE(&r[42], -1500);   // gyroY
    writeI16LE(&r[44], 250);     // gyroZ
    writeI16LE(&r[46], 16384);   // quatW
    writeI16LE(&r[48], -8192);   // quatX
    writeI16LE(&r[50], 4096);    // quatY
    writeI16LE(&r[52], -2048);   // quatZ
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    EXPECT(st.imuTimestamp == 0x12345678u, "imu timestamp");
    EXPECT(st.accelX == 1024 && st.accelY == -2048 && st.accelZ == 4096, "accel xyz");
    EXPECT(st.gyroX == 8000 && st.gyroY == -1500 && st.gyroZ == 250, "gyro xyz");
    EXPECT(st.quatW == 16384 && st.quatX == -8192
        && st.quatY == 4096   && st.quatZ == -2048, "quaternion wxyz");
}

void testSequenceCounter() {
    auto r = baseReport();
    r[1] = 0xAB;
    TritonState st;
    tritonDecode(r.data(), r.size(), st);
    EXPECT(st.sequence == 0xAB, "sequence (got 0x%x)", st.sequence);
}

// ---- Battery (0x43) report tests ------------------------------------------

std::array<uint8_t, TRITON_BATTERY_REPORT_SIZE> baseBatteryReport() {
    std::array<uint8_t, TRITON_BATTERY_REPORT_SIZE> r{};
    r[0] = TRITON_REPORT_ID_BATTERY;
    return r;
}

void testBatteryRejectsShortReport() {
    uint8_t buf[8] = {TRITON_REPORT_ID_BATTERY};
    TritonBatteryState batt;
    EXPECT(!tritonDecodeBattery(buf, sizeof(buf), batt),
           "short battery report should be rejected");
}

void testBatteryRejectsWrongReportId() {
    auto r = baseBatteryReport();
    r[0] = 0x42;
    TritonBatteryState batt;
    EXPECT(!tritonDecodeBattery(r.data(), r.size(), batt),
           "non-0x43 battery decode should be rejected");
}

void testBatteryFullDischarging() {
    auto r = baseBatteryReport();
    r[1] = TRITON_CHARGE_DISCHARGING;
    r[2] = 100;                                  // percent
    writeU16LE(&r[3], 4150);                     // battery mV
    writeU16LE(&r[5], 3300);                     // system mV
    writeU16LE(&r[7], 0);                        // input mV (not plugged)
    writeI16LE(&r[9], -180);                     // discharging at 180 mA
    writeI16LE(&r[11], 0);                       // no input current
    writeI16LE(&r[13], 245);                     // temperature raw
    TritonBatteryState batt;
    EXPECT(tritonDecodeBattery(r.data(), r.size(), batt),
           "full-discharging battery report should decode");
    EXPECT(batt.chargeState == TRITON_CHARGE_DISCHARGING,
           "charge state (got %u)", batt.chargeState);
    EXPECT(batt.percent == 100, "percent (got %u)", batt.percent);
    EXPECT(batt.batteryMillivolts == 4150, "battery mV (got %u)",
           batt.batteryMillivolts);
    EXPECT(batt.systemMillivolts  == 3300, "system mV");
    EXPECT(batt.inputMillivolts   == 0,    "input mV");
    EXPECT(batt.currentMilliamps      == -180, "current");
    EXPECT(batt.inputCurrentMilliamps == 0,    "input current");
    EXPECT(batt.temperatureRaw == 245, "temperature");
}

void testBatteryCharging() {
    auto r = baseBatteryReport();
    r[1] = TRITON_CHARGE_CHARGING;
    r[2] = 72;
    writeU16LE(&r[3], 3950);
    writeU16LE(&r[5], 3300);
    writeU16LE(&r[7], 5000);                     // 5V USB input
    writeI16LE(&r[9], 350);                      // positive: into battery
    writeI16LE(&r[11], 420);                     // input current
    writeI16LE(&r[13], 310);
    TritonBatteryState batt;
    EXPECT(tritonDecodeBattery(r.data(), r.size(), batt),
           "charging battery report should decode");
    EXPECT(batt.chargeState == TRITON_CHARGE_CHARGING, "charging state");
    EXPECT(batt.percent == 72, "percent");
    EXPECT(batt.inputMillivolts == 5000, "input 5V");
    EXPECT(batt.currentMilliamps == 350, "charge current");
    EXPECT(batt.inputCurrentMilliamps == 420, "input current");
}

// Golden test: the exact 15-byte 0x43 report captured from the user's
// Puck dongle on 2026-05-15. 96% discharging, batt=4116mV, sys=4120mV,
// idle (no current draw). Verifies the no-seq_num layout against real
// hardware bytes, not just hand-constructed test inputs.
void testBatteryRealHardwareSample() {
    const uint8_t r[15] = {
        0x43, 0x01, 0x60, 0x14, 0x10, 0x18, 0x10, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0xac, 0x5d
    };
    TritonBatteryState batt;
    EXPECT(tritonDecodeBattery(r, sizeof(r), batt),
           "captured hardware sample should decode");
    EXPECT(batt.chargeState == TRITON_CHARGE_DISCHARGING,
           "captured: discharging (got %u)", batt.chargeState);
    EXPECT(batt.percent == 0x60, "captured: percent (got %u)", batt.percent);
    EXPECT(batt.batteryMillivolts == 4116, "captured: battery mV (got %u)",
           batt.batteryMillivolts);
    EXPECT(batt.systemMillivolts == 4120, "captured: system mV (got %u)",
           batt.systemMillivolts);
    EXPECT(batt.inputMillivolts == 0, "captured: input mV (got %u)",
           batt.inputMillivolts);
    EXPECT(batt.currentMilliamps == 0, "captured: current (got %d)",
           batt.currentMilliamps);
}

} // namespace

int main() {
    testRejectsShortReport();
    testRejectsWrongReportId();
    testAcceptsLongerReport();
    testZeroStateIsNeutral();
    testEachFaceButtonIndependently();
    testDpad();
    testPaddles();
    testTriggers();
    testLeftTriggerFullSynthesizesDigitalFlag();
    testSticks();
    testTrackpads();
    testGripsAndTouchFlags();
    testIMU();
    testSequenceCounter();
    testBatteryRejectsShortReport();
    testBatteryRejectsWrongReportId();
    testBatteryFullDischarging();
    testBatteryCharging();
    testBatteryRealHardwareSample();

    std::printf("decodertest: %d passed, %d failed\n", g_passes, g_failures);
    return g_failures == 0 ? 0 : 1;
}
