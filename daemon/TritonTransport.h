// TritonTransport — IOHIDManager wrapper for the Steam Controller (2026)
//
// Responsibilities:
//   - Match VID 0x28DE PIDs 0x1302 (USB) and 0x1304 (Puck dongle). BLE
//     (0x1303) is not yet supported.
//   - On match: open the controller protocol HID interface (wired USB
//     interface 0, Puck slot interfaces 2-5, or a wired vendor-page
//     fallback), attempt kIOHIDOptionsTypeSeizeDevice with non-exclusive
//     fallback.
//   - Disable the controller's firmware-level keyboard/mouse emulation
//     by sending SET_SETTINGS_VALUES (cmd 0x87) with SETTING_LIZARD_MODE
//     (0x09) set to LIZARD_MODE_OFF (0x0000), as a numbered feature
//     report (ID 0x01).
//   - Heartbeat the lizard-disable setting every 3000ms — firmware
//     re-engages lizard mode otherwise.
//   - Forward every input report to a registered callback via a serial
//     GCD queue.
//   - On stop: cancel heartbeats, restore lizard mode via
//     SET_SETTINGS_VALUES with LIZARD_MODE_ON (0x0001), close devices.
//
// Protocol reference: SDL3's src/joystick/hidapi/SDL_hidapi_steam_triton.c.

#pragma once

#import <Foundation/Foundation.h>
#include <functional>
#include <cstdint>

// Callback signatures used by the daemon to receive reports and events.
// Callbacks are invoked on TritonTransport's internal serial dispatch queue
// (one queue shared across all attached devices).
typedef std::function<void(uint16_t productId,
                           uint8_t reportId,
                           const uint8_t *report,
                           size_t length)> TritonReportCallback;

typedef std::function<void(uint16_t productId,
                           bool connected)> TritonStatusCallback;

@interface TritonTransport : NSObject

// Configure callbacks before calling -start.
- (void)setReportCallback:(TritonReportCallback)callback;
- (void)setStatusCallback:(TritonStatusCallback)callback;

// Begin matching Steam Controller devices on the current CFRunLoop.
// Returns NO if the underlying IOHIDManager cannot be opened.
- (BOOL)start;

// Cancel heartbeats, restore lizard mode on every attached device, close
// open devices, and tear down the IOHIDManager. Safe to call from any
// thread.
- (void)stop;

// Send a HID OUTPUT report to the currently-active controller (the first
// matched device that has produced an input report). Returns NO if no
// active device is available or if IOHIDDeviceSetReport rejects the
// payload. Thread-safe; can be called from any GCD queue.
//
// Used by the haptic pump to forward rumble output reports (report ID
// 0x80) — different from feature reports (the existing internal
// sendSetSetting path that drives lizard-disable). The `reportId` byte
// is passed both as the IOHIDDeviceSetReport reportID parameter AND
// expected to be the first byte of `bytes` per macOS convention.
- (BOOL)sendOutputReport:(uint8_t)reportId
                 payload:(const uint8_t *)bytes
                  length:(size_t)len;

@end
