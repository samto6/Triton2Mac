// JSONIPC — newline-delimited JSON telemetry channel between the daemon
// and the Triton2Mac SwiftUI app.
//
// Daemon → app: append-only JSONL to a daemon.jsonl file. Events:
//   "daemon"    — lifecycle (started / exiting / controlFile / findController)
//   "controller" — connection state (streaming / disconnected)
//   "state"     — per-report controller telemetry (buttons, sticks, IMU, battery)
//   "telemetry" — diagnostic notes (battery changes, control-cmd no-ops)
//
// App → daemon: control.jsonl with command lines the daemon polls at 10 Hz.
// Commands invoke a registered handler block.
//
// All I/O happens on a dedicated serial GCD queue so callers (including
// the transport's HID-callback queue) never block on disk. Public emit
// functions build the JSON event dictionary on the caller's thread and
// dispatch_async only the serialize+write step.
//
// If JSONIPC_init is not called (daemon launched standalone for terminal
// debug without --json args), all emit functions become no-ops and the
// daemon continues running with only its existing fprintf logging.
//
// The wire schema is Joy-Con-shaped at v1.0 (side: "right" hardcoded,
// some Joy-Con-only fields zeroed or omitted) because the SwiftUI
// parser still expects the inherited names. The schema redesign + parser
// rewrite is the next release-prep unit (UI surgical sweep) — they ship
// atomically so there is never a parser/emitter mismatch.

#ifndef JSON_IPC_H
#define JSON_IPC_H

#import <Foundation/Foundation.h>
#include "TritonDecoder.h"      // TritonBatteryState
#include "DriverKitClient.h"    // TritonReportData

#ifdef __cplusplus
extern "C" {
#endif

// Initialize the IPC. Both paths required; if either is nil/empty, this
// is a no-op and the daemon proceeds without JSON IPC. Safe to call once.
void JSONIPC_init(NSString *daemonJsonPath, NSString *controlJsonPath);

// Synchronously flush a final "exiting" event and close file handles.
// Must be called before process exit.
void JSONIPC_shutdown(void);

// Block fired on every parsed control-file line. Dispatched on the IPC
// queue, so the handler can call back into globals (e.g. gDriverClient)
// without further synchronization as long as those globals are
// thread-safe or only used here.
typedef void (^JSONIPCCommandHandler)(NSDictionary *cmd);
void JSONIPC_set_command_handler(JSONIPCCommandHandler handler);

// Emit functions. Async; they return immediately.
void JSONIPC_emit_daemon(NSString *status, NSString *detail);
void JSONIPC_emit_controller(NSString *status, NSString *name);
void JSONIPC_emit_telemetry(NSString *phase, NSString *name, NSString *detail);

// State event — the high-rate one (~250 Hz). `raw` carries the decoded
// `TritonState` (used for trackpad coordinates which aren't in the
// post-mapping payload). `payload` carries the post-mapping values
// already shipped to the dext; we reuse them to avoid duplicating IMU
// axis-remap / Y-negation / trigger-scale logic. `batt` is the latest
// cached battery state from a 0x43 report, or NULL if none has arrived
// yet (parser default fills batteryPercentage = -1).
void JSONIPC_emit_state(const TritonState *raw,
                        const struct TritonReportData *payload,
                        const TritonBatteryState *batt,
                        uint32_t reportCount);

#ifdef __cplusplus
}
#endif

#endif // JSON_IPC_H
