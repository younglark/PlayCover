#import "MetalCaptureHook.h"
#import "MetalPerfHook.h"
#import "MetalGPUTRaceCapture.h"

@import Metal;
@import QuartzCore;
@import ObjectiveC.runtime;

#import <os/lock.h>
#import <stdatomic.h>

@interface _PTWeakDrawableBox : NSObject
@property (nonatomic, weak) id<CAMetalDrawable> drawable;
@end

@implementation _PTWeakDrawableBox
@end

static const char kDrawableBoxKey;
static const char kDrawableCapturedKey;
static const char kDrawablePerfCountedKey;

static os_unfair_lock gHookLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gPoolLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;

static NSMutableSet<NSString *> *gHookedClasses = nil;
static dispatch_queue_t gDeliveryQueue = nil;
static PTMetalFrameCallback gFrameCallback = nil;

static atomic_bool gInstalled = false;
static atomic_bool gRecordingActive = false;
static atomic_bool gSingleFramePending = false;

static double gTargetFPS = 30.0;
static CFTimeInterval gLastPresentTime = 0.0;
static CFTimeInterval gLastCaptureTime = 0.0;
static NSUInteger gLastWidth = 0;
static NSUInteger gLastHeight = 0;
static NSUInteger gLastPixelFormat = 0;
static NSUInteger gCapturedFrames = 0;

static id<MTLDevice> gPoolDevice = nil;
static id<MTLDevice> gFallbackQueueDevice = nil;
static id<MTLCommandQueue> gFallbackCaptureQueue = nil;
static id<MTLComputePipelineState> gConvertPipeline = nil;
static CVMetalTextureCacheRef gTextureCache = NULL;
static CVPixelBufferPoolRef gPixelBufferPool = NULL;
static NSUInteger gPoolWidth = 0;
static NSUInteger gPoolHeight = 0;

static void pt_swizzleInstanceMethod(Class cls, SEL origSel, SEL swizSel) {
    if (!cls) { return; }
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizMethod = class_getInstanceMethod(cls, swizSel);
    if (!origMethod || !swizMethod) { return; }

    IMP origIMP = method_getImplementation(origMethod);
    IMP swizIMP = method_getImplementation(swizMethod);
    if (origIMP == swizIMP) { return; }

    class_replaceMethod(cls, swizSel, origIMP, method_getTypeEncoding(origMethod));
    class_replaceMethod(cls, origSel, swizIMP, method_getTypeEncoding(origMethod));
}

static void pt_installCommandBufferAndDrawableHooks(id<MTLDevice> device, id<CAMetalDrawable> sampleDrawable);

#pragma mark - CAMetalLayer Swizzles

@interface CAMetalLayer (PTCapture)
- (void)pt_setFramebufferOnly:(BOOL)framebufferOnly;
- (nullable id<CAMetalDrawable>)pt_nextDrawable;
@end

@implementation CAMetalLayer (PTCapture)

- (void)pt_setFramebufferOnly:(BOOL)framebufferOnly {
    (void)framebufferOnly;
    [self pt_setFramebufferOnly:NO];
}

- (nullable id<CAMetalDrawable>)pt_nextDrawable {
    if (self.framebufferOnly) {
        [self pt_setFramebufferOnly:NO];
    }
    id<CAMetalDrawable> drawable = [self pt_nextDrawable];
    if (drawable) {
        objc_setAssociatedObject(drawable, &kDrawableCapturedKey, nil, OBJC_ASSOCIATION_ASSIGN);
        objc_setAssociatedObject(drawable, &kDrawablePerfCountedKey, nil, OBJC_ASSOCIATION_ASSIGN);
        if (self.device) {
            pt_installCommandBufferAndDrawableHooks(self.device, drawable);
        }
    }
    return drawable;
}

@end

#pragma mark - Pool & Texture Cache

static void pt_resetPoolLocked(void) {
    if (gPixelBufferPool) {
        CVPixelBufferPoolRelease(gPixelBufferPool);
        gPixelBufferPool = NULL;
    }
    gPoolWidth = 0;
    gPoolHeight = 0;
}

