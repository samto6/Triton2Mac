// JSONIPC implementation. Contract in JSONIPC.h.

#import "JSONIPC.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static dispatch_queue_t      gIPCQueue       = nil;
static NSFileHandle         *gJSONFile       = nil;
static NSString             *gControlPath    = nil;
static dispatch_source_t     gControlTimer   = nil;
static JSONIPCCommandHandler gCommandHandler = nil;
static off_t                 gControlOffset  = 0;
static BOOL                  gEnabled        = NO;

static BOOL createSecureEmptyFile(NSString *path) {
    int fd = open(path.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC,
                  S_IRUSR | S_IWUSR);
    if (fd < 0) {
        return NO;
    }
    fchmod(fd, S_IRUSR | S_IWUSR);
    close(fd);
    return YES;
}

// ---------------------------------------------------------------------------
// Helpers — all must run on gIPCQueue.
// ---------------------------------------------------------------------------

static void writeJSONLine(NSDictionary *event) {
    if (!gJSONFile) return;
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:&err];
    if (!json) {
        fprintf(stderr, "[JSONIPC] serialization failed: %s\n",
                err.localizedDescription.UTF8String ?: "(nil)");
        return;
    }
    @try {
        [gJSONFile writeData:json];
        [gJSONFile writeData:[NSData dataWithBytes:"\n" length:1]];
    } @catch (NSException *e) {
        // File handle dead (disk full, file deleted, etc). Disable IPC to
        // avoid spamming exceptions; the daemon keeps running with its
        // existing fprintf logging.
        fprintf(stderr, "[JSONIPC] write failed: %s — disabling IPC\n",
                e.reason.UTF8String ?: "(unknown)");
        gJSONFile = nil;
    }
}

// Build/dispatch helper. Public emit_* fns construct the dict on the
// caller's thread, then this dispatch_async pushes serialization + write
// off the input-callback critical path.
static void enqueueWrite(NSDictionary *event) {
    if (!gEnabled || !event) return;
    dispatch_async(gIPCQueue, ^{
        writeJSONLine(event);
    });
}

// ---------------------------------------------------------------------------
// Control file polling — fires on gIPCQueue via the dispatch timer.
// ---------------------------------------------------------------------------

static void pollControlFile(void) {
    if (!gEnabled || !gControlPath) return;

    NSData *all = [NSData dataWithContentsOfFile:gControlPath
                                         options:NSDataReadingUncached
                                           error:NULL];
    if (!all) return;

    // Defensive: if the file shrank below our last-read offset, the writer
    // (the SwiftUI app) truncated and rewrote it — e.g. via a daemon-
    // restart that hits DaemonBridge's `Data().write(to: controlPath,
    // options: .atomic)` again. Without this reset, gControlOffset would
    // stay pinned at the pre-truncate value and every subsequent poll
    // would early-return on the "no new content" branch below until the
    // file grew past the stale offset.
    if (all.length < (NSUInteger)gControlOffset) {
        gControlOffset = 0;
    }
    if (all.length <= (NSUInteger)gControlOffset) return;

    NSData *fresh = [all subdataWithRange:NSMakeRange((NSUInteger)gControlOffset,
                                                      all.length - (NSUInteger)gControlOffset)];
    gControlOffset = (off_t)all.length;

    NSString *chunk = [[NSString alloc] initWithData:fresh encoding:NSUTF8StringEncoding];
    if (!chunk) return;

    BOOL anyHandled = NO;
    for (NSString *line in [chunk componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) continue;

        NSData *lineData = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:NULL];
        if (![parsed isKindOfClass:[NSDictionary class]]) continue;

        if (gCommandHandler) {
            gCommandHandler((NSDictionary *)parsed);
        }
        anyHandled = YES;
    }

    if (anyHandled) {
        writeJSONLine(@{@"event": @"daemon", @"status": @"controlFile"});
    }
}

// ---------------------------------------------------------------------------
// Init / shutdown
// ---------------------------------------------------------------------------

