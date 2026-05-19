// HapticPump — forwards game-driven rumble (and on-demand test pulses)
// from the virtual DualSense dext to the physical Steam Controller.
//
// Pipeline:
//   game → macOS GameController → virtual DualSense (dext) → game writes
//     a DualSense output report → dext extracts rumble bytes into an
//     atomic snapshot → the daemon polls that snapshot at 60 Hz here
//     → HapticPump translates uint8 lowFreq/highFreq into a 10-byte
//     HID OUTPUT report ID 0x80 (ID_OUT_REPORT_HAPTIC_RUMBLE) → sent to
//     the controller via TritonTransport.sendOutputReport.
//
// Wire-format reference: SDL3 src/joystick/hidapi/SDL_hidapi_steam_triton.c
// (HIDAPI_DriverSteamTriton_RumbleJoystick) and
// src/joystick/hidapi/steam/controller_structs.h (MsgHapticRumble /
// OutputReportMsg). Notably: the 2026 Triton does NOT use the older
// Steam Controller's feature-report 0xEA for rumble — it uses output
// reports 0x80..0x86, of which 0x80 is rumble.
//
// Hardware safety timeout: the controller stops rumbling after ~50 ms of
// no rumble command. SDL3 resends every 40 ms while active; we do the
// same (at 60 Hz our timer fires every ~16.67 ms, so a "≥ 40 ms since
// last send" check triggers a resend on every ~3rd tick).

#ifndef HAPTIC_PUMP_H
#define HAPTIC_PUMP_H

#import <Foundation/Foundation.h>
#include <stdint.h>

@class TritonTransport;
@class DriverKitClient;

#ifdef __cplusplus
extern "C" {
#endif

// Spin up the 60 Hz polling pump. Safe to call multiple times; subsequent
// calls are no-ops. The pump captures both refs and uses them for every
// outbound rumble write (transport → controller, driverClient → dext).
// Pass nil to either to disable.
void HapticPump_init(TritonTransport *transport, DriverKitClient *driverClient);

// Synchronously drain the queue, send one final zero-rumble (so any
// in-flight rumble stops within one round-trip), cancel the timer, and
// release resources. Idempotent.
void HapticPump_shutdown(void);

// Fire a fixed-amplitude pulse for `durationMs`. Stays active across
// the pump's 40 ms keep-alive cadence; auto-expires after the duration
// and the pump falls back to dext-sourced game rumble (typically zero).
//
// `leftU16` / `rightU16` are the uint16 motor speeds sent verbatim in
// the 0x80 payload's left.speed and right.speed fields. 0x8000 is half
// power; 0xFFFF is full. Both motors at 0x8000 is the Settings-tab
// Test Vibration default.
//
// Test pulses ignore the user's intensity setting — the Settings-tab
// button is for verifying the hardware path at a known amplitude, not
// for previewing in-game feel.
//
// Safe to call from any thread; the body dispatches to the internal
// queue.
void HapticPump_testPulse(uint32_t durationMs,
                          uint16_t leftU16,
                          uint16_t rightU16);

// User-side rumble intensity. Applies to game-driven rumble read from
// the dext (NOT to test pulses). Scale 0.0 = off, 1.0 = pass-through,
// 2.0 = boost-to-clamp. Clamped to [0.0, 2.0]. Stored on the pump's
// queue; safe to call from any thread.
//
// At 0.0 the pump still writes a final zero-rumble (so a currently-
// rumbling controller stops); subsequent ticks idle-skip.
void HapticPump_setIntensity(float scale);

#ifdef __cplusplus
}
#endif

#endif // HAPTIC_PUMP_H
