#import "MetalPerfHook.h"

@import QuartzCore;
@import ObjectiveC.runtime;

#import <mach/mach.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

#define PT_PERF_RING_CAPACITY 300
#define PT_PERF_MAX_ACTIVE_ENCODERS 64

typedef struct {
    uintptr_t encoderPtr;
    uintptr_t lastPSO;
    uint32_t drawsInPass;
    uint8_t active;
    uint8_t isParallelChild;
} PTActiveEncoderSlot;

typedef struct {
    uint64_t drawCalls;
    uint64_t indexedDrawCalls;
    uint64_t indirectDrawCalls;
    uint64_t triangles;
    uint64_t renderPasses;
    uint64_t emptyRenderPasses;
    uint64_t computePasses;
    uint64_t computeDispatches;
    uint64_t psoSwitches;
    uint64_t redundantPsoSwitches;
    uint64_t commandBuffers;
    double gpuTimeMs;
    uint32_t gpuSamples;
} PTFrameAccum;

typedef struct {
    uint64_t frameSeq;
    CFTimeInterval timestamp;
    double frameTimeMs;
    double gpuTimeMs;
    uint32_t gpuSamples;
    uint64_t drawCalls;
    uint64_t indexedDrawCalls;
    uint64_t indirectDrawCalls;
    uint64_t triangles;
    uint64_t renderPasses;
    uint64_t emptyRenderPasses;
    uint64_t computePasses;
    uint64_t computeDispatches;
    uint64_t psoSwitches;
    uint64_t redundantPsoSwitches;
    uint64_t commandBuffers;
    uint8_t valid;
} PTFrameSample;

static os_unfair_lock gPerfHookLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gPerfLock = OS_UNFAIR_LOCK_INIT;

static NSMutableSet<NSString *> *gPerfHookedCBClasses = nil;
static NSMutableSet<NSString *> *gPerfHookedRenderEncoderClasses = nil;
static NSMutableSet<NSString *> *gPerfHookedComputeEncoderClasses = nil;
static NSMutableSet<NSString *> *gPerfHookedParallelEncoderClasses = nil;

static atomic_bool gPerfInstalled = false;
static atomic_bool gPerfEnabled = false;

static _Thread_local BOOL gPerfSuppressed = NO;
static _Thread_local int gEncoderCreateDepth = 0;
static _Thread_local int gDrawDepth = 0;
static _Thread_local int gComputeDispatchDepth = 0;

static PTActiveEncoderSlot gActiveEncoders[PT_PERF_MAX_ACTIVE_ENCODERS];
static PTFrameAccum gAccum;
static PTFrameSample gRing[PT_PERF_RING_CAPACITY];

static uint64_t gCurrentFrameSeq = 1;
static CFTimeInterval gLastFrameTimestamp = 0.0;
static CFTimeInterval gResetTimestamp = 0.0;
static uint64_t gTotalFramesSinceReset = 0;
static uint64_t gHitchesOver33ms = 0;
static uint64_t gHitchesOver50ms = 0;
static uint64_t gHitchesOver100ms = 0;
static NSUInteger gPerfWidth = 0;
static NSUInteger gPerfHeight = 0;
static NSUInteger gPerfPixelFormat = 0;
static id<MTLDevice> gPerfDevice = nil;