static NSString *const kConvertShaderSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"static inline float linear_to_srgb(float c) {\n"
"    c = clamp(c, 0.0f, 1.0f);\n"
"    return (c <= 0.0031308f) ? (12.92f * c) : (1.055f * pow(c, 1.0f / 2.4f) - 0.055f);\n"
"}\n"
"kernel void pt_convert_to_bgra8(\n"
"    texture2d<float, access::read> src [[texture(0)]],\n"
"    texture2d<float, access::write> dst [[texture(1)]],\n"
"    constant uint &applyLinearToSRGB [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }\n"
"    float4 color = src.read(gid);\n"
"    float3 rgb = max(color.rgb, float3(0.0f));\n"
"    float peak = max(rgb.r, max(rgb.g, rgb.b));\n"
"    if (peak > 1.0f) { rgb = rgb / (1.0f + rgb); }\n"
"    if (applyLinearToSRGB != 0u) {\n"
"        rgb = float3(linear_to_srgb(rgb.r), linear_to_srgb(rgb.g), linear_to_srgb(rgb.b));\n"
"    }\n"
"    dst.write(float4(clamp(rgb, 0.0f, 1.0f), 1.0f), gid);\n"
"}\n";

static id<MTLComputePipelineState> pt_convertPipelineLocked(id<MTLDevice> device) {
    if (gConvertPipeline && gConvertPipeline.device == device) {
        return gConvertPipeline;
    }
    NSError *err = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kConvertShaderSource options:nil error:&err];
    if (!library) {
        NSLog(@"[PlayTools/MetalCapture] Failed to compile convert shader: %@", err.localizedDescription);
        return nil;
    }
    id<MTLFunction> fn = [library newFunctionWithName:@"pt_convert_to_bgra8"];
    if (!fn) {
        NSLog(@"[PlayTools/MetalCapture] Missing pt_convert_to_bgra8 shader function");
        return nil;
    }
    id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) {
        NSLog(@"[PlayTools/MetalCapture] Failed to build compute pipeline: %@", err.localizedDescription);
        return nil;
    }
    gConvertPipeline = pso;
    return gConvertPipeline;
}

static CVPixelBufferRef _Nullable pt_acquirePixelBufferAndTexture(id<MTLDevice> device,
                                                                  NSUInteger width,
                                                                  NSUInteger height,
                                                                  id<MTLTexture> _Nullable __autoreleasing * _Nonnull outTexture,
                                                                  id<MTLComputePipelineState> _Nullable __autoreleasing * _Nullable outPipeline) {
    if (!device || width == 0 || height == 0) { return NULL; }

    os_unfair_lock_lock(&gPoolLock);

    if (gPoolDevice != device) {
        pt_resetPoolLocked();
        if (gTextureCache) {
            CVMetalTextureCacheFlush(gTextureCache, 0);
            CFRelease(gTextureCache);
            gTextureCache = NULL;
        }
        gPoolDevice = device;
        gConvertPipeline = nil;
        gFallbackQueueDevice = device;
        gFallbackCaptureQueue = [device newCommandQueue];
    }

    if (!gTextureCache) {
        CVReturn cacheErr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &gTextureCache);
        if (cacheErr != kCVReturnSuccess || !gTextureCache) {
            os_unfair_lock_unlock(&gPoolLock);
            return NULL;
        }
    }

    if (!gPixelBufferPool || gPoolWidth != width || gPoolHeight != height) {
        pt_resetPoolLocked();
        NSDictionary *poolAttrs = @{
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @4
        };
        NSDictionary *pixelAttrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(width),
            (id)kCVPixelBufferHeightKey: @(height),
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        CVReturn poolErr = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                   (__bridge CFDictionaryRef)poolAttrs,
                                                   (__bridge CFDictionaryRef)pixelAttrs,
                                                   &gPixelBufferPool);
        if (poolErr != kCVReturnSuccess || !gPixelBufferPool) {
            os_unfair_lock_unlock(&gPoolLock);
            return NULL;
        }
        gPoolWidth = width;
        gPoolHeight = height;
    }

    CVPixelBufferRef pixelBuffer = NULL;
    CVReturn pbErr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, gPixelBufferPool, &pixelBuffer);
    if (pbErr != kCVReturnSuccess || !pixelBuffer) {
        os_unfair_lock_unlock(&gPoolLock);
        return NULL;
    }

    CVBufferSetAttachment(pixelBuffer,
                          kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixelBuffer,
                          kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_sRGB,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixelBuffer,
                          kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);

    CVMetalTextureCacheFlush(gTextureCache, 0);

    NSDictionary *texAttrs = @{
        (id)kCVMetalTextureUsage: @(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
    };
    CVMetalTextureRef cvMetalTex = NULL;
    CVReturn texErr = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                gTextureCache,
                                                                pixelBuffer,
                                                                (__bridge CFDictionaryRef)texAttrs,
                                                                MTLPixelFormatBGRA8Unorm,
                                                                width,
                                                                height,
                                                                0,
                                                                &cvMetalTex);
    if (texErr != kCVReturnSuccess || !cvMetalTex) {
        if (cvMetalTex) { CFRelease(cvMetalTex); }
        CVPixelBufferRelease(pixelBuffer);
        os_unfair_lock_unlock(&gPoolLock);
        return NULL;
    }

    id<MTLTexture> dstTex = CVMetalTextureGetTexture(cvMetalTex);
    CFRelease(cvMetalTex);

    if (!dstTex) {
        CVPixelBufferRelease(pixelBuffer);
        os_unfair_lock_unlock(&gPoolLock);
        return NULL;
    }

    if (outPipeline) {
        *outPipeline = pt_convertPipelineLocked(device);
    }

    os_unfair_lock_unlock(&gPoolLock);
    *outTexture = dstTex;
    return pixelBuffer;
}

