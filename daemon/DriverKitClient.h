#ifndef DRIVER_KIT_CLIENT_H
#define DRIVER_KIT_CLIENT_H

#import <Foundation/Foundation.h>

// Structs mapping to the DriverKit .iig structs. Layout MUST stay
// byte-for-byte identical to the .iig copy — IOConnectCallStructMethod
// memcpys the bytes across the user/kernel boundary with no schema check.
struct TritonReportData {
    uint32_t buttons;
    uint8_t dpad;
    int16_t stickLX;
    int16_t stickLY;
    int16_t stickRX;
    int16_t stickRY;
    uint8_t triggerL;
    uint8_t triggerR;
    // IMU values pre-remapped into DualSense axis convention by the daemon.
    int16_t gyroX;
    int16_t gyroY;
    int16_t gyroZ;
    int16_t accelX;
    int16_t accelY;
    int16_t accelZ;
};

struct TritonHapticReportData {
    uint8_t lowFrequency;
    uint8_t highFrequency;
    uint8_t active;
    uint8_t reserved;
    uint32_t sequence;
};

@interface DriverKitClient : NSObject

@property (nonatomic, assign, readonly) BOOL isRunning;

- (BOOL)start;
- (void)stop;

- (void)postGamepadReport:(struct TritonReportData)report;
- (BOOL)copyLatestRumbleReport:(struct TritonHapticReportData *)report;

@end

#endif // DRIVER_KIT_CLIENT_H