static void pt_perfSwizzleInstanceMethod(Class cls, SEL origSel, SEL swizSel) {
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

static void pt_installRenderEncoderHooksIfNeeded(Class cls);
static void pt_installComputeEncoderHooksIfNeeded(Class cls);
static void pt_installParallelEncoderHooksIfNeeded(Class cls);

static uint64_t pt_estimateTriangles(MTLPrimitiveType type, NSUInteger count, NSUInteger instanceCount) {
    if (instanceCount == 0 || count == 0) { return 0; }
    uint64_t perInstance = 0;
    if (type == MTLPrimitiveTypeTriangle) {
        perInstance = (uint64_t)(count / 3);
    } else if (type == MTLPrimitiveTypeTriangleStrip) {
        perInstance = (count >= 3) ? (uint64_t)(count - 2) : 0;
    }
    return perInstance * (uint64_t)instanceCount;
}

static PTActiveEncoderSlot * _Nullable pt_findActiveEncoderSlotLocked(uintptr_t ptr) {
    for (int i = 0; i < PT_PERF_MAX_ACTIVE_ENCODERS; i++) {
        if (gActiveEncoders[i].active && gActiveEncoders[i].encoderPtr == ptr) {
            return &gActiveEncoders[i];
        }
    }
    return NULL;
}

static PTActiveEncoderSlot *pt_allocActiveEncoderSlotLocked(uintptr_t ptr, BOOL isParallelChild) {
    PTActiveEncoderSlot *existing = pt_findActiveEncoderSlotLocked(ptr);
    if (existing) {
        existing->lastPSO = 0;
        existing->drawsInPass = 0;
        existing->active = 1;
        existing->isParallelChild = isParallelChild ? 1 : 0;
        return existing;
    }
    for (int i = 0; i < PT_PERF_MAX_ACTIVE_ENCODERS; i++) {
        if (!gActiveEncoders[i].active) {
            gActiveEncoders[i].encoderPtr = ptr;
            gActiveEncoders[i].lastPSO = 0;
            gActiveEncoders[i].drawsInPass = 0;
            gActiveEncoders[i].active = 1;
            gActiveEncoders[i].isParallelChild = isParallelChild ? 1 : 0;
            return &gActiveEncoders[i];
        }
    }
    // Overwrite slot 0 on table overflow without failing or allocating.
    gActiveEncoders[0].encoderPtr = ptr;
    gActiveEncoders[0].lastPSO = 0;
    gActiveEncoders[0].drawsInPass = 0;
    gActiveEncoders[0].active = 1;
    gActiveEncoders[0].isParallelChild = isParallelChild ? 1 : 0;
    return &gActiveEncoders[0];
}

static void pt_recordDrawLocked(uintptr_t encoderPtr,
                                BOOL indexed,
                                BOOL indirect,
                                uint64_t triangles) {
    gAccum.drawCalls += 1;
    if (indexed) { gAccum.indexedDrawCalls += 1; }
    if (indirect) { gAccum.indirectDrawCalls += 1; }
    gAccum.triangles += triangles;

    PTActiveEncoderSlot *slot = pt_findActiveEncoderSlotLocked(encoderPtr);
    if (slot) {
        slot->drawsInPass += 1;
    }
}

static void pt_finalizeCurrentFrameLocked(CFTimeInterval now,
                                          NSUInteger width,
                                          NSUInteger height,
                                          NSUInteger pixelFormat,
                                          id<MTLDevice> _Nullable device) {
    if (width > 0 && height > 0) {
        gPerfWidth = width;
        gPerfHeight = height;
        gPerfPixelFormat = pixelFormat;
    }
    if (device) {
        gPerfDevice = device;
    }

    double frameTimeMs = 0.0;
    if (gLastFrameTimestamp > 0.0 && now > gLastFrameTimestamp) {
        frameTimeMs = (now - gLastFrameTimestamp) * 1000.0;
    }
    gLastFrameTimestamp = now;

    if (frameTimeMs > 33.333) { gHitchesOver33ms += 1; }
    if (frameTimeMs > 50.0) { gHitchesOver50ms += 1; }
    if (frameTimeMs > 100.0) { gHitchesOver100ms += 1; }

    uint64_t seq = gCurrentFrameSeq;
    PTFrameSample *sample = &gRing[seq % PT_PERF_RING_CAPACITY];
    sample->frameSeq = seq;
    sample->timestamp = now;
    sample->frameTimeMs = frameTimeMs;
    sample->gpuTimeMs = gAccum.gpuTimeMs;
    sample->gpuSamples = gAccum.gpuSamples;
    sample->drawCalls = gAccum.drawCalls;
    sample->indexedDrawCalls = gAccum.indexedDrawCalls;
    sample->indirectDrawCalls = gAccum.indirectDrawCalls;
    sample->triangles = gAccum.triangles;
    sample->renderPasses = gAccum.renderPasses;
    sample->emptyRenderPasses = gAccum.emptyRenderPasses;
    sample->computePasses = gAccum.computePasses;
    sample->computeDispatches = gAccum.computeDispatches;
    sample->psoSwitches = gAccum.psoSwitches;
    sample->redundantPsoSwitches = gAccum.redundantPsoSwitches;
    sample->commandBuffers = gAccum.commandBuffers;
    sample->valid = 1;

    memset(&gAccum, 0, sizeof(gAccum));
    gTotalFramesSinceReset += 1;
    gCurrentFrameSeq += 1;
}

#pragma mark - Dynamic Swizzle Methods

@interface NSObject (PTMetalPerfSwizzle)
// MTLCommandBuffer
- (nullable id<MTLRenderCommandEncoder>)pt_perf_renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor;
- (nullable id<MTLParallelRenderCommandEncoder>)pt_perf_parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor;
- (nullable id<MTLComputeCommandEncoder>)pt_perf_computeCommandEncoder;
- (nullable id<MTLComputeCommandEncoder>)pt_perf_computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor;
- (nullable id<MTLComputeCommandEncoder>)pt_perf_computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType;

// MTLParallelRenderCommandEncoder
- (nullable id<MTLRenderCommandEncoder>)pt_perf_parallelRenderCommandEncoder;

// MTLRenderCommandEncoder
- (void)pt_perf_setRenderPipelineState:(id<MTLRenderPipelineState>)pipelineState;
- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                   vertexStart:(NSUInteger)vertexStart
                   vertexCount:(NSUInteger)vertexCount;
- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                   vertexStart:(NSUInteger)vertexStart
                   vertexCount:(NSUInteger)vertexCount
                 instanceCount:(NSUInteger)instanceCount;
- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                   vertexStart:(NSUInteger)vertexStart
                   vertexCount:(NSUInteger)vertexCount
                 instanceCount:(NSUInteger)instanceCount
                  baseInstance:(NSUInteger)baseInstance;
- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                indirectBuffer:(id<MTLBuffer>)indirectBuffer
          indirectBufferOffset:(NSUInteger)indirectBufferOffset;
- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                           indexCount:(NSUInteger)indexCount
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset;
- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                           indexCount:(NSUInteger)indexCount
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset
                        instanceCount:(NSUInteger)instanceCount;
- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                           indexCount:(NSUInteger)indexCount
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset
                        instanceCount:(NSUInteger)instanceCount
                           baseVertex:(NSInteger)baseVertex
                         baseInstance:(NSUInteger)baseInstance;
- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset
                       indirectBuffer:(id<MTLBuffer>)indirectBuffer
                 indirectBufferOffset:(NSUInteger)indirectBufferOffset;
- (void)pt_perf_renderEndEncoding;

// MTLComputeCommandEncoder
- (void)pt_perf_dispatchThreadgroups:(MTLSize)threadgroupsPerGrid
               threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup;
- (void)pt_perf_dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer
                                  indirectBufferOffset:(NSUInteger)indirectBufferOffset
                                 threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup;
- (void)pt_perf_dispatchThreads:(MTLSize)threadsPerGrid
          threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup;
@end

@implementation NSObject (PTMetalPerfSwizzle)

- (nullable id<MTLRenderCommandEncoder>)pt_perf_renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor {
    BOOL outer = (gEncoderCreateDepth == 0);
    gEncoderCreateDepth += 1;
    id<MTLRenderCommandEncoder> encoder = nil;
    @try {
        encoder = [self pt_perf_renderCommandEncoderWithDescriptor:descriptor];
    } @finally {
        gEncoderCreateDepth -= 1;
    }

    if (outer && encoder && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        pt_installRenderEncoderHooksIfNeeded([encoder class]);
        os_unfair_lock_lock(&gPerfLock);
        gAccum.renderPasses += 1;
        pt_allocActiveEncoderSlotLocked((uintptr_t)encoder, NO);
        os_unfair_lock_unlock(&gPerfLock);
    }
    return encoder;
}

- (nullable id<MTLParallelRenderCommandEncoder>)pt_perf_parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor {
    BOOL outer = (gEncoderCreateDepth == 0);
    gEncoderCreateDepth += 1;
    id<MTLParallelRenderCommandEncoder> parallel = nil;
    @try {
        parallel = [self pt_perf_parallelRenderCommandEncoderWithDescriptor:descriptor];
    } @finally {
        gEncoderCreateDepth -= 1;
    }

    if (outer && parallel && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        pt_installParallelEncoderHooksIfNeeded([parallel class]);
        os_unfair_lock_lock(&gPerfLock);
        gAccum.renderPasses += 1;
        os_unfair_lock_unlock(&gPerfLock);
    }
    return parallel;
}

- (nullable id<MTLRenderCommandEncoder>)pt_perf_parallelRenderCommandEncoder {
    BOOL outer = (gEncoderCreateDepth == 0);
    gEncoderCreateDepth += 1;
    id<MTLRenderCommandEncoder> encoder = nil;
    @try {
        encoder = [self pt_perf_parallelRenderCommandEncoder];
    } @finally {
        gEncoderCreateDepth -= 1;
    }

    if (outer && encoder && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        pt_installRenderEncoderHooksIfNeeded([encoder class]);
        os_unfair_lock_lock(&gPerfLock);
        pt_allocActiveEncoderSlotLocked((uintptr_t)encoder, YES);
        os_unfair_lock_unlock(&gPerfLock);
    }
    return encoder;
}

- (nullable id<MTLComputeCommandEncoder>)pt_perf_computeCommandEncoder {
    BOOL outer = (gEncoderCreateDepth == 0);
    gEncoderCreateDepth += 1;
    id<MTLComputeCommandEncoder> encoder = nil;
    @try {
        encoder = [self pt_perf_computeCommandEncoder];
    } @finally {
        gEncoderCreateDepth -= 1;
    }

    if (outer && encoder && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        pt_installComputeEncoderHooksIfNeeded([encoder class]);
        os_unfair_lock_lock(&gPerfLock);
        gAccum.computePasses += 1;
        os_unfair_lock_unlock(&gPerfLock);
    }
    return encoder;
}

- (nullable id<MTLComputeCommandEncoder>)pt_perf_computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor {
    BOOL outer = (gEncoderCreateDepth == 0);
    gEncoderCreateDepth += 1;
    id<MTLComputeCommandEncoder> encoder = nil;
    @try {
        encoder = [self pt_perf_computeCommandEncoderWithDescriptor:descriptor];
    } @finally {
        gEncoderCreateDepth -= 1;
    }

    if (outer && encoder && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        pt_installComputeEncoderHooksIfNeeded([encoder class]);
        os_unfair_lock_lock(&gPerfLock);
        gAccum.computePasses += 1;
        os_unfair_lock_unlock(&gPerfLock);
    }
    return encoder;
}

- (nullable id<MTLComputeCommandEncoder>)pt_perf_computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType {
    BOOL outer = (gEncoderCreateDepth == 0);
    gEncoderCreateDepth += 1;
    id<MTLComputeCommandEncoder> encoder = nil;
    @try {
        encoder = [self pt_perf_computeCommandEncoderWithDispatchType:dispatchType];
    } @finally {
        gEncoderCreateDepth -= 1;
    }

    if (outer && encoder && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        pt_installComputeEncoderHooksIfNeeded([encoder class]);
        os_unfair_lock_lock(&gPerfLock);
        gAccum.computePasses += 1;
        os_unfair_lock_unlock(&gPerfLock);
    }
    return encoder;
}

- (void)pt_perf_setRenderPipelineState:(id<MTLRenderPipelineState>)pipelineState {
    if (!gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uintptr_t psoPtr = (uintptr_t)pipelineState;
        uintptr_t encPtr = (uintptr_t)self;
        os_unfair_lock_lock(&gPerfLock);
        gAccum.psoSwitches += 1;
        PTActiveEncoderSlot *slot = pt_findActiveEncoderSlotLocked(encPtr);
        if (slot) {
            if (slot->lastPSO != 0 && slot->lastPSO == psoPtr) {
                gAccum.redundantPsoSwitches += 1;
            }
            slot->lastPSO = psoPtr;
        }
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_setRenderPipelineState:pipelineState];
}

- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                   vertexStart:(NSUInteger)vertexStart
                   vertexCount:(NSUInteger)vertexCount {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uint64_t tris = pt_estimateTriangles(primitiveType, vertexCount, 1);
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, NO, NO, tris);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount];
    gDrawDepth -= 1;
}

- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                   vertexStart:(NSUInteger)vertexStart
                   vertexCount:(NSUInteger)vertexCount
                 instanceCount:(NSUInteger)instanceCount {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uint64_t tris = pt_estimateTriangles(primitiveType, vertexCount, instanceCount);
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, NO, NO, tris);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawPrimitives:primitiveType
                     vertexStart:vertexStart
                     vertexCount:vertexCount
                   instanceCount:instanceCount];
    gDrawDepth -= 1;
}

- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                   vertexStart:(NSUInteger)vertexStart
                   vertexCount:(NSUInteger)vertexCount
                 instanceCount:(NSUInteger)instanceCount
                  baseInstance:(NSUInteger)baseInstance {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uint64_t tris = pt_estimateTriangles(primitiveType, vertexCount, instanceCount);
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, NO, NO, tris);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawPrimitives:primitiveType
                     vertexStart:vertexStart
                     vertexCount:vertexCount
                   instanceCount:instanceCount
                    baseInstance:baseInstance];
    gDrawDepth -= 1;
}

- (void)pt_perf_drawPrimitives:(MTLPrimitiveType)primitiveType
                indirectBuffer:(id<MTLBuffer>)indirectBuffer
          indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, NO, YES, 0);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawPrimitives:primitiveType
                  indirectBuffer:indirectBuffer
            indirectBufferOffset:indirectBufferOffset];
    gDrawDepth -= 1;
}

- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                           indexCount:(NSUInteger)indexCount
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uint64_t tris = pt_estimateTriangles(primitiveType, indexCount, 1);
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, YES, NO, tris);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawIndexedPrimitives:primitiveType
                             indexCount:indexCount
                              indexType:indexType
                            indexBuffer:indexBuffer
                      indexBufferOffset:indexBufferOffset];
    gDrawDepth -= 1;
}

- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                           indexCount:(NSUInteger)indexCount
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset
                        instanceCount:(NSUInteger)instanceCount {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uint64_t tris = pt_estimateTriangles(primitiveType, indexCount, instanceCount);
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, YES, NO, tris);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawIndexedPrimitives:primitiveType
                             indexCount:indexCount
                              indexType:indexType
                            indexBuffer:indexBuffer
                      indexBufferOffset:indexBufferOffset
                          instanceCount:instanceCount];
    gDrawDepth -= 1;
}

- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                           indexCount:(NSUInteger)indexCount
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset
                        instanceCount:(NSUInteger)instanceCount
                           baseVertex:(NSInteger)baseVertex
                         baseInstance:(NSUInteger)baseInstance {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uint64_t tris = pt_estimateTriangles(primitiveType, indexCount, instanceCount);
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, YES, NO, tris);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawIndexedPrimitives:primitiveType
                             indexCount:indexCount
                              indexType:indexType
                            indexBuffer:indexBuffer
                      indexBufferOffset:indexBufferOffset
                          instanceCount:instanceCount
                             baseVertex:baseVertex
                           baseInstance:baseInstance];
    gDrawDepth -= 1;
}

- (void)pt_perf_drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                            indexType:(MTLIndexType)indexType
                          indexBuffer:(id<MTLBuffer>)indexBuffer
                    indexBufferOffset:(NSUInteger)indexBufferOffset
                       indirectBuffer:(id<MTLBuffer>)indirectBuffer
                 indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    BOOL outer = (gDrawDepth == 0);
    gDrawDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        os_unfair_lock_lock(&gPerfLock);
        pt_recordDrawLocked((uintptr_t)self, YES, YES, 0);
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_drawIndexedPrimitives:primitiveType
                              indexType:indexType
                            indexBuffer:indexBuffer
                      indexBufferOffset:indexBufferOffset
                         indirectBuffer:indirectBuffer
                   indirectBufferOffset:indirectBufferOffset];
    gDrawDepth -= 1;
}

- (void)pt_perf_renderEndEncoding {
    if (!gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        uintptr_t encPtr = (uintptr_t)self;
        os_unfair_lock_lock(&gPerfLock);
        PTActiveEncoderSlot *slot = pt_findActiveEncoderSlotLocked(encPtr);
        if (slot) {
            if (!slot->isParallelChild && slot->drawsInPass == 0) {
                gAccum.emptyRenderPasses += 1;
            }
            slot->active = 0;
        }
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_renderEndEncoding];
}

- (void)pt_perf_dispatchThreadgroups:(MTLSize)threadgroupsPerGrid
               threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    BOOL outer = (gComputeDispatchDepth == 0);
    gComputeDispatchDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        os_unfair_lock_lock(&gPerfLock);
        gAccum.computeDispatches += 1;
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_dispatchThreadgroups:threadgroupsPerGrid threadsPerThreadgroup:threadsPerThreadgroup];
    gComputeDispatchDepth -= 1;
}

- (void)pt_perf_dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer
                                  indirectBufferOffset:(NSUInteger)indirectBufferOffset
                                 threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    BOOL outer = (gComputeDispatchDepth == 0);
    gComputeDispatchDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        os_unfair_lock_lock(&gPerfLock);
        gAccum.computeDispatches += 1;
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_dispatchThreadgroupsWithIndirectBuffer:indirectBuffer
                                    indirectBufferOffset:indirectBufferOffset
                                   threadsPerThreadgroup:threadsPerThreadgroup];
    gComputeDispatchDepth -= 1;
}

- (void)pt_perf_dispatchThreads:(MTLSize)threadsPerGrid
          threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    BOOL outer = (gComputeDispatchDepth == 0);
    gComputeDispatchDepth += 1;
    if (outer && !gPerfSuppressed && atomic_load(&gPerfEnabled)) {
        os_unfair_lock_lock(&gPerfLock);
        gAccum.computeDispatches += 1;
        os_unfair_lock_unlock(&gPerfLock);
    }
    [self pt_perf_dispatchThreads:threadsPerGrid threadsPerThreadgroup:threadsPerThreadgroup];
    gComputeDispatchDepth -= 1;
}

@end

#pragma mark - Dynamic Hook Installation

