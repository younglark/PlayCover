#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

@interface MetalGPUTRaceCapture : NSObject

+ (void)prepareEnvironmentBeforeMetalInit;
+ (void)setPrimaryDevice:(nullable id<MTLDevice>)device;
+ (BOOL)isCaptureActive;
+ (void)onPrimaryFrameBoundaryWithDevice:(nullable id<MTLDevice>)device;
+ (NSDictionary<NSString *, id> *)statusDictionary;
+ (NSDictionary<NSString *, id> *)captureFrames:(NSUInteger)frameCount
                                 timeoutSeconds:(double)timeoutSeconds;

@end

NS_ASSUME_NONNULL_END