#pragma mark - Capture Encoding

static BOOL pt_shouldIgnoreAuxiliaryLayer(NSUInteger w, NSUInteger h) {
    NSUInteger area = w * h;
    CFTimeInterval now = CACurrentMediaTime();
    os_unfair_lock_lock(&gStateLock);
    NSUInteger primaryArea = gLastWidth * gLastHeight;
    BOOL recent = (now - gLastPresentTime) < 0.5;
    os_unfair_lock_unlock(&gStateLock);

    if (recent && primaryArea > 0 && area < (primaryArea / 2)) {
        return YES;
    }
    return NO;
}

static void pt_recordDrawableMetadata(id<CAMetalDrawable> drawable) {
    id<MTLTexture> srcTex = drawable.texture;
    if (!srcTex) { return; }
    NSUInteger w = srcTex.width;
    NSUInteger h = srcTex.height;
    if (pt_shouldIgnoreAuxiliaryLayer(w, h)) { return; }

    CFTimeInterval now = CACurrentMediaTime();

    os_unfair_lock_lock(&gStateLock);
    gLastPresentTime = now;
    gLastWidth = w;
    gLastHeight = h;
    gLastPixelFormat = (NSUInteger)srcTex.pixelFormat;
    os_unfair_lock_unlock(&gStateLock);
}

static BOOL pt_shouldCaptureNow(BOOL *outWasSingleFrame) {
    BOOL single = atomic_exchange(&gSingleFramePending, false);
    if (single) {
        if (outWasSingleFrame) { *outWasSingleFrame = YES; }
        return YES;
    }
    if (!atomic_load(&gRecordingActive)) {
        return NO;
    }

    CFTimeInterval now = CACurrentMediaTime();
    os_unfair_lock_lock(&gStateLock);
    double fps = gTargetFPS > 0.0 ? gTargetFPS : 30.0;
    CFTimeInterval minInterval = (1.0 / fps) * 0.9;
    BOOL allow = (now - gLastCaptureTime) >= minInterval;
    if (allow) {
        gLastCaptureTime = now;
    }
    os_unfair_lock_unlock(&gStateLock);

    if (outWasSingleFrame) { *outWasSingleFrame = NO; }
    return allow;
}

