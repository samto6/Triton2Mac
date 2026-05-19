#import "DriverKitClient.h"
#import <IOKit/IOKitLib.h>

static BOOL servicePropertyEquals(io_service_t service, CFStringRef key, CFStringRef expected) {
    if (service == IO_OBJECT_NULL) return NO;

    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (!value) return NO;

    BOOL equals = CFGetTypeID(value) == CFStringGetTypeID() && CFEqual(value, expected);
    CFRelease(value);
    return equals;
}

static BOOL isVirtualTritonService(io_service_t service) {
    return servicePropertyEquals(service, CFSTR("IOUserClass"), CFSTR("VirtualTritonDriver")) &&
           servicePropertyEquals(service, CFSTR("CFBundleIdentifier"), CFSTR("com.samto6.Triton2Mac.driver")) &&
           servicePropertyEquals(service, CFSTR("IOUserServerName"), CFSTR("com.samto6.Triton2Mac.driver"));
}

static mach_port_t ioKitMainPortDefault(void) {
    if (@available(macOS 12.0, *)) {
        return kIOMainPortDefault;
    }
    return MACH_PORT_NULL;
}

static io_service_t copyVirtualTritonServiceFromIterator(io_iterator_t iterator) {
    io_service_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        if (isVirtualTritonService(service)) {
            return service;
        }
        IOObjectRelease(service);
    }
    return IO_OBJECT_NULL;
}

static io_service_t copyVirtualTritonService(void) {
    mach_port_t mainPort = ioKitMainPortDefault();
    io_service_t service = IOServiceGetMatchingService(mainPort,
                                                       IOServiceNameMatching("VirtualTritonDriver"));
    if (service != IO_OBJECT_NULL) {
        if (isVirtualTritonService(service)) {
            return service;
        }
        IOObjectRelease(service);
    }

    service = IOServiceGetMatchingService(mainPort,
                                          IOServiceMatching("VirtualTritonDriver"));
    if (service != IO_OBJECT_NULL) {
        if (isVirtualTritonService(service)) {
            return service;
        }
        IOObjectRelease(service);
    }

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(mainPort,
                                                    IOServiceMatching("IOUserService"),
                                                    &iterator);
    if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        return IO_OBJECT_NULL;
    }

    service = copyVirtualTritonServiceFromIterator(iterator);
    IOObjectRelease(iterator);
    return service;
}

@interface DriverKitClient ()
@property (nonatomic, assign) io_service_t service;
@property (nonatomic, assign) io_connect_t connection;
@property (nonatomic, assign) BOOL isRunning;
@end

@implementation DriverKitClient

- (instancetype)init {
    self = [super init];
    if (self) {
        _service = IO_OBJECT_NULL;
        _connection = IO_OBJECT_NULL;
        _isRunning = NO;
    }
    return self;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-missing-super-calls"
- (void)dealloc {
    [self stop];
}
#pragma clang diagnostic pop

- (BOOL)start {
    if (_isRunning) return YES;

    _service = copyVirtualTritonService();
    if (_service == IO_OBJECT_NULL) {
        NSLog(@"[DriverKitClient] ✗ VirtualTritonDriver not found. Is the extension loaded?");
        return NO;
    }

    // The dext ignores the IOServiceOpen `type` parameter; it publishes a
    // single DualSense personality regardless. Pass 0 by convention.
    kern_return_t ret = IOServiceOpen(_service, mach_task_self(), 0, &_connection);
    if (ret != KERN_SUCCESS) {
        NSLog(@"[DriverKitClient] ✗ Failed to open connection: 0x%x", ret);
        IOObjectRelease(_service);
        _service = IO_OBJECT_NULL;
        return NO;
    }

    _isRunning = YES;
    NSLog(@"[DriverKitClient] ✓ Connected to VirtualTritonDriver");
    return YES;
}

- (void)stop {
    if (_connection != IO_OBJECT_NULL) {
        IOServiceClose(_connection);
        _connection = IO_OBJECT_NULL;
    }
    if (_service != IO_OBJECT_NULL) {
        IOObjectRelease(_service);
        _service = IO_OBJECT_NULL;
    }
    _isRunning = NO;
}

- (void)postGamepadReport:(struct TritonReportData)report {
    if (!_isRunning || _connection == IO_OBJECT_NULL) return;

    size_t outputSize = 0;
    // Method selector 0 for PostDualSenseReport.
    kern_return_t ret = IOConnectCallStructMethod(_connection, 0, &report, sizeof(report), NULL, &outputSize);
    if (ret != KERN_SUCCESS) {
        static int errorCount = 0;
        if (errorCount++ % 120 == 0) NSLog(@"[DriverKitClient] Failed to post gamepad report: 0x%x", ret);
    }
}

- (BOOL)copyLatestRumbleReport:(struct TritonHapticReportData *)report {
    if (!_isRunning || _connection == IO_OBJECT_NULL || !report) return NO;

    size_t outputSize = sizeof(*report);
    // Method selector 1 for CopyRumbleReport (post-cleanup wire protocol).
    kern_return_t ret = IOConnectCallStructMethod(_connection, 1, NULL, 0, report, &outputSize);
    if (ret != KERN_SUCCESS || outputSize != sizeof(*report)) {
        static int errorCount = 0;
        if (errorCount++ % 120 == 0) {
            NSLog(@"[DriverKitClient] Failed to copy rumble report: 0x%x size=%zu", ret, outputSize);
        }
        return NO;
    }
    return YES;
}

@end
