// TritonDecoder implementation. See TritonDecoder.h for the byte-by-byte
// reference; this file implements that layout one-for-one. Each field
// offset matches SDL3's TritonMTUFull_t parser in
// src/joystick/hidapi/SDL_hidapi_steam_triton.c.

#include "TritonDecoder.h"

namespace {

inline int16_t rd_i16(const uint8_t *p) {
    return (int16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

inline uint16_t rd_u16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

inline uint32_t rd_u32(const uint8_t *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
}

} // namespace

bool tritonDecode(const uint8_t *report, size_t length, TritonState &out) {
    if (length < TRITON_REPORT_SIZE) return false;
    if (report[0] != TRITON_REPORT_ID_INPUT
        && report[0] != TRITON_REPORT_ID_INPUT_BLE) {
        return false;
    }

    out = TritonState{};
    out.sequence = report[1];

    // Buttons — bytes 2..5 are a uint32 in the wire format, but our
    // enum values are sequential (1<<0 .. 1<<27) and were derived
    // empirically from per-byte hit-testing during the initial bring-up
    // (verified by the user's gamepad tester registering A/B/X/Y/dpad
    // correctly). Preserve that mapping: decode per-byte, accumulate
    // into the sequential bitmask.
    const uint8_t b2 = report[2];
    const uint8_t b3 = report[3];
    const uint8_t b4 = report[4];
    const uint8_t b5 = report[5];

    uint32_t btn = 0;
    if (b2 & 0x01) btn |= TRITON_BTN_A;
    if (b2 & 0x02) btn |= TRITON_BTN_B;
    if (b2 & 0x04) btn |= TRITON_BTN_X;
    if (b2 & 0x08) btn |= TRITON_BTN_Y;
    if (b2 & 0x20) btn |= TRITON_BTN_RSCLICK;
    if (b2 & 0x40) btn |= TRITON_BTN_MENU;
    if (b2 & 0x80) btn |= TRITON_BTN_R4;

    if (b3 & 0x01) btn |= TRITON_BTN_R5;
    if (b3 & 0x02) btn |= TRITON_BTN_RB;
    if (b3 & 0x04) btn |= TRITON_BTN_DPAD_DOWN;
    if (b3 & 0x08) btn |= TRITON_BTN_DPAD_RIGHT;
    if (b3 & 0x10) btn |= TRITON_BTN_DPAD_LEFT;
    if (b3 & 0x20) btn |= TRITON_BTN_DPAD_UP;
    if (b3 & 0x40) btn |= TRITON_BTN_VIEW;
    if (b3 & 0x80) btn |= TRITON_BTN_LSCLICK;

    if (b4 & 0x01) btn |= TRITON_BTN_STEAM;
    if (b4 & 0x02) btn |= TRITON_BTN_L4;
    if (b4 & 0x04) btn |= TRITON_BTN_L5;
    if (b4 & 0x08) btn |= TRITON_BTN_LB;
    if (b4 & 0x10) btn |= TRITON_BTN_RS_TOUCH;
    if (b4 & 0x20) btn |= TRITON_BTN_RPAD_ACTIVE;
    if (b4 & 0x80) btn |= TRITON_BTN_RT_FULL;

    if (b5 & 0x01) btn |= TRITON_BTN_LS_TOUCH;
    if (b5 & 0x02) btn |= TRITON_BTN_LPAD_ACTIVE;
    if (b5 & 0x04) btn |= TRITON_BTN_LPAD_HARD;
    if (b5 & 0x10) btn |= TRITON_BTN_GRIP_RT;
    if (b5 & 0x20) btn |= TRITON_BTN_GRIP_LT;

    out.buttons = btn;

    // Triggers, sticks: int16 LE.
    out.leftTrigger  = rd_i16(&report[6]);
    out.rightTrigger = rd_i16(&report[8]);

    // Synthesize LT_FULL from analog (the controller doesn't expose a
    // separate "left trigger fully pressed" button bit — only RT has
    // RT_FULL in the bitmask).
    if (out.leftTrigger >= 0x7F00) out.buttons |= TRITON_BTN_LT_FULL;

    out.leftStickX  = rd_i16(&report[10]);
    out.leftStickY  = rd_i16(&report[12]);
    out.rightStickX = rd_i16(&report[14]);
    out.rightStickY = rd_i16(&report[16]);

    // Trackpads. Position is meaningful only when touching; pressure is
    // unsigned 0..0xFFFF.
    out.leftPad.x        = rd_i16(&report[18]);
    out.leftPad.y        = rd_i16(&report[20]);
    out.leftPad.pressure = rd_u16(&report[22]);
    out.leftPad.touching = out.leftPad.pressure > 0
                        || (out.buttons & TRITON_BTN_LPAD_ACTIVE) != 0;

    out.rightPad.x        = rd_i16(&report[24]);
    out.rightPad.y        = rd_i16(&report[26]);
    out.rightPad.pressure = rd_u16(&report[28]);
    out.rightPad.touching = out.rightPad.pressure > 0
                         || (out.buttons & TRITON_BTN_RPAD_ACTIVE) != 0;

    // IMU section (TritonMTUIMU_t at offset 30):
    //   uint32 timestamp; accel x/y/z; gyro x/y/z; quaternion w/x/y/z
    out.imuTimestamp = rd_u32(&report[30]);
    out.accelX = rd_i16(&report[34]);
    out.accelY = rd_i16(&report[36]);
    out.accelZ = rd_i16(&report[38]);
    out.gyroX  = rd_i16(&report[40]);
    out.gyroY  = rd_i16(&report[42]);
    out.gyroZ  = rd_i16(&report[44]);
    out.quatW  = rd_i16(&report[46]);
    out.quatX  = rd_i16(&report[48]);
    out.quatY  = rd_i16(&report[50]);
    out.quatZ  = rd_i16(&report[52]);

    return true;
}

bool tritonDecodeBattery(const uint8_t *report, size_t length, TritonBatteryState &out) {
    if (length < TRITON_BATTERY_REPORT_SIZE) return false;
    if (report[0] != TRITON_REPORT_ID_BATTERY) return false;

    out = TritonBatteryState{};
    out.chargeState           = report[1];
    out.percent               = report[2];
    out.batteryMillivolts     = rd_u16(&report[3]);
    out.systemMillivolts      = rd_u16(&report[5]);
    out.inputMillivolts       = rd_u16(&report[7]);
    out.currentMilliamps      = rd_i16(&report[9]);
    out.inputCurrentMilliamps = rd_i16(&report[11]);
    out.temperatureRaw        = rd_i16(&report[13]);
    return true;
}