void JSONIPC_init(NSString *daemonJsonPath, NSString *controlJsonPath) {
    if (gEnabled) return;
    if (!daemonJsonPath.length || !controlJsonPath.length) {
        fprintf(stderr, "[JSONIPC] disabled (missing --json-file or --control-file)\n");
        return;
    }

    gIPCQueue = dispatch_queue_create("com.samto6.Triton2Mac.ipc", DISPATCH_QUEUE_SERIAL);

    NSString *parentDir = [daemonJsonPath stringByDeletingLastPathComponent];
    NSDictionary *dirAttributes = @{ NSFilePosixPermissions: @(0700) };
    [[NSFileManager defaultManager] createDirectoryAtPath:parentDir
                              withIntermediateDirectories:YES
                                               attributes:dirAttributes
                                                    error:NULL];
    chmod(parentDir.fileSystemRepresentation, 0700);

    // Truncate daemon.jsonl so the app reads only this daemon-lifetime's
    // events, matching DaemonBridge.swift's expectation.
    if (!createSecureEmptyFile(daemonJsonPath)) {
        fprintf(stderr, "[JSONIPC] failed to create %s — IPC disabled\n",
                daemonJsonPath.UTF8String);
        gIPCQueue = nil;
        return;
    }

    gJSONFile = [NSFileHandle fileHandleForWritingAtPath:daemonJsonPath];
    if (!gJSONFile) {
        fprintf(stderr, "[JSONIPC] failed to open %s for writing — IPC disabled\n",
                daemonJsonPath.UTF8String);
        gIPCQueue = nil;
        return;
    }
    [gJSONFile seekToEndOfFile];

    // Truncate control.jsonl per DaemonBridge.swift convention so stale
    // commands from a previous run aren't re-applied.
    NSString *controlParentDir = [controlJsonPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:controlParentDir
                              withIntermediateDirectories:YES
                                               attributes:dirAttributes
                                                    error:NULL];
    chmod(controlParentDir.fileSystemRepresentation, 0700);
    if (!createSecureEmptyFile(controlJsonPath)) {
        fprintf(stderr, "[JSONIPC] failed to create %s — IPC disabled\n",
                controlJsonPath.UTF8String);
        [gJSONFile closeFile];
        gJSONFile = nil;
        gIPCQueue = nil;
        return;
    }
    gControlPath = controlJsonPath;
    gControlOffset = 0;

    gEnabled = YES;

    // 10 Hz control-file poller, 10 ms leeway (matches the app's notes
    // about daemon poll cadence).
    gControlTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gIPCQueue);
    dispatch_source_set_timer(gControlTimer,
                              dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10),
                              NSEC_PER_SEC / 10,
                              NSEC_PER_MSEC * 10);
    dispatch_source_set_event_handler(gControlTimer, ^{
        pollControlFile();
    });
    dispatch_resume(gControlTimer);

    fprintf(stderr, "[JSONIPC] enabled: %s <- %s\n",
            daemonJsonPath.UTF8String, controlJsonPath.UTF8String);

    enqueueWrite(@{@"event": @"daemon", @"status": @"started"});
}

void JSONIPC_shutdown(void) {
    if (!gEnabled) return;

    // dispatch_sync drains the queue first, so any in-flight writes
    // complete before this block runs the final exiting + close.
    dispatch_sync(gIPCQueue, ^{
        if (gControlTimer) {
            dispatch_source_cancel(gControlTimer);
            gControlTimer = nil;
        }

        writeJSONLine(@{@"event": @"daemon", @"status": @"exiting"});

        if (gJSONFile) {
            [gJSONFile synchronizeFile];
            [gJSONFile closeFile];
            gJSONFile = nil;
        }
        gEnabled = NO;
        gCommandHandler = nil;
    });
}

// ---------------------------------------------------------------------------
// Emit functions
// ---------------------------------------------------------------------------

void JSONIPC_set_command_handler(JSONIPCCommandHandler handler) {
    if (!gIPCQueue) return;
    JSONIPCCommandHandler copied = [handler copy];
    dispatch_async(gIPCQueue, ^{
        gCommandHandler = copied;
    });
}

void JSONIPC_emit_daemon(NSString *status, NSString *detail) {
    if (!gEnabled || !status) return;
    NSMutableDictionary *e = [NSMutableDictionary dictionaryWithCapacity:3];
    e[@"event"] = @"daemon";
    e[@"status"] = status;
    if (detail) e[@"detail"] = detail;
    enqueueWrite(e);
}

void JSONIPC_emit_controller(NSString *status, NSString *name) {
    if (!gEnabled || !status) return;
    NSMutableDictionary *e = [NSMutableDictionary dictionaryWithCapacity:3];
    e[@"event"] = @"controller";
    e[@"status"] = status;
    if (name) e[@"name"] = name;
    enqueueWrite(e);
}

