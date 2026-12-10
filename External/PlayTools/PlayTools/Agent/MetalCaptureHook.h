#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^PTMetalFrameCallback)(CVPixelBufferRef pixelBuffer,
                                     CFTimeInterval timestamp,
                                     NSUInteger width,
                                     NSUInteger height,
                                     NSUInteger pixelFormat);

@interface MetalCaptureHook : NSObject

+ (void)install;
+ (void)setRecordingActive:(BOOL)active targetFPS:(double)fps;
+ (void)requestSingleFrame;
+ (void)setFrameCallback:(nullable PTMetalFrameCallback)callback;
+ (BOOL)hasRecentMetalFrame:(CFTimeInterval)withinSeconds;
+ (NSDictionary<NSString *, id> *)statusDictionary;

@end

NS_ASSUME_NONNULL_END
