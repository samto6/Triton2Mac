// triton2macd — Triton2Mac daemon entry point.
//
// TritonTransport delivers raw HID input reports to the report callback;
// tritonDecode parses them into TritonState; a hardcoded mapping forms a
// TritonReportData (W3C-style button bitmask + int16 sticks + 8-bit
// triggers) and ships it to the dext via DriverKitClient. The dext
// publishes a single virtual DualSense HID device.
//
// The configurable mapping engine, per-app profile detection, and
// trackpad routing arrive in v1.x. v1.0 deliberately keeps this file
// small so the passthrough path is easy to reason about end-to-end.

#import <Foundation/Foundation.h>
#import "TritonTransport.h"
#import "TritonDecoder.h"
#import "DriverKitClient.h"
#import "JSONIPC.h"
#import "HapticPump.h"

#include <signal.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <algorithm>
#include <atomic>
#include <dispatch/dispatch.h>
#include <cstdio>
#include <cstring>

// ---------------------------------------------------------------------------
// Globals
// ---------------------------------------------------------------------------

static TritonTransport *gTransport = nil;
static DriverKitClient *gDriverClient = nil;
static std::atomic<bool>     gShuttingDown{false};
static std::atomic<uint32_t> gReportCount{0};
static dispatch_source_t gSigintSource = nil;
static dispatch_source_t gSigtermSource = nil;
static bool gDebugRawReports = false;

// Latest decoded battery state. IOHIDManager schedules its input-report
// callbacks on the main run loop (see TritonTransport's
// IOHIDManagerScheduleWithRunLoop call), so handleReport — and these
// writes — run serialized on the main thread. No sync needed. Read by
// handleReport itself when building the state event for emit.
static TritonBatteryState gLatestBattery{};
static bool               gLatestBatteryValid = false;

// ---------------------------------------------------------------------------
// Triton → W3C-Gamepad button mapping
//
// JoyCon2Mac's dext consumes a uint32 button bitmask in W3C standard
// gamepad order (south=0, east=1, west=2, north=3, L1, R1, L2, R2,
// back, start, L3, R3, dpadUp, dpadDown, dpadLeft, dpadRight, guide,
// share). We keep the same layout so the existing DualSense report
// builder in the dext works unchanged.
// ---------------------------------------------------------------------------

static uint32_t w3cButtonsFromTriton(uint32_t b) {
    uint32_t out = 0;
    if (b & TRITON_BTN_A)         out |= (1u <<  0);   // South
    if (b & TRITON_BTN_B)         out |= (1u <<  1);   // East
    if (b & TRITON_BTN_X)         out |= (1u <<  2);   // West
    if (b & TRITON_BTN_Y)         out |= (1u <<  3);   // North
    if (b & TRITON_BTN_LB)        out |= (1u <<  4);   // L1
    if (b & TRITON_BTN_RB)        out |= (1u <<  5);   // R1
    if (b & TRITON_BTN_LT_FULL)   out |= (1u <<  6);   // L2 digital
    if (b & TRITON_BTN_RT_FULL)   out |= (1u <<  7);   // R2 digital
    if (b & TRITON_BTN_VIEW)      out |= (1u <<  8);   // Back/Select
    if (b & TRITON_BTN_MENU)      out |= (1u <<  9);   // Start/Options
    if (b & TRITON_BTN_LSCLICK)   out |= (1u << 10);   // L3
    if (b & TRITON_BTN_RSCLICK)   out |= (1u << 11);   // R3
    if (b & TRITON_BTN_DPAD_UP)   out |= (1u << 12);
    if (b & TRITON_BTN_DPAD_DOWN) out |= (1u << 13);
    if (b & TRITON_BTN_DPAD_LEFT) out |= (1u << 14);
    if (b & TRITON_BTN_DPAD_RIGHT)out |= (1u << 15);
    if (b & TRITON_BTN_STEAM)     out |= (1u << 16);   // Guide

    // Paddles (L4/L5/R4/R5): interim hardcoded bindings. L4/R4 OR into
    // the L3/R3 click bits and L5 ORs into Back/Share, mirroring the
    // default Steam Input layout — those paddles duplicate an already-
    // bound DualSense button. R5 takes the previously-inaccessible W3C
    // bit 17, which the dext (see kTritonButtonCapture in
    // VirtualTritonDriver.cpp) translates to the DualSense touchpad
    // click — the bit most AAA games map to "open map" / scoreboard.
    if (b & TRITON_BTN_L4)        out |= (1u << 10);   // L3 click partner
    if (b & TRITON_BTN_R4)        out |= (1u << 11);   // R3 click partner
    if (b & TRITON_BTN_L5)        out |= (1u <<  8);   // Back/Share partner (with View)
    if (b & TRITON_BTN_R5)        out |= (1u << 17);   // DualSense touchpad click (unique)
    // Grips (TRITON_BTN_GRIP_LT/GRIP_RT) and pad clicks
    // (LPAD_HARD/RPAD_ACTIVE) stay unmapped — they have no obvious
    // Phase-1 destination and are best handled by the mapping engine.
    return out;
}