static void pt_installRenderEncoderHooksIfNeeded(Class cls) {
    if (!cls) { return; }
    NSString *name = NSStringFromClass(cls);
    if (!name) { return; }

    os_unfair_lock_lock(&gPerfHookLock);
    if (!gPerfHookedRenderEncoderClasses) {
        gPerfHookedRenderEncoderClasses = [NSMutableSet set];
    }
    if ([gPerfHookedRenderEncoderClasses containsObject:name]) {
        os_unfair_lock_unlock(&gPerfHookLock);
        return;
    }
    [gPerfHookedRenderEncoderClasses addObject:name];

    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(setRenderPipelineState:),
                                 @selector(pt_perf_setRenderPipelineState:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawPrimitives:vertexStart:vertexCount:),
                                 @selector(pt_perf_drawPrimitives:vertexStart:vertexCount:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawPrimitives:vertexStart:vertexCount:instanceCount:),
                                 @selector(pt_perf_drawPrimitives:vertexStart:vertexCount:instanceCount:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:),
                                 @selector(pt_perf_drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawPrimitives:indirectBuffer:indirectBufferOffset:),
                                 @selector(pt_perf_drawPrimitives:indirectBuffer:indirectBufferOffset:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:),
                                 @selector(pt_perf_drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:),
                                 @selector(pt_perf_drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:),
                                 @selector(pt_perf_drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:),
                                 @selector(pt_perf_drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(endEncoding),
                                 @selector(pt_perf_renderEndEncoding));
    os_unfair_lock_unlock(&gPerfHookLock);

    NSLog(@"[PlayTools/MetalPerf] Hooked MTLRenderCommandEncoder=%@", name);
}

static void pt_installParallelEncoderHooksIfNeeded(Class cls) {
    if (!cls) { return; }
    NSString *name = NSStringFromClass(cls);
    if (!name) { return; }

    os_unfair_lock_lock(&gPerfHookLock);
    if (!gPerfHookedParallelEncoderClasses) {
        gPerfHookedParallelEncoderClasses = [NSMutableSet set];
    }
    if ([gPerfHookedParallelEncoderClasses containsObject:name]) {
        os_unfair_lock_unlock(&gPerfHookLock);
        return;
    }
    [gPerfHookedParallelEncoderClasses addObject:name];

    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(renderCommandEncoder),
                                 @selector(pt_perf_parallelRenderCommandEncoder));
    os_unfair_lock_unlock(&gPerfHookLock);

    NSLog(@"[PlayTools/MetalPerf] Hooked MTLParallelRenderCommandEncoder=%@", name);
}

static void pt_installComputeEncoderHooksIfNeeded(Class cls) {
    if (!cls) { return; }
    NSString *name = NSStringFromClass(cls);
    if (!name) { return; }

    os_unfair_lock_lock(&gPerfHookLock);
    if (!gPerfHookedComputeEncoderClasses) {
        gPerfHookedComputeEncoderClasses = [NSMutableSet set];
    }
    if ([gPerfHookedComputeEncoderClasses containsObject:name]) {
        os_unfair_lock_unlock(&gPerfHookLock);
        return;
    }
    [gPerfHookedComputeEncoderClasses addObject:name];

    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(dispatchThreadgroups:threadsPerThreadgroup:),
                                 @selector(pt_perf_dispatchThreadgroups:threadsPerThreadgroup:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup:),
                                 @selector(pt_perf_dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup:));
    pt_perfSwizzleInstanceMethod(cls,
                                 @selector(dispatchThreads:threadsPerThreadgroup:),
                                 @selector(pt_perf_dispatchThreads:threadsPerThreadgroup:));
    os_unfair_lock_unlock(&gPerfHookLock);

    NSLog(@"[PlayTools/MetalPerf] Hooked MTLComputeCommandEncoder=%@", name);
}

#pragma mark - Stats & Mach Process Helpers

static int pt_compareDoubles(const void *a, const void *b) {
    double da = *(const double *)a;
    double db = *(const double *)b;
    if (da < db) { return -1; }
    if (da > db) { return 1; }
    return 0;
}