static BOOL pt_encodeCopyIntoCommandBuffer(id<MTLCommandBuffer> commandBuffer,
                                           id<CAMetalDrawable> drawable) {
    if (!commandBuffer || !drawable) { return NO; }
    id<MTLTexture> srcTex = drawable.texture;
    if (!srcTex || srcTex.width == 0 || srcTex.height == 0) { return NO; }
    if (srcTex.framebufferOnly) { return NO; }
    if (pt_shouldIgnoreAuxiliaryLayer(srcTex.width, srcTex.height)) { return NO; }

    pt_recordDrawableMetadata(drawable);
    if ([MetalGPUTRaceCapture isCaptureActive]) {
        return NO;
    }

    BOOL wasSingleFrame = NO;
    if (!pt_shouldCaptureNow(&wasSingleFrame)) {
        return NO;
    }

    NSUInteger w = srcTex.width;
    NSUInteger h = srcTex.height;
    MTLPixelFormat fmt = srcTex.pixelFormat;
    BOOL useBlit = (fmt == MTLPixelFormatBGRA8Unorm || fmt == MTLPixelFormatBGRA8Unorm_sRGB);

    id<MTLTexture> dstTex = nil;
    id<MTLComputePipelineState> pso = nil;
    CVPixelBufferRef pixelBuffer = pt_acquirePixelBufferAndTexture(commandBuffer.device,
                                                                   w,
                                                                   h,
                                                                   &dstTex,
                                                                   useBlit ? NULL : &pso);
    if (!pixelBuffer || !dstTex) {
        if (wasSingleFrame) {
            atomic_store(&gSingleFramePending, true);
        }
        return NO;
    }

    BOOL encoded = NO;
    [MetalPerfHook setSuppressedOnCurrentThread:YES];
    @try {
        if (useBlit) {
            id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
            if (blit) {
                [blit copyFromTexture:srcTex
                          sourceSlice:0
                          sourceLevel:0
                         sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(w, h, 1)
                            toTexture:dstTex
                     destinationSlice:0
                     destinationLevel:0
                    destinationOrigin:MTLOriginMake(0, 0, 0)];
                [blit endEncoding];
                encoded = YES;
            }
        } else if (pso && (srcTex.usage & MTLTextureUsageShaderRead)) {
            id<MTLComputeCommandEncoder> comp = [commandBuffer computeCommandEncoder];
            if (comp) {
                uint32_t applyLinearToSRGB = (fmt == MTLPixelFormatRGBA16Float ||
                                              fmt == MTLPixelFormatRGBA32Float ||
                                              fmt == MTLPixelFormatRG11B10Float) ? 1u : 0u;
                [comp setComputePipelineState:pso];
                [comp setTexture:srcTex atIndex:0];
                [comp setTexture:dstTex atIndex:1];
                [comp setBytes:&applyLinearToSRGB length:sizeof(applyLinearToSRGB) atIndex:0];
                MTLSize tgSize = MTLSizeMake(8, 8, 1);
                MTLSize tgCount = MTLSizeMake((w + tgSize.width - 1) / tgSize.width,
                                              (h + tgSize.height - 1) / tgSize.height,
                                              1);
                [comp dispatchThreadgroups:tgCount threadsPerThreadgroup:tgSize];
                [comp endEncoding];
                encoded = YES;
            }
        }
    } @finally {
        [MetalPerfHook setSuppressedOnCurrentThread:NO];
    }

    if (!encoded) {
        CVPixelBufferRelease(pixelBuffer);
        if (wasSingleFrame) {
            atomic_store(&gSingleFramePending, true);
        }
        return NO;
    }

    objc_setAssociatedObject(drawable, &kDrawableCapturedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    CFTimeInterval captureTS = CACurrentMediaTime();
    NSUInteger fmtRaw = (NSUInteger)fmt;

    // pixelBuffer is retained (+1 from pool) and released inside completedHandler.
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        if (cb.status != MTLCommandBufferStatusCompleted) {
            CVPixelBufferRelease(pixelBuffer);
            return;
        }

        PTMetalFrameCallback cbCopy = nil;
        os_unfair_lock_lock(&gStateLock);
        gCapturedFrames += 1;
        cbCopy = gFrameCallback;
        os_unfair_lock_unlock(&gStateLock);

        if (cbCopy && gDeliveryQueue) {
            dispatch_async(gDeliveryQueue, ^{
                cbCopy(pixelBuffer, captureTS, w, h, fmtRaw);
                CVPixelBufferRelease(pixelBuffer);
            });
        } else {
            CVPixelBufferRelease(pixelBuffer);
        }
    }];

    return YES;
}

#pragma mark - Dynamic MTLCommandBuffer & CAMetalDrawable Swizzles

@interface NSObject (PTMetalCaptureSwizzle)
- (void)pt_presentDrawable:(id<MTLDrawable>)drawable;
- (void)pt_presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)presentationTime;
- (void)pt_presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration;
- (void)pt_commit;
- (void)pt_drawablePresent;
- (void)pt_drawablePresentAtTime:(CFTimeInterval)presentationTime;
- (void)pt_drawablePresentAfterMinimumDuration:(CFTimeInterval)duration;
@end

@implementation NSObject (PTMetalCaptureSwizzle)