// ---------------------------------------------------------------------------
// Report callback — fires on TritonTransport's serial dispatch queue
// for every input report from any matched device.
// ---------------------------------------------------------------------------

static void handleReport(uint16_t pid,
                         uint8_t reportId,
                         const uint8_t *report,
                         size_t length) {
    static std::atomic<uint32_t> firstReports{0};

    if (gDebugRawReports) {
        // Log the first sighting of each distinct report ID, regardless of how
        // many 0x42s have streamed past. This raw hex trace can include HID
        // payload bytes, so it is opt-in via --debug-raw-reports.
        static std::atomic<uint32_t> seenIdsBitmap{0};
        if (reportId < 32) {
            uint32_t bit = 1u << reportId;
            uint32_t prev = seenIdsBitmap.fetch_or(bit);
            if (!(prev & bit)) {
                char hex[256] = {0};
                size_t cap = std::min(length, (size_t)40);
                char *p = hex;
                for (size_t i = 0; i < cap; ++i) {
                    p += snprintf(p, sizeof(hex) - (p - hex), "%02x ", report[i]);
                }
                fprintf(stderr,
                        "[triton2macd] FIRST SIGHTING pid=0x%04x id=0x%02x len=%zu : %s%s\n",
                        pid, reportId, length, hex, length > cap ? "..." : "");
            }
        } else {
            // Report IDs >= 32 use a separate bitmap (0x42, 0x79, 0x7b, etc).
            static std::atomic<uint32_t> seenIdsHighBitmap[8]{};
            uint32_t bucket = (reportId - 32) >> 5;
            uint32_t bit = 1u << ((reportId - 32) & 31);
            if (bucket < 8) {
                uint32_t prev = seenIdsHighBitmap[bucket].fetch_or(bit);
                if (!(prev & bit)) {
                    char hex[256] = {0};
                    size_t cap = std::min(length, (size_t)40);
                    char *p = hex;
                    for (size_t i = 0; i < cap; ++i) {
                        p += snprintf(p, sizeof(hex) - (p - hex), "%02x ", report[i]);
                    }
                    fprintf(stderr,
                            "[triton2macd] FIRST SIGHTING pid=0x%04x id=0x%02x len=%zu : %s%s\n",
                            pid, reportId, length, hex, length > cap ? "..." : "");
                }
            }
        }

        // For the first 5 reports of any ID, dump the raw bytes to stderr so
        // we can see exactly what the controller is emitting.
        uint32_t first = firstReports.fetch_add(1);
        if (first < 5) {
            char hex[256] = {0};
            size_t cap = std::min(length, (size_t)32);
            char *p = hex;
            for (size_t i = 0; i < cap; ++i) {
                p += snprintf(p, sizeof(hex) - (p - hex), "%02x ", report[i]);
            }
            fprintf(stderr,
                    "[triton2macd] RAW report #%u pid=0x%04x id=0x%02x len=%zu : %s%s\n",
                    first, pid, reportId, length, hex,
                    length > cap ? "..." : "");
        }
    }

    if (reportId == TRITON_REPORT_ID_BATTERY) {
        TritonBatteryState batt;
        if (!tritonDecodeBattery(report, length, batt)) {
            return;
        }
        // Cache for inclusion in subsequent state events. Touched only
        // from the transport's serial queue, same as handleReport.
        gLatestBattery      = batt;
        gLatestBatteryValid = true;

        // Suppress the per-report flood: log only when percent or charge
        // state changes. Pack both into a single atomic for lock-free
        // exchange-compare; 0xFFFF is an impossible (chargeState<<8 | pct)
        // value so the first sighting always logs.
        static std::atomic<uint16_t> lastSig{0xFFFF};
        uint16_t sig = (uint16_t)((batt.chargeState << 8) | batt.percent);
        if (lastSig.exchange(sig) != sig) {
            const char *stateName = "?";
            switch (batt.chargeState) {
                case TRITON_CHARGE_RESET:        stateName = "Reset";        break;
                case TRITON_CHARGE_DISCHARGING:  stateName = "Discharging";  break;
                case TRITON_CHARGE_CHARGING:     stateName = "Charging";     break;
                case TRITON_CHARGE_SRC_VALIDATE: stateName = "SrcValidate";  break;
                case TRITON_CHARGE_DONE:         stateName = "ChargingDone"; break;
            }
            fprintf(stderr,
                    "[triton2macd] battery: %u%% state=%s batt=%umV sys=%umV in=%umV "
                    "I=%dmA inI=%dmA T=%d\n",
                    batt.percent, stateName,
                    batt.batteryMillivolts, batt.systemMillivolts, batt.inputMillivolts,
                    batt.currentMilliamps, batt.inputCurrentMilliamps,
                    batt.temperatureRaw);

            NSString *detail = [NSString stringWithFormat:
                @"%u%% %s batt=%umV in=%umV I=%dmA",
                batt.percent, stateName,
                batt.batteryMillivolts, batt.inputMillivolts,
                batt.currentMilliamps];
            JSONIPC_emit_telemetry(@"battery",
                                   [NSString stringWithUTF8String:stateName],
                                   detail);
        }
        return;
    }

    if (reportId != TRITON_REPORT_ID_INPUT) {
        return;
    }

    TritonState state;
    if (!tritonDecode(report, length, state)) {
        return;
    }

    TritonReportData payload{};
    payload.buttons  = w3cButtonsFromTriton(state.buttons);
    payload.dpad     = 0;  // dpad delivered via buttons[12..15]; struct field unused
    payload.stickLX  = state.leftStickX;
    // The Steam Controller reports stick Y as +up. The standard HID gamepad
    // convention (and DualSense's input report) uses +down for Y. Negate
    // to match. SDL3's SDL_hidapi_steam_triton.c does exactly this:
    //   SDL_SendJoystickAxis(... AXIS_LEFTY, -pTritonReport->sLeftStickY);
    payload.stickLY  = (int16_t)-state.leftStickY;
    payload.stickRX  = state.rightStickX;
    payload.stickRY  = (int16_t)-state.rightStickY;
    // Triggers: Steam Controller emits int16 in 0..0x7FFF. DualSense's
    // input report expects uint8 0..255 (0 released, 255 fully pressed).
    // Shift right by 7 to map 0..32767 → 0..255 analog.
    payload.triggerL = (uint8_t)((uint16_t)state.leftTrigger  >> 7);
    payload.triggerR = (uint8_t)((uint16_t)state.rightTrigger >> 7);

    // IMU axis remap: the Steam Controller's body frame doesn't match
    // the DualSense's expected frame. SDL3's SDL_hidapi_steam_triton.c
    // applies a fixed permutation that the rest of SDL's gyro pipeline
    // expects: DualSense X ← controller gyroX, Y ← gyroZ, Z ← -gyroY.
    // Same for the accelerometer triple. We do the remap on the daemon
    // side so the dext stays a dumb copier — fields land in
    // TritonReportData already in DualSense convention.
    payload.gyroX  = state.gyroX;
    payload.gyroY  = state.gyroZ;
    payload.gyroZ  = (int16_t)-state.gyroY;
    payload.accelX = state.accelX;
    payload.accelY = state.accelZ;
    payload.accelZ = (int16_t)-state.accelY;

    [gDriverClient postGamepadReport:payload];

    uint32_t n = gReportCount.fetch_add(1) + 1;

    // SwiftUI app sees the same payload bytes here. No-op if JSON IPC
    // wasn't initialized (daemon launched standalone for terminal debug).
    // Pass both `state` (for trackpad coords not in the post-mapping
    // payload) and `payload` (W3C buttons, sticks, triggers, IMU).
    JSONIPC_emit_state(&state, &payload,
                       gLatestBatteryValid ? &gLatestBattery : nullptr,
                       n);

    if (n == 1 || (n % 600) == 0) {
        // First report and then every 10 seconds at 60Hz: heartbeat log.
        fprintf(stderr, "[triton2macd] reports=%u sequence=%u buttons=0x%08x\n",
                n, state.sequence, state.buttons);
    }

    // Trigger telemetry — quantize the analog 0..255 range into 8 bands
    // and log only when the band changes. With true analog input we'll
    // see L=0, L=32, L=64, L=96, L=128 etc as the user squeezes through
    // the pull range. If the controller is reporting only 0 or 255,
    // we'll see exactly two bands, confirming digital-style emission.
    static std::atomic<uint8_t> seenL{0xFF};
    static std::atomic<uint8_t> seenR{0xFF};
    uint8_t bandL = (uint8_t)(payload.triggerL >> 5);  // 8 bands
    uint8_t bandR = (uint8_t)(payload.triggerR >> 5);
    // Both exchanges must run unconditionally so seenL/seenR stay current
    // even on frames where only one band changed. A short-circuit `||`
    // would skip the right-side exchange when the left changed, leaving
    // seenR stale.
    bool changedL = (bandL != seenL.exchange(bandL));
    bool changedR = (bandR != seenR.exchange(bandR));
    if (changedL || changedR) {
        fprintf(stderr,
                "[triton2macd]   trigger raw L=%5d R=%5d -> dext L=%3u R=%3u\n",
                state.leftTrigger, state.rightTrigger,
                payload.triggerL, payload.triggerR);
    }
}

