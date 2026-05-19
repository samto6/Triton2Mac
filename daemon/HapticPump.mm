// HapticPump implementation. Contract in HapticPump.h.

#import "HapticPump.h"
#import "TritonTransport.h"
#import "DriverKitClient.h"

#include <atomic>
#include <mach/mach_time.h>

// ---------------------------------------------------------------------------
// Static state — touched only from gHapticQueue.
// ---------------------------------------------------------------------------

static dispatch_queue_t   gHapticQueue     = nil;
static dispatch_source_t  gHapticTimer     = nil;
static TritonTransport   *gHapticTransport = nil;
static DriverKitClient   *gHapticDriverClient = nil;
static BOOL               gEnabled         = NO;

static uint32_t gLastSentSequence    = 0;
static uint16_t gLastSentLeft        = 0;
static uint16_t gLastSentRight       = 0;
static uint64_t gLastSendMonotonicMs = 0;

// User-side rumble intensity scale (0.0..2.0). Applies to game-driven
// rumble read from the dext, NOT to test pulses (those go through the
// override path below). Touched only on gHapticQueue.
static float gIntensity = 1.0f;

// Test-pulse override: when active and unexpired, takes priority over
// whatever the dext is buffering. Lets the Test Vibration button fire
// a known-amplitude pulse without fighting an in-flight game rumble.
static struct {
    BOOL     active;
    uint64_t expiresAtMs;
    uint16_t leftU16;
    uint16_t rightU16;
} gOverride;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

static uint64_t nowMonotonicMs(void) {
    // mach_absolute_time is the cheapest monotonic clock on macOS; it
    // doesn't tick during sleep but the pump is paused during sleep
    // anyway (dispatch timers don't fire on sleeping systems).
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) {
        (void)mach_timebase_info(&tb);
    }
    uint64_t t = mach_absolute_time();
    // Nanoseconds = t * numer / denom; convert to ms.
    return (t * tb.numer / tb.denom) / 1000000ULL;
}

// Build + send a 10-byte HID OUTPUT report ID 0x80 with the given motor
// speeds. Returns YES on success. Must run on gHapticQueue (because we
// touch the gLastSent* state). Reference: SDL3
// HIDAPI_DriverSteamTriton_RumbleJoystick.
static BOOL sendRumbleNowLocked(uint16_t left, uint16_t right) {
    if (!gHapticTransport) return NO;

    uint8_t buf[10] = {0};
    buf[0] = 0x80;                          // ID_OUT_REPORT_HAPTIC_RUMBLE
    buf[1] = 0x00;                          // type
    // buf[2..3] intensity — leave zero per SDL3.
    buf[4] = (uint8_t)(left  & 0xFF);       // left.speed (uint16 LE)
    buf[5] = (uint8_t)((left >> 8) & 0xFF);
    buf[6] = 0x00;                          // left.gain
    buf[7] = (uint8_t)(right & 0xFF);       // right.speed (uint16 LE)
    buf[8] = (uint8_t)((right >> 8) & 0xFF);
    buf[9] = 0x00;                          // right.gain

    BOOL ok = [gHapticTransport sendOutputReport:0x80
                                          payload:buf
                                           length:sizeof(buf)];
    if (ok) {
        gLastSentLeft = left;
        gLastSentRight = right;
        gLastSendMonotonicMs = nowMonotonicMs();
    }
    return ok;
}

// ---------------------------------------------------------------------------
// Pump tick — fires on the 60 Hz timer from gHapticQueue.
// ---------------------------------------------------------------------------

