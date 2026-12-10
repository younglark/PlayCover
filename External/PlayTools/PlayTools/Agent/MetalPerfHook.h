#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

@interface MetalPerfHook : NSObject

+ (void)install;
+ (void)installCommandBufferHooksForClass:(Class)cbClass device:(nullable id<MTLDevice>)device;
+ (void)setSuppressedOnCurrentThread:(BOOL)suppressed;
+ (void)onCommandBufferWillCommit:(id<MTLCommandBuffer>)commandBuffer
                 isPrimaryPresent:(BOOL)isPrimaryPresent
                            width:(NSUInteger)width
                           height:(NSUInteger)height
                      pixelFormat:(NSUInteger)pixelFormat;
+ (void)onPrimaryFramePresentedWithWidth:(NSUInteger)width
                                  height:(NSUInteger)height
                             pixelFormat:(NSUInteger)pixelFormat
                                  device:(nullable id<MTLDevice>)device;
+ (NSDictionary<NSString *, id> *)metricsSnapshotWithWindowSeconds:(double)windowSeconds;
+ (NSDictionary<NSString *, id> *)resetMetrics;

@end

NS_ASSUME_NONNULL_END