static double pt_percentileSorted(const double *sorted, NSUInteger count, double p) {
    if (count == 0) { return 0.0; }
    if (count == 1) { return sorted[0]; }
    double idx = p * (double)(count - 1);
    NSUInteger lo = (NSUInteger)idx;
    NSUInteger hi = (lo + 1 < count) ? (lo + 1) : lo;
    double frac = idx - (double)lo;
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

static double pt_round2(double v) {
    return ((double)((long long)(v * 100.0 + (v >= 0.0 ? 0.5 : -0.5)))) / 100.0;
}

static NSDictionary<NSString *, id> *pt_collectProcessMetrics(void) {
    uint64_t physFootprint = 0;
    uint64_t resident = 0;
    uint64_t residentPeak = 0;
    uint64_t compressed = 0;

    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount) == KERN_SUCCESS) {
        physFootprint = (uint64_t)vmInfo.phys_footprint;
        resident = (uint64_t)vmInfo.resident_size;
        residentPeak = (uint64_t)vmInfo.resident_size_peak;
        compressed = (uint64_t)vmInfo.compressed;
    }

    double cpuPercent = 0.0;
    NSUInteger threadCount = 0;
    thread_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) == KERN_SUCCESS && threads != NULL) {
        threadCount = (NSUInteger)count;
        integer_t totalScaled = 0;
        for (mach_msg_type_number_t i = 0; i < count; i++) {
            thread_basic_info_data_t tInfo;
            mach_msg_type_number_t tCount = THREAD_BASIC_INFO_COUNT;
            if (thread_info(threads[i], THREAD_BASIC_INFO, (thread_info_t)&tInfo, &tCount) == KERN_SUCCESS) {
                if (!(tInfo.flags & TH_FLAGS_IDLE)) {
                    totalScaled += tInfo.cpu_usage;
                }
            }
            mach_port_deallocate(mach_task_self(), threads[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(thread_t));
        cpuPercent = ((double)totalScaled / (double)TH_USAGE_SCALE) * 100.0;
    }

    return @{
        @"physFootprintBytes": @(physFootprint),
        @"physFootprintMB": @(pt_round2((double)physFootprint / (1024.0 * 1024.0))),
        @"residentBytes": @(resident),
        @"residentMB": @(pt_round2((double)resident / (1024.0 * 1024.0))),
        @"residentPeakBytes": @(residentPeak),
        @"compressedBytes": @(compressed),
        @"cpuPercent": @(pt_round2(cpuPercent)),
        @"threadCount": @(threadCount)
    };
}

#pragma mark - Public API

@implementation MetalPerfHook

+ (void)install {
    const char *disable = getenv("PLAYTOOLS_DISABLE_METAL_PERF");
    if (disable && strcmp(disable, "1") == 0) {
        NSLog(@"[PlayTools/MetalPerf] Disabled via PLAYTOOLS_DISABLE_METAL_PERF=1");
        return;
    }

    bool expected = false;
    if (!atomic_compare_exchange_strong(&gPerfInstalled, &expected, true)) {
        return;
    }

    os_unfair_lock_lock(&gPerfLock);
    memset(&gAccum, 0, sizeof(gAccum));
    memset(gActiveEncoders, 0, sizeof(gActiveEncoders));
    memset(gRing, 0, sizeof(gRing));
    gCurrentFrameSeq = 1;
    gLastFrameTimestamp = 0.0;
    gResetTimestamp = CACurrentMediaTime();
    gTotalFramesSinceReset = 0;
    gHitchesOver33ms = 0;
    gHitchesOver50ms = 0;
    gHitchesOver100ms = 0;
    os_unfair_lock_unlock(&gPerfLock);

    atomic_store(&gPerfEnabled, true);
    NSLog(@"[PlayTools/MetalPerf] Installed");
}

+ (void)installCommandBufferHooksForClass:(Class)cbClass device:(nullable id<MTLDevice>)device {
    if (!cbClass || !atomic_load(&gPerfEnabled)) { return; }

    if (device) {
        os_unfair_lock_lock(&gPerfLock);
        gPerfDevice = device;
        os_unfair_lock_unlock(&gPerfLock);
    }

    NSString *name = NSStringFromClass(cbClass);
    if (!name) { return; }

    os_unfair_lock_lock(&gPerfHookLock);
    if (!gPerfHookedCBClasses) {
        gPerfHookedCBClasses = [NSMutableSet set];
    }
    if ([gPerfHookedCBClasses containsObject:name]) {
        os_unfair_lock_unlock(&gPerfHookLock);
        return;
    }
    [gPerfHookedCBClasses addObject:name];

    pt_perfSwizzleInstanceMethod(cbClass,
                                 @selector(renderCommandEncoderWithDescriptor:),
                                 @selector(pt_perf_renderCommandEncoderWithDescriptor:));
    pt_perfSwizzleInstanceMethod(cbClass,
                                 @selector(parallelRenderCommandEncoderWithDescriptor:),
                                 @selector(pt_perf_parallelRenderCommandEncoderWithDescriptor:));
    pt_perfSwizzleInstanceMethod(cbClass,
                                 @selector(computeCommandEncoder),
                                 @selector(pt_perf_computeCommandEncoder));
    pt_perfSwizzleInstanceMethod(cbClass,
                                 @selector(computeCommandEncoderWithDescriptor:),
                                 @selector(pt_perf_computeCommandEncoderWithDescriptor:));
    pt_perfSwizzleInstanceMethod(cbClass,
                                 @selector(computeCommandEncoderWithDispatchType:),
                                 @selector(pt_perf_computeCommandEncoderWithDispatchType:));
    os_unfair_lock_unlock(&gPerfHookLock);

    NSLog(@"[PlayTools/MetalPerf] Hooked encoders on MTLCommandBuffer=%@", name);
}

+ (void)setSuppressedOnCurrentThread:(BOOL)suppressed {
    gPerfSuppressed = suppressed;
}

+ (void)onCommandBufferWillCommit:(id<MTLCommandBuffer>)commandBuffer
                 isPrimaryPresent:(BOOL)isPrimaryPresent
                            width:(NSUInteger)width
                           height:(NSUInteger)height
                      pixelFormat:(NSUInteger)pixelFormat {
    if (!commandBuffer || !atomic_load(&gPerfEnabled) || gPerfSuppressed) {
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    id<MTLDevice> dev = commandBuffer.device;

    os_unfair_lock_lock(&gPerfLock);
    uint64_t cbFrameSeq = gCurrentFrameSeq;
    gAccum.commandBuffers += 1;
    if (dev) {
        gPerfDevice = dev;
    }
    if (isPrimaryPresent) {
        pt_finalizeCurrentFrameLocked(now, width, height, pixelFormat, dev);
    }
    os_unfair_lock_unlock(&gPerfLock);

    // Attach GPU completion handler outside gPerfLock and before [self pt_commit].
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        if (cb.status != MTLCommandBufferStatusCompleted) { return; }
        CFTimeInterval start = cb.GPUStartTime;
        CFTimeInterval end = cb.GPUEndTime;
        if (start <= 0.0 || end < start) { return; }
        double gpuMs = (end - start) * 1000.0;

        os_unfair_lock_lock(&gPerfLock);
        if (cbFrameSeq == gCurrentFrameSeq) {
            gAccum.gpuTimeMs += gpuMs;
            gAccum.gpuSamples += 1;
        } else {
            PTFrameSample *slot = &gRing[cbFrameSeq % PT_PERF_RING_CAPACITY];
            if (slot->valid && slot->frameSeq == cbFrameSeq) {
                slot->gpuTimeMs += gpuMs;
                slot->gpuSamples += 1;
            }
        }
        os_unfair_lock_unlock(&gPerfLock);
    }];
}