static void pumpTick(void) {
    if (!gEnabled) return;

    uint16_t left = 0;
    uint16_t right = 0;
    BOOL fromOverride = NO;

    uint64_t now = nowMonotonicMs();
    if (gOverride.active && now < gOverride.expiresAtMs) {
        left = gOverride.leftU16;
        right = gOverride.rightU16;
        fromOverride = YES;
    } else {
        if (gOverride.active) {
            // Override just expired. Force one more tick worth of work
            // so we transition cleanly back to dext-sourced values
            // (probably zero, which will stop the controller).
            gOverride.active = NO;
        }
        if (!gHapticDriverClient) return;
        TritonHapticReportData report{};
        if (![gHapticDriverClient copyLatestRumbleReport:&report]) return;

        // Idle skip: nothing in the dext has changed AND we're already
        // sitting at zero rumble. The controller's hardware safety
        // timeout will keep it stopped without our help.
        if (report.sequence == gLastSentSequence &&
            gLastSentLeft == 0 && gLastSentRight == 0) {
            return;
        }
        gLastSentSequence = report.sequence;

        // DualSense output report uses uint8 per motor. Scale to the
        // Triton's uint16 by left-shifting 8 bits. This maps 0..255 →
        // 0..65280; the top 256 of the uint16 range is unused but the
        // perceptible difference is negligible. Switch to `v * 257`
        // for exact 0..65535 if hardware feels capped.
        uint16_t rawLeft  = (uint16_t)report.lowFrequency  << 8;
        uint16_t rawRight = (uint16_t)report.highFrequency << 8;

        // Apply the user-side intensity scale. Clamp to uint16 range so
        // a >1.0 setting that overdrives a high-amplitude game rumble
        // doesn't wrap. Intensity 0.0 zeroes both motors and the
        // valuesChanged check below will issue one final zero-send.
        float scaledLeft  = (float)rawLeft  * gIntensity;
        float scaledRight = (float)rawRight * gIntensity;
        if (scaledLeft  < 0.0f)     scaledLeft  = 0.0f;
        if (scaledRight < 0.0f)     scaledRight = 0.0f;
        if (scaledLeft  > 65535.0f) scaledLeft  = 65535.0f;
        if (scaledRight > 65535.0f) scaledRight = 65535.0f;
        left  = (uint16_t)scaledLeft;
        right = (uint16_t)scaledRight;
    }

    BOOL valuesChanged  = (left != gLastSentLeft) || (right != gLastSentRight);
    BOOL needsKeepAlive = (left || right) &&
                         (now - gLastSendMonotonicMs) >= 40;

    if (!valuesChanged && !needsKeepAlive && !fromOverride) {
        return;
    }

    (void)sendRumbleNowLocked(left, right);
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

void HapticPump_init(TritonTransport *transport, DriverKitClient *driverClient) {
    if (gEnabled) return;
    if (!transport || !driverClient) {
        fprintf(stderr, "[HapticPump] disabled (missing transport or driver client)\n");
        return;
    }
    gHapticTransport = transport;
    gHapticDriverClient = driverClient;
    gHapticQueue = dispatch_queue_create("com.samto6.Triton2Mac.haptic", DISPATCH_QUEUE_SERIAL);

    gHapticTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gHapticQueue);
    // 60 Hz interval (~16.67 ms). 2 ms leeway is enough for an I/O
    // pump; tighter would just increase wakeups for no benefit.
    dispatch_source_set_timer(gHapticTimer,
                              dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 60),
                              NSEC_PER_SEC / 60,
                              NSEC_PER_MSEC * 2);
    dispatch_source_set_event_handler(gHapticTimer, ^{
        pumpTick();
    });
    dispatch_resume(gHapticTimer);

    gEnabled = YES;
    fprintf(stderr, "[HapticPump] enabled (60 Hz pump, 40 ms keep-alive)\n");
}

void HapticPump_shutdown(void) {
    if (!gEnabled) return;

    // Drain the queue first so any in-flight tick completes, then send
    // a final zero-rumble and tear down.
    dispatch_sync(gHapticQueue, ^{
        if (gHapticTimer) {
            dispatch_source_cancel(gHapticTimer);
            gHapticTimer = nil;
        }
        // Best-effort: stop any active rumble. If the active device is
        // gone or send fails, the controller's ~50 ms hardware timeout
        // takes over.
        gOverride.active = NO;
        (void)sendRumbleNowLocked(0, 0);
        gEnabled = NO;
        gHapticTransport = nil;
        gHapticDriverClient = nil;
    });
}

void HapticPump_testPulse(uint32_t durationMs,
                          uint16_t leftU16,
                          uint16_t rightU16) {
    if (!gEnabled || !gHapticQueue) return;
    // Snapshot inputs into stack-allocated parameters so the block
    // capture is value-by-value.
    uint32_t dur = durationMs;
    uint16_t l = leftU16;
    uint16_t r = rightU16;
    dispatch_async(gHapticQueue, ^{
        gOverride.expiresAtMs = nowMonotonicMs() + dur;
        gOverride.leftU16     = l;
        gOverride.rightU16    = r;
        gOverride.active      = YES;
        // Fire the first send right away — don't wait up to 16 ms for
        // the next tick. The keep-alive logic on subsequent ticks
        // handles the 40 ms refresh.
        (void)sendRumbleNowLocked(l, r);
    });
}

void HapticPump_setIntensity(float scale) {
    if (!gHapticQueue) return;
    // Clamp at the caller's boundary so the queue side only ever stores
    // a sane value. Picking 2.0 as the ceiling matches typical "boost"
    // controls — anything higher just clamps in pumpTick anyway.
    if (scale < 0.0f) scale = 0.0f;
    if (scale > 2.0f) scale = 2.0f;
    dispatch_async(gHapticQueue, ^{
        gIntensity = scale;
    });
}