static void handleStatus(uint16_t pid, bool connected) {
    fprintf(stderr, "[triton2macd] device pid=0x%04x %s\n",
            pid, connected ? "connected" : "disconnected");
    JSONIPC_emit_controller(connected ? @"streaming" : @"disconnected",
                            @"Steam Controller");
}

// ---------------------------------------------------------------------------
// Signal handling
// ---------------------------------------------------------------------------

static void handleDispatchSignal(int sig) {
    if (gShuttingDown.exchange(true)) {
        // Second signal: hard exit.
        _exit(2);
    }
    fprintf(stderr, "[triton2macd] signal %d, shutting down\n", sig);
    // Stop the run loop; cleanup runs after CFRunLoopRun returns.
    CFRunLoopStop(CFRunLoopGetMain());
}

static dispatch_source_t installSignalSource(int sig) {
    signal(sig, SIG_IGN);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL,
                                                       sig,
                                                       0,
                                                       dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
        handleDispatchSignal(sig);
    });
    dispatch_resume(source);
    return source;
}

static NSString *defaultLogFilePath(void) {
    NSString *logsDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Triton2Mac"];
    return [logsDir stringByAppendingPathComponent:@"triton2macd.log"];
}

static void redirectStderrToLogFile(NSString *path) {
    if (!path.length) {
        return;
    }

    NSString *dir = [path stringByDeletingLastPathComponent];
    NSDictionary *dirAttributes = @{ NSFilePosixPermissions: @(0700) };
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:dirAttributes
                                                    error:NULL];
    chmod(dir.fileSystemRepresentation, 0700);

    int fd = open(path.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC,
                  S_IRUSR | S_IWUSR);
    if (fd < 0) {
        return;
    }
    fchmod(fd, S_IRUSR | S_IWUSR);
    if (dup2(fd, STDERR_FILENO) >= 0) {
        setvbuf(stderr, nullptr, _IOLBF, 0);
    }
    close(fd);
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

