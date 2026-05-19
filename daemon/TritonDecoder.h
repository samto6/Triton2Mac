// TritonDecoder — pure protocol parser for the Steam Controller (2026)
// 0x42 input report.
//
// Decodes a raw HID input buffer into a structured TritonState. Pure
// function — no I/O, no global state. Designed for direct unit testing
// with captured byte arrays.
//
// Authoritative layout per SDL3's controller_structs.h: the wire format
// is TritonMTUFull_t (54 bytes including the report-ID byte), which is
// TritonMTUNoQuat_t plus a 4×int16 quaternion at the tail. Field order
// matches SDL_hidapi_steam_triton.c's parser one-for-one — our earlier
// layout (based on SteamlessController notes for the 2015 protocol)
// had the timestamp, IMU, and quaternion positions wrong.
//
//   off  size  field
//     0    1   report id (0x42 wired/Puck, 0x45 BLE)
//     1    1   seq_num
//     2    4   buttons (uint32_t, little-endian)
//     6    2   sTriggerLeft   (int16_t, 0..0x7FFF)
//     8    2   sTriggerRight  (int16_t, 0..0x7FFF)
//    10    2   sLeftStickX    (int16_t, signed)
//    12    2   sLeftStickY    (int16_t, signed; +up — caller must negate
//                              for HID-standard +down convention)
//    14    2   sRightStickX   (int16_t)
//    16    2   sRightStickY   (int16_t, +up)
//    18    2   sLeftPadX      (int16_t)
//    20    2   sLeftPadY      (int16_t, +up)
//    22    2   sPressureLeft  (uint16_t; 0 when not touching)
//    24    2   sRightPadX     (int16_t)
//    26    2   sRightPadY     (int16_t, +up)
//    28    2   sPressureRight (uint16_t)
//    30    4   IMU timestamp  (uint32_t LE; microseconds)
//    34    2   sAccelX        (int16_t; ±32768 ≈ ±2g per SDL3 scaling)
//    36    2   sAccelY        (int16_t)
//    38    2   sAccelZ        (int16_t)
//    40    2   sGyroX         (int16_t; ±32768 ≈ ±2000°/s per SDL3 scaling)
//    42    2   sGyroY         (int16_t)
//    44    2   sGyroZ         (int16_t)
//    46    2   sGyroQuatW     (int16_t; signed Q1.15)
//    48    2   sGyroQuatX     (int16_t)
//    50    2   sGyroQuatY     (int16_t)
//    52    2   sGyroQuatZ     (int16_t)
//
// Battery / wireless status live in separate report IDs (0x43, 0x46),
// not in 0x42, and are decoded by separate consumers if needed.
//
// References:
//   - SDL3 src/joystick/hidapi/SDL_hidapi_steam_triton.c
//   - SDL3 src/joystick/hidapi/steam/controller_structs.h
//     (TritonMTUFull_t, TritonMTUIMU_t)

#pragma once

#include <cstdint>
#include <cstddef>

// ---------------------------------------------------------------------------
// Button bitmask (uint32 read at bytes 2-5, little-endian).
// Bit positions verified against the controller's actual report stream;
// SDL3 treats the same uint32 verbatim.
// ---------------------------------------------------------------------------

// Bit positions empirically verified in the user's gamepad tester
// (matched SteamlessController's documentation for the 2026 model).
enum TritonButton : uint32_t {
    TRITON_BTN_A             = 1u <<  0,
    TRITON_BTN_B             = 1u <<  1,
    TRITON_BTN_X             = 1u <<  2,
    TRITON_BTN_Y             = 1u <<  3,
    TRITON_BTN_LB            = 1u <<  4,   // left shoulder (digital)
    TRITON_BTN_RB            = 1u <<  5,   // right shoulder (digital)
    TRITON_BTN_LSCLICK       = 1u <<  6,
    TRITON_BTN_RSCLICK       = 1u <<  7,
    TRITON_BTN_DPAD_UP       = 1u <<  8,
    TRITON_BTN_DPAD_DOWN     = 1u <<  9,
    TRITON_BTN_DPAD_LEFT     = 1u << 10,
    TRITON_BTN_DPAD_RIGHT    = 1u << 11,
    TRITON_BTN_VIEW          = 1u << 12,
    TRITON_BTN_MENU          = 1u << 13,
    TRITON_BTN_STEAM         = 1u << 14,
    TRITON_BTN_L4            = 1u << 15,
    TRITON_BTN_L5            = 1u << 16,
    TRITON_BTN_R4            = 1u << 17,
    TRITON_BTN_R5            = 1u << 18,
    TRITON_BTN_LS_TOUCH      = 1u << 19,
    TRITON_BTN_RS_TOUCH      = 1u << 20,
    TRITON_BTN_LPAD_ACTIVE   = 1u << 21,
    TRITON_BTN_LPAD_HARD     = 1u << 22,
    TRITON_BTN_RPAD_ACTIVE   = 1u << 23,
    TRITON_BTN_LT_FULL       = 1u << 24,
    TRITON_BTN_RT_FULL       = 1u << 25,
    TRITON_BTN_GRIP_LT       = 1u << 26,
    TRITON_BTN_GRIP_RT       = 1u << 27,
};