void JSONIPC_emit_telemetry(NSString *phase, NSString *name, NSString *detail) {
    if (!gEnabled) return;
    NSMutableDictionary *e = [NSMutableDictionary dictionaryWithCapacity:4];
    e[@"event"] = @"telemetry";
    if (phase)  e[@"phase"]  = phase;
    if (name)   e[@"name"]   = name;
    if (detail) e[@"detail"] = detail;
    enqueueWrite(e);
}

void JSONIPC_emit_state(const TritonState *raw,
                        const struct TritonReportData *payload,
                        const TritonBatteryState *batt,
                        uint32_t reportCount) {
    if (!gEnabled || !raw || !payload) return;

    // Throttle to ~120 Hz. Input reports arrive at ~250 Hz but the SwiftUI
    // parser already rate-limits ingestion to 120, so half of unthrottled
    // writes are dropped on the read side. Gate before dict construction
    // so we don't pay the allocation either. Safe to use a plain static
    // because every emit_state call comes from the single serial report
    // queue in main.mm.
    static const uint64_t kStateThrottleNs = (uint64_t)NSEC_PER_SEC / 120;
    static uint64_t gLastEmitNs = 0;
    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (nowNs - gLastEmitNs < kStateThrottleNs) return;
    gLastEmitNs = nowNs;

    NSMutableDictionary *e = [NSMutableDictionary dictionaryWithCapacity:26];
    e[@"event"] = @"state";
    e[@"buttons"]      = @(payload->buttons);
    e[@"leftStickX"]   = @(payload->stickLX);
    e[@"leftStickY"]   = @(payload->stickLY);   // already Y-negated in handleReport
    e[@"rightStickX"]  = @(payload->stickRX);
    e[@"rightStickY"]  = @(payload->stickRY);
    e[@"triggerL"]     = @(payload->triggerL);
    e[@"triggerR"]     = @(payload->triggerR);
    // Trackpad coordinates from the raw decoder (TritonState.leftPad /
    // .rightPad). x/y are int16 raw pad units (~±15000 typical full
    // swipe); touching is true when pressure>0 or LPAD_ACTIVE/RPAD_ACTIVE
    // is set — see TritonDecoder.cpp lines 101-108.
    e[@"leftPadX"]        = @(raw->leftPad.x);
    e[@"leftPadY"]        = @(raw->leftPad.y);
    e[@"leftPadTouching"] = @(raw->leftPad.touching);
    e[@"rightPadX"]        = @(raw->rightPad.x);
    e[@"rightPadY"]        = @(raw->rightPad.y);
    e[@"rightPadTouching"] = @(raw->rightPad.touching);
    // IMU values are already post-remapped (gyroX→X, gyroZ→Y, -gyroY→Z;
    // same for accel) in handleReport. Cast to double for the parser.
    e[@"gyroX"]  = @((double)payload->gyroX);
    e[@"gyroY"]  = @((double)payload->gyroY);
    e[@"gyroZ"]  = @((double)payload->gyroZ);
    e[@"accelX"] = @((double)payload->accelX);
    e[@"accelY"] = @((double)payload->accelY);
    e[@"accelZ"] = @((double)payload->accelZ);
    e[@"packetCount"] = @(reportCount);
    if (batt) {
        e[@"batteryPercentage"]  = @(batt->percent);
        e[@"batteryVoltage"]     = @(batt->batteryMillivolts / 1000.0);
        e[@"batteryCurrent"]     = @(batt->currentMilliamps);
        // SDL3 doesn't document the units of the 0x43 battery report's
        // sTemperature field (decoder header notes "calibrate empirically").
        // The Puck-attached Triton sitting idle on a desk reads ~23586,
        // which is exactly room temperature when interpreted as milli-°C
        // (23.586 °C ≈ 74 °F). Every other plausible divisor (×100, Q8.8,
        // °F-tenths) gives nonsense. Surface as Celsius doubles; revisit
        // if a user reports a cold/hot reading that contradicts the rule.
        e[@"batteryTemperature"] = @(batt->temperatureRaw / 1000.0);
    } else {
        e[@"batteryPercentage"] = @(-1);
    }
    enqueueWrite(e);
}