static void pt_attachDrawableBox(id commandBuffer, id<MTLDrawable> drawable) {
    if (![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) { return; }
    id<CAMetalDrawable> metalDrawable = (id<CAMetalDrawable>)drawable;
    pt_recordDrawableMetadata(metalDrawable);
    _PTWeakDrawableBox *box = [[_PTWeakDrawableBox alloc] init];
    box.drawable = metalDrawable;
    objc_setAssociatedObject(commandBuffer, &kDrawableBoxKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)pt_presentDrawable:(id<MTLDrawable>)drawable {
    pt_attachDrawableBox(self, drawable);
    [self pt_presentDrawable:drawable];
}

- (void)pt_presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)presentationTime {
    pt_attachDrawableBox(self, drawable);
    [self pt_presentDrawable:drawable atTime:presentationTime];
}

- (void)pt_presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration {
    pt_attachDrawableBox(self, drawable);
    [self pt_presentDrawable:drawable afterMinimumDuration:duration];
}

- (void)pt_commit {
    _PTWeakDrawableBox *box = objc_getAssociatedObject(self, &kDrawableBoxKey);
    objc_setAssociatedObject(self, &kDrawableBoxKey, nil, OBJC_ASSOCIATION_ASSIGN);

    BOOL isPrimaryPresent = NO;
    NSUInteger w = 0;
    NSUInteger h = 0;
    NSUInteger fmt = 0;

    if (box) {
        id<CAMetalDrawable> drawable = box.drawable;
        if (drawable && [self conformsToProtocol:@protocol(MTLCommandBuffer)]) {
            id<MTLTexture> tex = drawable.texture;
            if (tex && tex.width > 0 && tex.height > 0 && !pt_shouldIgnoreAuxiliaryLayer(tex.width, tex.height)) {
                isPrimaryPresent = YES;
                w = tex.width;
                h = tex.height;
                fmt = (NSUInteger)tex.pixelFormat;
                objc_setAssociatedObject(drawable, &kDrawablePerfCountedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            pt_encodeCopyIntoCommandBuffer((id<MTLCommandBuffer>)self, drawable);
        }
    }

    id<MTLDevice> cbDevice = [self conformsToProtocol:@protocol(MTLCommandBuffer)]
        ? ((id<MTLCommandBuffer>)self).device
        : nil;

    if ([self conformsToProtocol:@protocol(MTLCommandBuffer)]) {
        [MetalPerfHook onCommandBufferWillCommit:(id<MTLCommandBuffer>)self
                                isPrimaryPresent:isPrimaryPresent
                                           width:w
                                          height:h
                                     pixelFormat:fmt];
    }

    [self pt_commit];

    if (isPrimaryPresent) {
        [MetalGPUTRaceCapture onPrimaryFrameBoundaryWithDevice:cbDevice];
    }
}

static BOOL pt_captureDirectDrawableIfNeeded(id drawableObj, id<MTLDevice> _Nullable __autoreleasing * _Nullable outDevice) {
    if (![drawableObj conformsToProtocol:@protocol(CAMetalDrawable)]) { return NO; }
    id<CAMetalDrawable> drawable = (id<CAMetalDrawable>)drawableObj;
    pt_recordDrawableMetadata(drawable);

    BOOL isNewPrimaryBoundary = NO;
    id<MTLTexture> tex = drawable.texture;
    id<MTLDevice> device = tex.device;
    if (outDevice) {
        *outDevice = device;
    }

    if (!objc_getAssociatedObject(drawable, &kDrawablePerfCountedKey)) {
        if (tex && tex.width > 0 && tex.height > 0 && !pt_shouldIgnoreAuxiliaryLayer(tex.width, tex.height)) {
            isNewPrimaryBoundary = YES;
            objc_setAssociatedObject(drawable, &kDrawablePerfCountedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [MetalPerfHook onPrimaryFramePresentedWithWidth:tex.width
                                                      height:tex.height
                                                 pixelFormat:(NSUInteger)tex.pixelFormat
                                                      device:device];
        }
    }

    if (objc_getAssociatedObject(drawable, &kDrawableCapturedKey)) {
        return isNewPrimaryBoundary;
    }
    if (!atomic_load(&gRecordingActive) && !atomic_load(&gSingleFramePending)) {
        return isNewPrimaryBoundary;
    }
    if ([MetalGPUTRaceCapture isCaptureActive]) {
        return isNewPrimaryBoundary;
    }

    if (!device) { return isNewPrimaryBoundary; }

    os_unfair_lock_lock(&gPoolLock);
    if (gFallbackQueueDevice != device || !gFallbackCaptureQueue) {
        gFallbackQueueDevice = device;
        gFallbackCaptureQueue = [device newCommandQueue];
    }
    id<MTLCommandQueue> queue = gFallbackCaptureQueue;
    os_unfair_lock_unlock(&gPoolLock);

    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (cb) {
        BOOL copied = NO;
        [MetalPerfHook setSuppressedOnCurrentThread:YES];
        @try {
            copied = pt_encodeCopyIntoCommandBuffer(cb, drawable);
        } @finally {
            [MetalPerfHook setSuppressedOnCurrentThread:NO];
        }
        if (copied) {
            [(NSObject *)cb pt_commit];
        }
    }
    return isNewPrimaryBoundary;
}

- (void)pt_drawablePresent {
    id<MTLDevice> dev = nil;
    BOOL boundary = pt_captureDirectDrawableIfNeeded(self, &dev);
    [self pt_drawablePresent];
    if (boundary) {
        [MetalGPUTRaceCapture onPrimaryFrameBoundaryWithDevice:dev];
    }
}

- (void)pt_drawablePresentAtTime:(CFTimeInterval)presentationTime {
    id<MTLDevice> dev = nil;
    BOOL boundary = pt_captureDirectDrawableIfNeeded(self, &dev);
    [self pt_drawablePresentAtTime:presentationTime];
    if (boundary) {
        [MetalGPUTRaceCapture onPrimaryFrameBoundaryWithDevice:dev];
    }
}

- (void)pt_drawablePresentAfterMinimumDuration:(CFTimeInterval)duration {
    id<MTLDevice> dev = nil;
    BOOL boundary = pt_captureDirectDrawableIfNeeded(self, &dev);
    [self pt_drawablePresentAfterMinimumDuration:duration];
    if (boundary) {
        [MetalGPUTRaceCapture onPrimaryFrameBoundaryWithDevice:dev];
    }
}

@end

static void pt_installCommandBufferAndDrawableHooks(id<MTLDevice> device, id<CAMetalDrawable> sampleDrawable) {
    if (!device) { return; }
    [MetalGPUTRaceCapture setPrimaryDevice:device];

    os_unfair_lock_lock(&gHookLock);
    if (!gHookedClasses) {
        gHookedClasses = [NSMutableSet set];
    }

    if (sampleDrawable) {
        Class drawableClass = [sampleDrawable class];
        NSString *drawableClassName = NSStringFromClass(drawableClass);
        if (drawableClassName && ![gHookedClasses containsObject:drawableClassName]) {
            [gHookedClasses addObject:drawableClassName];
            pt_swizzleInstanceMethod(drawableClass, @selector(present), @selector(pt_drawablePresent));
            pt_swizzleInstanceMethod(drawableClass, @selector(presentAtTime:), @selector(pt_drawablePresentAtTime:));
            pt_swizzleInstanceMethod(drawableClass,
                                     @selector(presentAfterMinimumDuration:),
                                     @selector(pt_drawablePresentAfterMinimumDuration:));
        }
    }

    static dispatch_once_t queueOnce;
    static Class sampleCBClass = Nil;
    static Class sampleUnretainedCBClass = Nil;
    static Class sampleDescCBClass = Nil;
    dispatch_once(&queueOnce, ^{
        id<MTLCommandQueue> q = [device newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        if (cb) {
            sampleCBClass = [cb class];
        }
        id<MTLCommandBuffer> unretainedCB = [q commandBufferWithUnretainedReferences];
        if (unretainedCB) {
            sampleUnretainedCBClass = [unretainedCB class];
        }
        if ([q respondsToSelector:@selector(commandBufferWithDescriptor:)]) {
            MTLCommandBufferDescriptor *desc = [[MTLCommandBufferDescriptor alloc] init];
            desc.retainedReferences = YES;
            id<MTLCommandBuffer> descCB = [q commandBufferWithDescriptor:desc];
            if (descCB) {
                sampleDescCBClass = [descCB class];
            }
        }
    });

    Class candidateClasses[3] = { sampleCBClass, sampleUnretainedCBClass, sampleDescCBClass };
    for (int i = 0; i < 3; i++) {
        Class cbClass = candidateClasses[i];
        if (!cbClass) { continue; }
        NSString *cbClassName = NSStringFromClass(cbClass);
        if (cbClassName && ![gHookedClasses containsObject:cbClassName]) {
            [gHookedClasses addObject:cbClassName];
            pt_swizzleInstanceMethod(cbClass,
                                     @selector(presentDrawable:),
                                     @selector(pt_presentDrawable:));
            pt_swizzleInstanceMethod(cbClass,
                                     @selector(presentDrawable:atTime:),
                                     @selector(pt_presentDrawable:atTime:));
            pt_swizzleInstanceMethod(cbClass,
                                     @selector(presentDrawable:afterMinimumDuration:),
                                     @selector(pt_presentDrawable:afterMinimumDuration:));
            pt_swizzleInstanceMethod(cbClass, @selector(commit), @selector(pt_commit));
            NSLog(@"[PlayTools/MetalCapture] Hooked MTLCommandBuffer=%@ CAMetalDrawable=%@",
                  cbClassName,
                  sampleDrawable ? NSStringFromClass([sampleDrawable class]) : @"nil");
        }
        [MetalPerfHook installCommandBufferHooksForClass:cbClass device:device];
    }

    os_unfair_lock_unlock(&gHookLock);
}

#pragma mark - Public API

@implementation MetalCaptureHook

+ (void)install {
    const char *disable = getenv("PLAYTOOLS_DISABLE_METAL_CAPTURE");
    if (disable && strcmp(disable, "1") == 0) {
        NSLog(@"[PlayTools/MetalCapture] Disabled via PLAYTOOLS_DISABLE_METAL_CAPTURE=1");
        return;
    }

    bool expected = false;
    if (!atomic_compare_exchange_strong(&gInstalled, &expected, true)) {
        return;
    }

    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                         QOS_CLASS_USER_INITIATED,
                                                                         0);
    gDeliveryQueue = dispatch_queue_create("io.playcover.agent.frameDelivery", attr);

    Class layerCls = [CAMetalLayer class];
    pt_swizzleInstanceMethod(layerCls, @selector(setFramebufferOnly:), @selector(pt_setFramebufferOnly:));
    pt_swizzleInstanceMethod(layerCls, @selector(nextDrawable), @selector(pt_nextDrawable));

    id<MTLDevice> defaultDev = MTLCreateSystemDefaultDevice();
    if (defaultDev) {
        pt_installCommandBufferAndDrawableHooks(defaultDev, nil);
    }
    NSLog(@"[PlayTools/MetalCapture] CAMetalLayer hooks installed");
}

+ (void)setRecordingActive:(BOOL)active targetFPS:(double)fps {
    os_unfair_lock_lock(&gStateLock);
    gTargetFPS = fps > 0.0 ? fps : 30.0;
    if (active) {
        gLastCaptureTime = 0.0;
    }
    os_unfair_lock_unlock(&gStateLock);
    atomic_store(&gRecordingActive, active);
}

+ (void)requestSingleFrame {
    atomic_store(&gSingleFramePending, true);
}

+ (void)setFrameCallback:(nullable PTMetalFrameCallback)callback {
    os_unfair_lock_lock(&gStateLock);
    gFrameCallback = [callback copy];
    os_unfair_lock_unlock(&gStateLock);
}

+ (BOOL)hasRecentMetalFrame:(CFTimeInterval)withinSeconds {
    os_unfair_lock_lock(&gStateLock);
    CFTimeInterval last = gLastPresentTime;
    NSUInteger w = gLastWidth;
    NSUInteger h = gLastHeight;
    os_unfair_lock_unlock(&gStateLock);

    if (last <= 0.0 || w == 0 || h == 0) {
        return NO;
    }
    return (CACurrentMediaTime() - last) <= withinSeconds;
}

+ (NSDictionary<NSString *, id> *)statusDictionary {
    os_unfair_lock_lock(&gStateLock);
    CFTimeInterval last = gLastPresentTime;
    NSUInteger w = gLastWidth;
    NSUInteger h = gLastHeight;
    NSUInteger fmt = gLastPixelFormat;
    NSUInteger frames = gCapturedFrames;
    os_unfair_lock_unlock(&gStateLock);

    return @{
        @"installed": @(atomic_load(&gInstalled)),
        @"recordingActive": @(atomic_load(&gRecordingActive)),
        @"recentMetalFrame": @([self hasRecentMetalFrame:0.5]),
        @"lastAgeSeconds": last > 0.0 ? @(CACurrentMediaTime() - last) : @(-1),
        @"width": @(w),
        @"height": @(h),
        @"pixelFormat": @(fmt),
        @"capturedFrames": @(frames)
    };
}

@end