int main(int argc, char *argv[]) {
    // argv parsing for JSON-IPC mode. The SwiftUI app launches us as:
    //   triton2macd --json --json-file <path> --control-file <path>
    // If any of these are missing we run standalone (no IPC), which is
    // the natural mode for terminal debugging.
    NSString *jsonPath    = nil;
    NSString *controlPath = nil;
    NSString *logFilePath = nil;
    bool      jsonFlag    = false;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--json") == 0) {
            jsonFlag = true;
        } else if (strcmp(argv[i], "--json-file") == 0 && i + 1 < argc) {
            jsonPath = [NSString stringWithUTF8String:argv[++i]];
        } else if (strcmp(argv[i], "--control-file") == 0 && i + 1 < argc) {
            controlPath = [NSString stringWithUTF8String:argv[++i]];
        } else if (strcmp(argv[i], "--log-file") == 0 && i + 1 < argc) {
            logFilePath = [NSString stringWithUTF8String:argv[++i]];
        } else if (strcmp(argv[i], "--debug-raw-reports") == 0) {
            gDebugRawReports = true;
        }
    }
    const bool ipcRequested = jsonFlag && jsonPath.length && controlPath.length;

    // When launched via `open` (LaunchServices), the daemon has no
    // controlling terminal — stderr goes to /dev/null and the
    // fprintf-based logs disappear. Redirect to a per-user, owner-only log
    // file by default. Terminal launches keep stderr inline unless
    // --log-file is explicitly supplied.
    if (logFilePath.length || !isatty(STDERR_FILENO)) {
        redirectStderrToLogFile(logFilePath.length ? logFilePath : defaultLogFilePath());
    }

    @autoreleasepool {
        gDriverClient = [[DriverKitClient alloc] init];
        if (![gDriverClient start]) {
            fprintf(stderr, "[triton2macd] DriverKitClient start failed — is the dext loaded?\n");
            return 1;
        }
        fprintf(stderr, "[triton2macd] dext connected\n");

        // JSON IPC. Init after gDriverClient so the command handler can
        // safely capture it. Becomes a no-op if IPC args weren't passed.
        if (ipcRequested) {
            JSONIPC_init(jsonPath, controlPath);
            JSONIPC_set_command_handler(^(NSDictionary *cmd) {
                NSString *name = cmd[@"cmd"];
                if (![name isKindOfClass:[NSString class]]) return;

                if ([name isEqualToString:@"testVibration"]) {
                    // Half-power 300 ms pulse — conservative default for
                    // the Settings-tab "Test Vibration" button. The pump's
                    // override-state keeps this alive past the dext-poll
                    // 40 ms keep-alive cadence so the pulse holds its
                    // amplitude end-to-end. Intensity slider is bypassed.
                    HapticPump_testPulse(300, 0x8000, 0x8000);
                    JSONIPC_emit_telemetry(@"control", @"testVibration",
                                           @"300ms half-power pulse");
                } else if ([name isEqualToString:@"setVibrationIntensity"]) {
                    // User-side rumble scale. Value is a double in [0, 2]
                    // (0 = off, 1 = pass-through, 2 = clamp-boost). Applies
                    // to game-driven rumble only; test pulses ignore it.
                    double v = [cmd[@"value"] doubleValue];
                    HapticPump_setIntensity((float)v);
                    JSONIPC_emit_telemetry(@"control", @"setVibrationIntensity",
                                           [NSString stringWithFormat:@"%.2f", v]);
                } else {
                    // Unknown command. A stale build of the SwiftUI app could
                    // still emit retired commands (e.g. setSDLOnlyMode from
                    // the pre-cleanup release); silent no-op + diagnostic.
                    NSString *detail = [NSString stringWithFormat:
                                        @"command %@ not applicable", name];
                    JSONIPC_emit_telemetry(@"control", @"unhandled", detail);
                }
            });
        }

        gTransport = [[TritonTransport alloc] init];
        [gTransport setReportCallback:handleReport];
        [gTransport setStatusCallback:handleStatus];
        if (![gTransport start]) {
            fprintf(stderr, "[triton2macd] TritonTransport start failed\n");
            JSONIPC_shutdown();
            [gDriverClient stop];
            return 1;
        }

        // Spin up the rumble pump now that both the transport and the
        // dext client are alive. The pump polls the dext at 60 Hz and
        // forwards game-driven rumble to the controller via a 0x80
        // output report. Safe no-op if there is no controller yet.
        HapticPump_init(gTransport, gDriverClient);

        gSigintSource = installSignalSource(SIGINT);
        gSigtermSource = installSignalSource(SIGTERM);

        fprintf(stderr, "[triton2macd] running. Plug in a Steam Controller (USB or Puck).\n");
        CFRunLoopRun();

        // Shutdown order: stop the haptic pump FIRST so its final
        // zero-rumble lands before the transport closes the device.
        // Otherwise we'd leak a rumble-active state across daemon exit
        // and rely on the controller's ~50 ms hardware safety timeout
        // alone.
        fprintf(stderr, "[triton2macd] stopping haptic pump\n");
        HapticPump_shutdown();
        fprintf(stderr, "[triton2macd] stopping transport\n");
        [gTransport stop];
        fprintf(stderr, "[triton2macd] stopping dext client\n");
        [gDriverClient stop];
        fprintf(stderr, "[triton2macd] flushing JSON IPC\n");
        JSONIPC_shutdown();
        if (gSigintSource) {
            dispatch_source_cancel(gSigintSource);
            gSigintSource = nil;
        }
        if (gSigtermSource) {
            dispatch_source_cancel(gSigtermSource);
            gSigtermSource = nil;
        }
        fprintf(stderr, "[triton2macd] done\n");
    }
    return 0;
}