// ---------------------------------------------------------------------------
// Decoded state
// ---------------------------------------------------------------------------

struct TritonTrackpad {
    int16_t  x = 0;        // signed position; meaningful only when touching
    int16_t  y = 0;
    uint16_t pressure = 0; // 0 when not in contact
    bool     touching = false;
};

struct TritonState {
    uint8_t  sequence = 0;
    uint32_t buttons = 0;

    int16_t leftStickX = 0,  leftStickY = 0;
    int16_t rightStickX = 0, rightStickY = 0;
    int16_t leftTrigger = 0, rightTrigger = 0;  // 0..0x7FFF

    TritonTrackpad leftPad;
    TritonTrackpad rightPad;

    uint32_t imuTimestamp = 0;
    int16_t accelX = 0, accelY = 0, accelZ = 0;
    int16_t gyroX  = 0, gyroY  = 0, gyroZ  = 0;
    int16_t quatW = 0, quatX = 0, quatY = 0, quatZ = 0;
};

// ---------------------------------------------------------------------------
// Battery / power status (report ID 0x43)
// ---------------------------------------------------------------------------
//
// Layout per SDL3 `TritonBatteryStatus_t` in
// src/joystick/hidapi/steam/controller_structs.h. Unlike the 0x42 input
// report, 0x43 does NOT carry a seq_num — the struct fields begin
// immediately after the report-ID byte. Total wire size is 15 bytes
// (1 byte ID + 14 byte struct).
//
//   off  size  field
//     0    1   report id (0x43)
//     1    1   ucChargeState (TritonChargeState enum)
//     2    1   ucBatteryLevel (percent 0..100)
//     3    2   sBatteryVoltage (uint16 LE, millivolts)
//     5    2   sSystemVoltage  (uint16 LE, millivolts)
//     7    2   sInputVoltage   (uint16 LE, millivolts)
//     9    2   sCurrent        (int16 LE, mA; negative when discharging on
//                                some hardware, positive when charging)
//    11    2   sInputCurrent   (int16 LE, mA)
//    13    2   sTemperature    (int16 LE; SDL3 doesn't document units —
//                                surfaced as raw; calibrate empirically)
//
// Verified on Puck dongle (PID 0x1304) 2026-05-15: 15-byte report,
// no seq_num. Reported on first emission rather than per-frame.

enum TritonChargeState : uint8_t {
    TRITON_CHARGE_RESET         = 0,
    TRITON_CHARGE_DISCHARGING   = 1,
    TRITON_CHARGE_CHARGING      = 2,
    TRITON_CHARGE_SRC_VALIDATE  = 3,
    TRITON_CHARGE_DONE          = 4,
};

struct TritonBatteryState {
    uint8_t  chargeState = TRITON_CHARGE_RESET;
    uint8_t  percent     = 0;
    uint16_t batteryMillivolts = 0;
    uint16_t systemMillivolts  = 0;
    uint16_t inputMillivolts   = 0;
    int16_t  currentMilliamps      = 0;
    int16_t  inputCurrentMilliamps = 0;
    int16_t  temperatureRaw        = 0;
};

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

static constexpr uint8_t TRITON_REPORT_ID_INPUT     = 0x42;
static constexpr uint8_t TRITON_REPORT_ID_INPUT_BLE = 0x45;
static constexpr uint8_t TRITON_REPORT_ID_BATTERY   = 0x43;
static constexpr size_t  TRITON_REPORT_SIZE         = 54;
static constexpr size_t  TRITON_BATTERY_REPORT_SIZE = 15;

// ---------------------------------------------------------------------------
// Decoders
// ---------------------------------------------------------------------------

bool tritonDecode(const uint8_t *report, size_t length, TritonState &out);
bool tritonDecodeBattery(const uint8_t *report, size_t length, TritonBatteryState &out);