+ (void)onPrimaryFramePresentedWithWidth:(NSUInteger)width
                                  height:(NSUInteger)height
                             pixelFormat:(NSUInteger)pixelFormat
                                  device:(nullable id<MTLDevice>)device {
    if (!atomic_load(&gPerfEnabled) || gPerfSuppressed) {
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    os_unfair_lock_lock(&gPerfLock);
    pt_finalizeCurrentFrameLocked(now, width, height, pixelFormat, device);
    os_unfair_lock_unlock(&gPerfLock);
}

+ (NSDictionary<NSString *, id> *)metricsSnapshotWithWindowSeconds:(double)windowSeconds {
    PTFrameSample samples[PT_PERF_RING_CAPACITY];
    NSUInteger sampleCount = 0;

    CFTimeInterval now = CACurrentMediaTime();

    os_unfair_lock_lock(&gPerfLock);
    for (int i = 0; i < PT_PERF_RING_CAPACITY; i++) {
        if (!gRing[i].valid) { continue; }
        if (windowSeconds > 0.0 && (now - gRing[i].timestamp) > windowSeconds) { continue; }
        samples[sampleCount++] = gRing[i];
    }

    uint64_t totalFrames = gTotalFramesSinceReset;
    uint64_t hitches33 = gHitchesOver33ms;
    uint64_t hitches50 = gHitchesOver50ms;
    uint64_t hitches100 = gHitchesOver100ms;
    CFTimeInterval resetTS = gResetTimestamp;
    CFTimeInterval lastTS = gLastFrameTimestamp;
    NSUInteger width = gPerfWidth;
    NSUInteger height = gPerfHeight;
    NSUInteger pixelFmt = gPerfPixelFormat;
    id<MTLDevice> device = gPerfDevice;
    os_unfair_lock_unlock(&gPerfLock);

    // Find chronological newest sample & collect frame/GPU timing arrays.
    PTFrameSample latestSample;
    memset(&latestSample, 0, sizeof(latestSample));
    double frameTimes[PT_PERF_RING_CAPACITY];
    double gpuTimes[PT_PERF_RING_CAPACITY];
    NSUInteger ftCount = 0;
    NSUInteger gpuCount = 0;

    double sumFT = 0.0;
    double sumGPU = 0.0;
    double sumDraws = 0.0;
    double sumIndexed = 0.0;
    double sumIndirect = 0.0;
    double sumTris = 0.0;
    double sumRPasses = 0.0;
    double sumEmptyPasses = 0.0;
    double sumCPasses = 0.0;
    double sumCDispatches = 0.0;
    double sumPSO = 0.0;
    double sumRedundantPSO = 0.0;
    double sumCBs = 0.0;

    for (NSUInteger i = 0; i < sampleCount; i++) {
        const PTFrameSample *s = &samples[i];
        if (!latestSample.valid || s->frameSeq > latestSample.frameSeq) {
            latestSample = *s;
        }
        if (s->frameTimeMs > 0.0) {
            frameTimes[ftCount++] = s->frameTimeMs;
            sumFT += s->frameTimeMs;
        }
        if (s->gpuSamples > 0) {
            gpuTimes[gpuCount++] = s->gpuTimeMs;
            sumGPU += s->gpuTimeMs;
        }
        sumDraws += (double)s->drawCalls;
        sumIndexed += (double)s->indexedDrawCalls;
        sumIndirect += (double)s->indirectDrawCalls;
        sumTris += (double)s->triangles;
        sumRPasses += (double)s->renderPasses;
        sumEmptyPasses += (double)s->emptyRenderPasses;
        sumCPasses += (double)s->computePasses;
        sumCDispatches += (double)s->computeDispatches;
        sumPSO += (double)s->psoSwitches;
        sumRedundantPSO += (double)s->redundantPsoSwitches;
        sumCBs += (double)s->commandBuffers;
    }

    if (ftCount > 1) {
        qsort(frameTimes, ftCount, sizeof(double), pt_compareDoubles);
    }
    if (gpuCount > 1) {
        qsort(gpuTimes, gpuCount, sizeof(double), pt_compareDoubles);
    }

    double avgFT = ftCount > 0 ? (sumFT / (double)ftCount) : 0.0;
    double minFT = ftCount > 0 ? frameTimes[0] : 0.0;
    double maxFT = ftCount > 0 ? frameTimes[ftCount - 1] : 0.0;
    double p50FT = pt_percentileSorted(frameTimes, ftCount, 0.50);
    double p95FT = pt_percentileSorted(frameTimes, ftCount, 0.95);
    double p99FT = pt_percentileSorted(frameTimes, ftCount, 0.99);

    double avgFPS = avgFT > 0.0 ? (1000.0 / avgFT) : 0.0;
    double currentFPS = (latestSample.valid && latestSample.frameTimeMs > 0.0)
        ? (1000.0 / latestSample.frameTimeMs)
        : 0.0;
    double minFPS = maxFT > 0.0 ? (1000.0 / maxFT) : 0.0;
    double maxFPS = minFT > 0.0 ? (1000.0 / minFT) : 0.0;

    double avgGPU = gpuCount > 0 ? (sumGPU / (double)gpuCount) : 0.0;
    double minGPU = gpuCount > 0 ? gpuTimes[0] : 0.0;
    double maxGPU = gpuCount > 0 ? gpuTimes[gpuCount - 1] : 0.0;
    double p95GPU = pt_percentileSorted(gpuTimes, gpuCount, 0.95);

    double invN = sampleCount > 0 ? (1.0 / (double)sampleCount) : 0.0;
    double redundantRatio = sumPSO > 0.0 ? (sumRedundantPSO / sumPSO) * 100.0 : 0.0;
    double hitchRate = totalFrames > 0 ? ((double)hitches33 / (double)totalFrames) * 100.0 : 0.0;

    NSDictionary<NSString *, id> *latestDict = @{
        @"frameSeq": @(latestSample.frameSeq),
        @"frameTimeMs": @(pt_round2(latestSample.frameTimeMs)),
        @"gpuTimeMs": @(pt_round2(latestSample.gpuTimeMs)),
        @"drawCalls": @(latestSample.drawCalls),
        @"indexedDrawCalls": @(latestSample.indexedDrawCalls),
        @"indirectDrawCalls": @(latestSample.indirectDrawCalls),
        @"triangles": @(latestSample.triangles),
        @"renderPasses": @(latestSample.renderPasses),
        @"emptyRenderPasses": @(latestSample.emptyRenderPasses),
        @"computePasses": @(latestSample.computePasses),
        @"computeDispatches": @(latestSample.computeDispatches),
        @"psoSwitches": @(latestSample.psoSwitches),
        @"redundantPsoSwitches": @(latestSample.redundantPsoSwitches),
        @"commandBuffers": @(latestSample.commandBuffers)
    };

    NSDictionary<NSString *, id> *avgDict = @{
        @"drawCalls": @(pt_round2(sumDraws * invN)),
        @"indexedDrawCalls": @(pt_round2(sumIndexed * invN)),
        @"indirectDrawCalls": @(pt_round2(sumIndirect * invN)),
        @"triangles": @(pt_round2(sumTris * invN)),
        @"renderPasses": @(pt_round2(sumRPasses * invN)),
        @"emptyRenderPasses": @(pt_round2(sumEmptyPasses * invN)),
        @"computePasses": @(pt_round2(sumCPasses * invN)),
        @"computeDispatches": @(pt_round2(sumCDispatches * invN)),
        @"psoSwitches": @(pt_round2(sumPSO * invN)),
        @"redundantPsoSwitches": @(pt_round2(sumRedundantPSO * invN)),
        @"redundantPsoRatioPercent": @(pt_round2(redundantRatio)),
        @"commandBuffers": @(pt_round2(sumCBs * invN))
    };

    if (!device) {
        device = MTLCreateSystemDefaultDevice();
    }
    uint64_t currentAllocated = device ? (uint64_t)device.currentAllocatedSize : 0;
    uint64_t recommendedMax = 0;
    if (device) {
        if (@available(iOS 16.0, *)) {
            recommendedMax = (uint64_t)device.recommendedMaxWorkingSetSize;
        }
    }

    return @{
        @"ok": @YES,
        @"enabled": @(atomic_load(&gPerfEnabled)),
        @"window": @{
            @"requestedSeconds": @(windowSeconds),
            @"ringCapacity": @(PT_PERF_RING_CAPACITY),
            @"sampleCount": @(sampleCount),
            @"totalFramesSinceReset": @(totalFrames),
            @"elapsedSinceResetSeconds": @(pt_round2(resetTS > 0.0 ? (now - resetTS) : 0.0)),
            @"lastFrameAgeSeconds": @(lastTS > 0.0 ? pt_round2(now - lastTS) : -1.0)
        },
        @"fps": @{
            @"avg": @(pt_round2(avgFPS)),
            @"current": @(pt_round2(currentFPS)),
            @"min": @(pt_round2(minFPS)),
            @"max": @(pt_round2(maxFPS))
        },
        @"frameTimeMs": @{
            @"avg": @(pt_round2(avgFT)),
            @"min": @(pt_round2(minFT)),
            @"p50": @(pt_round2(p50FT)),
            @"p95": @(pt_round2(p95FT)),
            @"p99": @(pt_round2(p99FT)),
            @"max": @(pt_round2(maxFT))
        },
        @"gpuTimeMs": @{
            @"avg": @(pt_round2(avgGPU)),
            @"min": @(pt_round2(minGPU)),
            @"p95": @(pt_round2(p95GPU)),
            @"max": @(pt_round2(maxGPU)),
            @"completedFrames": @(gpuCount)
        },
        @"hitches": @{
            @"over33ms": @(hitches33),
            @"over50ms": @(hitches50),
            @"over100ms": @(hitches100),
            @"hitchRatePercent": @(pt_round2(hitchRate))
        },
        @"rendering": @{
            @"latest": latestDict,
            @"avgPerFrame": avgDict
        },
        @"resolution": @{
            @"width": @(width),
            @"height": @(height),
            @"pixelFormat": @(pixelFmt)
        },
        @"device": @{
            @"name": device.name ?: @"unknown",
            @"hasUnifiedMemory": @(device ? device.hasUnifiedMemory : NO),
            @"currentAllocatedBytes": @(currentAllocated),
            @"currentAllocatedMB": @(pt_round2((double)currentAllocated / (1024.0 * 1024.0))),
            @"recommendedMaxWorkingSetBytes": @(recommendedMax),
            @"recommendedMaxWorkingSetMB": @(pt_round2((double)recommendedMax / (1024.0 * 1024.0)))
        },
        @"process": pt_collectProcessMetrics(),
        @"platform": @{
            @"host": @"PlayCover-AppleSilicon",
            @"note": @"DrawCall, Pass, PSO, triangle and memory counts match iOS logic; absolute GPU time and thermal/tile-memory headroom differ from A-series iPhones."
        }
    };
}

+ (NSDictionary<NSString *, id> *)resetMetrics {
    CFTimeInterval now = CACurrentMediaTime();

    os_unfair_lock_lock(&gPerfLock);
    memset(&gAccum, 0, sizeof(gAccum));
    memset(gActiveEncoders, 0, sizeof(gActiveEncoders));
    memset(gRing, 0, sizeof(gRing));
    gLastFrameTimestamp = 0.0;
    gResetTimestamp = now;
    gTotalFramesSinceReset = 0;
    gHitchesOver33ms = 0;
    gHitchesOver50ms = 0;
    gHitchesOver100ms = 0;
    // Bump frame sequence so any in-flight command buffers cannot pollute the fresh window.
    gCurrentFrameSeq += 1;
    uint64_t nextSeq = gCurrentFrameSeq;
    os_unfair_lock_unlock(&gPerfLock);

    return @{
        @"ok": @YES,
        @"reset": @YES,
        @"nextFrameSeq": @(nextSeq)
    };
}

@end
