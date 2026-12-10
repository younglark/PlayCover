#import "MetalGPUTRaceCapture.h"
#import "MetalPerfHook.h"
#import "PlaySandbox.h"

@import QuartzCore;

#import <os/lock.h>
#import <pwd.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

typedef NS_ENUM(int, PTGPUTRaceState) {
    PTGPUTRaceStateIdle = 0,
    PTGPUTRaceStateArmed = 1,
    PTGPUTRaceStateStarting = 2,
    PTGPUTRaceStateCapturing = 3,
    PTGPUTRaceStateStopping = 4
};

static os_unfair_lock gGPUTRaceLock = OS_UNFAIR_LOCK_INIT;

static atomic_int gGPUTRaceState = PTGPUTRaceStateIdle;
static atomic_bool gGPUTRaceActive = false;
static atomic_bool gGPUTRaceEnvPrepared = false;
static atomic_bool gGPUTRaceEnvRequested = false;
static atomic_bool gHUDLogEnvRequested = false;

static id<MTLDevice> gPrimaryDevice = nil;
static NSUInteger gTargetFrames = 1;
static NSUInteger gCapturedFrames = 0;
static NSURL *gOutputURL = nil;
static dispatch_semaphore_t gCompletionSem = nil;
static NSError *gCaptureError = nil;
static CFTimeInterval gCaptureStartTS = 0.0;
static CFTimeInterval gCaptureEndTS = 0.0;
static NSString *gLastCapturePath = nil;
static BOOL gCancelRequested = NO;

static BOOL pt_envIsOne(const char *name) {
    const char *val = getenv(name);
    return (val != NULL && strcmp(val, "1") == 0);
}

static NSString *pt_realUserHome(void) {
    return PlaySandboxRealUserHome();
}

static NSString *pt_agentRootPath(void) {
    return [pt_realUserHome() stringByAppendingPathComponent:@"Library/Containers/io.playcover.PlayCover/Agent"];
}

static NSString *pt_bundleIdentifierSafe(void) {
    NSString *bid = PlaySandboxOriginalBundleID();
    return bid.length > 0 ? bid : @"unknown";
}

static NSString *pt_flagFilePath(void) {
    NSString *flagsDir = [pt_agentRootPath() stringByAppendingPathComponent:@"flags"];
    return [flagsDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.json", pt_bundleIdentifierSafe()]];
}

static NSString *pt_gputracesDirPath(void) {
    NSString *dir = [[pt_agentRootPath() stringByAppendingPathComponent:@"gputraces"]
                     stringByAppendingPathComponent:pt_bundleIdentifierSafe()];
    if (PlaySandboxIsActive()) {
        NSString *sb = PlaySandboxName();
        if (sb.length > 0) {
            dir = [dir stringByAppendingPathComponent:sb];
        }
    }
    return dir;
}

static NSDictionary<NSString *, id> *pt_readFlagDictionary(void) {
    NSString *path = pt_flagFilePath();
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length == 0) {
        return @{};
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([parsed isKindOfClass:[NSDictionary class]]) {
        return (NSDictionary<NSString *, id> *)parsed;
    }
    return @{};
}

static id<MTLDevice> _Nullable pt_ensureDevice(id<MTLDevice> _Nullable candidate) {
    os_unfair_lock_lock(&gGPUTRaceLock);
    if (candidate) {
        gPrimaryDevice = candidate;
    }
    id<MTLDevice> dev = gPrimaryDevice;
    os_unfair_lock_unlock(&gGPUTRaceLock);

    if (!dev) {
        dev = MTLCreateSystemDefaultDevice();
        if (dev) {
            os_unfair_lock_lock(&gGPUTRaceLock);
            if (!gPrimaryDevice) {
                gPrimaryDevice = dev;
            }
            dev = gPrimaryDevice;
            os_unfair_lock_unlock(&gGPUTRaceLock);
        }
    }
    return dev;
}

static double pt_gputraceRound2(double v) {
    return ((double)((long long)(v * 100.0 + (v >= 0.0 ? 0.5 : -0.5)))) / 100.0;
}

static NSDictionary<NSString *, id> *pt_parseTraceMetadata(NSURL *traceURL) {
    NSURL *metadataURL = [traceURL URLByAppendingPathComponent:@"metadata"];
    NSData *data = [NSData dataWithContentsOfURL:metadataURL];
    if (!data) {
        return @{};
    }
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                         options:NSPropertyListImmutable
                                                          format:NULL
                                                           error:nil];
    if (![plist isKindOfClass:[NSDictionary class]]) {
        return @{};
    }
    NSDictionary *raw = (NSDictionary *)plist;
    NSMutableDictionary<NSString *, id> *summary = [NSMutableDictionary dictionary];

    id uuid = raw[@"(uuid)"];
    if ([uuid isKindOfClass:[NSString class]]) {
        summary[@"uuid"] = uuid;
    }
    id frames = raw[@"DYCaptureEngine.captured_frames_count"];
    if ([frames isKindOfClass:[NSNumber class]]) {
        summary[@"capturedFramesCount"] = frames;
    }
    id api = raw[@"DYCaptureSession.graphics_api"];
    if ([api isKindOfClass:[NSNumber class]]) {
        summary[@"graphicsAPI"] = api;
    }

    NSMutableDictionary<NSString *, id> *unused = [NSMutableDictionary dictionary];
    for (NSString *key in raw) {
        if ([key hasPrefix:@"DYCaptureSession.unused"] && [raw[key] isKindOfClass:[NSNumber class]]) {
            NSString *shortKey = [key substringFromIndex:@"DYCaptureSession.".length];
            unused[shortKey] = raw[key];
        }
    }
    summary[@"unusedResources"] = unused;
    return summary;
}

static void pt_summarizeTraceDirectory(NSURL *traceURL,
                                      uint64_t *outBytes,
                                      NSUInteger *outTotalFiles,
                                      NSUInteger *outTextureFiles,
                                      NSUInteger *outBufferFiles,
                                      NSArray<NSDictionary<NSString *, id> *> * __autoreleasing *outTopFiles) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:traceURL
                                          includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                                                             options:0
                                                        errorHandler:nil];
    uint64_t totalBytes = 0;
    NSUInteger textureCount = 0;
    NSUInteger bufferCount = 0;
    NSMutableArray<NSDictionary<NSString *, id> *> *files = [NSMutableArray array];
    NSString *basePath = traceURL.path;

    for (NSURL *fileURL in enumerator) {
        NSNumber *isRegular = nil;
        [fileURL getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil];
        if (![isRegular boolValue]) { continue; }

        NSNumber *fileSize = nil;
        [fileURL getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];
        uint64_t bytes = [fileSize unsignedLongLongValue];
        totalBytes += bytes;

        NSString *lastName = fileURL.lastPathComponent;
        if ([lastName hasPrefix:@"MTLTexture-"]) {
            textureCount += 1;
        } else if ([lastName hasPrefix:@"MTLBuffer-"]) {
            bufferCount += 1;
        }

        NSString *rel = fileURL.path;
        if ([rel hasPrefix:basePath]) {
            rel = [rel substringFromIndex:basePath.length];
            if ([rel hasPrefix:@"/"]) {
                rel = [rel substringFromIndex:1];
            }
        }
        [files addObject:@{
            @"name": rel ?: lastName,
            @"bytes": @(bytes)
        }];
    }

    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"bytes"] compare:a[@"bytes"]];
    }];

    NSUInteger totalFiles = files.count;
    NSArray<NSDictionary<NSString *, id> *> *topFiles = (totalFiles > 25)
        ? [files subarrayWithRange:NSMakeRange(0, 25)]
        : files;

    *outBytes = totalBytes;
    *outTotalFiles = totalFiles;
    *outTextureFiles = textureCount;
    *outBufferFiles = bufferCount;
    *outTopFiles = topFiles;
}

static NSString *pt_stateName(PTGPUTRaceState state) {
    switch (state) {
    case PTGPUTRaceStateArmed:
        return @"armed";
    case PTGPUTRaceStateStarting:
        return @"starting";
    case PTGPUTRaceStateCapturing:
        return @"capturing";
    case PTGPUTRaceStateStopping:
        return @"stopping";
    default:
        return @"idle";
    }
}

@implementation MetalGPUTRaceCapture

+ (void)prepareEnvironmentBeforeMetalInit {
    bool expected = false;
    if (!atomic_compare_exchange_strong(&gGPUTRaceEnvPrepared, &expected, true)) {
        return;
    }

    // Sandboxed instances ignore shared bundle-level flag files by default so perf runs stay clean
    // unless --gputrace is explicitly requested for that sandbox.
    NSDictionary<NSString *, id> *flags = PlaySandboxIsActive() ? @{} : pt_readFlagDictionary();
    BOOL forceDisableGPUTRace = pt_envIsOne("PLAYTOOLS_DISABLE_GPUTRACE");
    BOOL flagGPUTRace = [flags[@"gputraceEnabled"] boolValue];
    BOOL envGPUTRace = pt_envIsOne("MTL_CAPTURE_ENABLED") ||
                       pt_envIsOne("METAL_CAPTURE_ENABLED") ||
                       pt_envIsOne("PLAYTOOLS_ENABLE_GPUTRACE");

    if (forceDisableGPUTRace) {
        unsetenv("MTL_CAPTURE_ENABLED");
        unsetenv("METAL_CAPTURE_ENABLED");
        atomic_store(&gGPUTRaceEnvRequested, false);
    } else if (flagGPUTRace || envGPUTRace) {
        setenv("MTL_CAPTURE_ENABLED", "1", 1);
        setenv("METAL_CAPTURE_ENABLED", "1", 1);
        atomic_store(&gGPUTRaceEnvRequested, true);
        NSLog(@"[PlayTools/GPUTRace] Enabled Metal capture layer before device init (flag=%d, env=%d)",
              flagGPUTRace, envGPUTRace);
    }

    BOOL flagHUDLog = [flags[@"hudLogEnabled"] boolValue];
    BOOL envHUDLog = pt_envIsOne("PLAYTOOLS_ENABLE_HUD_LOG") ||
                     (pt_envIsOne("MTL_HUD_LOG_ENABLED") && pt_envIsOne("MTL_HUD_LOG_SHADER_ENABLED"));

    if (flagHUDLog || envHUDLog) {
        setenv("MTL_HUD_ENABLED", "1", 1);
        setenv("MTL_HUD_LOG_ENABLED", "1", 1);
        setenv("MTL_HUD_LOG_SHADER_ENABLED", "1", 1);
        atomic_store(&gHUDLogEnvRequested, true);
        NSLog(@"[PlayTools/GPUTRace] Enabled Metal HUD shader logging before device init");
    }
}

+ (void)setPrimaryDevice:(nullable id<MTLDevice>)device {
    if (!device) { return; }
    os_unfair_lock_lock(&gGPUTRaceLock);
    gPrimaryDevice = device;
    os_unfair_lock_unlock(&gGPUTRaceLock);
}

+ (BOOL)isCaptureActive {
    return atomic_load(&gGPUTRaceActive);
}

+ (void)onPrimaryFrameBoundaryWithDevice:(nullable id<MTLDevice>)device {
    int fastState = atomic_load(&gGPUTRaceState);
    if (fastState == PTGPUTRaceStateIdle ||
        fastState == PTGPUTRaceStateStarting ||
        fastState == PTGPUTRaceStateStopping) {
        return;
    }

    if (fastState == PTGPUTRaceStateArmed) {
        id<MTLDevice> captureDevice = nil;
        NSURL *outputURL = nil;
        BOOL claimedStart = NO;

        os_unfair_lock_lock(&gGPUTRaceLock);
        if (atomic_load(&gGPUTRaceState) == PTGPUTRaceStateArmed) {
            if (device) {
                gPrimaryDevice = device;
            }
            captureDevice = gPrimaryDevice;
            outputURL = gOutputURL;
            gCapturedFrames = 0;
            gCaptureStartTS = CACurrentMediaTime();
            gCancelRequested = NO;
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateStarting);
            atomic_store(&gGPUTRaceActive, true);
            claimedStart = YES;
        }
        os_unfair_lock_unlock(&gGPUTRaceLock);

        if (!claimedStart || !outputURL) {
            return;
        }
        if (!captureDevice) {
            captureDevice = pt_ensureDevice(nil);
        }

        MTLCaptureDescriptor *desc = [[MTLCaptureDescriptor alloc] init];
        desc.captureObject = captureDevice;
        desc.destination = MTLCaptureDestinationGPUTraceDocument;
        desc.outputURL = outputURL;

        NSError *startErr = nil;
        MTLCaptureManager *mgr = [MTLCaptureManager sharedCaptureManager];
        BOOL started = [mgr startCaptureWithDescriptor:desc error:&startErr];

        BOOL cancelledAfterStart = NO;
        dispatch_semaphore_t semToSignal = nil;
        os_unfair_lock_lock(&gGPUTRaceLock);
        if (!started) {
            gCaptureError = startErr ?: [NSError errorWithDomain:@"io.playcover.gputrace"
                                                            code:-1
                                                        userInfo:@{NSLocalizedDescriptionKey: @"startCaptureWithDescriptor failed"}];
            gCancelRequested = NO;
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateIdle);
            atomic_store(&gGPUTRaceActive, false);
            semToSignal = gCompletionSem;
            gCompletionSem = nil;
        } else if (gCancelRequested) {
            cancelledAfterStart = YES;
            gCancelRequested = NO;
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateStopping);
            semToSignal = gCompletionSem;
            gCompletionSem = nil;
        } else {
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateCapturing);
        }
        os_unfair_lock_unlock(&gGPUTRaceLock);

        if (!started) {
            if (semToSignal) {
                dispatch_semaphore_signal(semToSignal);
            }
            return;
        }

        if (cancelledAfterStart) {
            [mgr stopCapture];
            os_unfair_lock_lock(&gGPUTRaceLock);
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateIdle);
            atomic_store(&gGPUTRaceActive, false);
            os_unfair_lock_unlock(&gGPUTRaceLock);
            [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
            if (semToSignal) {
                dispatch_semaphore_signal(semToSignal);
            }
        }
        return;
    }

    if (fastState == PTGPUTRaceStateCapturing) {
        BOOL claimedStop = NO;
        NSURL *completedURL = nil;

        os_unfair_lock_lock(&gGPUTRaceLock);
        if (atomic_load(&gGPUTRaceState) == PTGPUTRaceStateCapturing) {
            gCapturedFrames += 1;
            if (gCapturedFrames >= gTargetFrames) {
                claimedStop = YES;
                completedURL = gOutputURL;
                atomic_store(&gGPUTRaceState, PTGPUTRaceStateStopping);
            }
        }
        os_unfair_lock_unlock(&gGPUTRaceLock);

        if (!claimedStop) {
            return;
        }

        [[MTLCaptureManager sharedCaptureManager] stopCapture];

        dispatch_semaphore_t semToSignal = nil;
        os_unfair_lock_lock(&gGPUTRaceLock);
        gCaptureEndTS = CACurrentMediaTime();
        if (completedURL) {
            gLastCapturePath = completedURL.path;
        }
        atomic_store(&gGPUTRaceState, PTGPUTRaceStateIdle);
        atomic_store(&gGPUTRaceActive, false);
        semToSignal = gCompletionSem;
        gCompletionSem = nil;
        os_unfair_lock_unlock(&gGPUTRaceLock);

        if (semToSignal) {
            dispatch_semaphore_signal(semToSignal);
        }
    }
}

+ (NSDictionary<NSString *, id> *)statusDictionary {
    id<MTLDevice> dev = pt_ensureDevice(nil);
    MTLCaptureManager *mgr = [MTLCaptureManager sharedCaptureManager];
    BOOL supported = [mgr supportsDestination:MTLCaptureDestinationGPUTraceDocument];

    os_unfair_lock_lock(&gGPUTRaceLock);
    PTGPUTRaceState state = (PTGPUTRaceState)atomic_load(&gGPUTRaceState);
    NSString *lastPath = gLastCapturePath ?: @"";
    os_unfair_lock_unlock(&gGPUTRaceLock);

    return @{
        @"ok": @YES,
        @"supported": @(supported),
        @"capturing": @(mgr.isCapturing || state != PTGPUTRaceStateIdle),
        @"state": pt_stateName(state),
        @"envRequested": @(atomic_load(&gGPUTRaceEnvRequested)),
        @"hudLogEnvRequested": @(atomic_load(&gHUDLogEnvRequested)),
        @"mtlCaptureEnabled": @(pt_envIsOne("MTL_CAPTURE_ENABLED") || pt_envIsOne("METAL_CAPTURE_ENABLED")),
        @"deviceClass": dev ? NSStringFromClass([dev class]) : @"none",
        @"deviceName": dev.name ?: @"unknown",
        @"lastCapturePath": lastPath,
        @"flagFilePath": pt_flagFilePath()
    };
}

+ (NSDictionary<NSString *, id> *)captureFrames:(NSUInteger)frameCount
                                 timeoutSeconds:(double)timeoutSeconds {
    NSUInteger clampedFrames = MAX((NSUInteger)1, MIN((NSUInteger)5, frameCount));
    double clampedTimeout = (timeoutSeconds > 0.0) ? MIN(60.0, MAX(1.0, timeoutSeconds)) : 10.0;

    id<MTLDevice> dev = pt_ensureDevice(nil);
    MTLCaptureManager *mgr = [MTLCaptureManager sharedCaptureManager];
    if (![mgr supportsDestination:MTLCaptureDestinationGPUTraceDocument]) {
        return @{
            @"ok": @NO,
            @"error": @"gputrace_not_enabled",
            @"supported": @NO,
            @"deviceClass": dev ? NSStringFromClass([dev class]) : @"none",
            @"flagFilePath": pt_flagFilePath(),
            @"message": @"Metal GPU capture layer is not active in this process. Launch via 'playcover-ctl gputrace launch --relaunch' or run 'playcover-ctl gputrace enable' before starting the app."
        };
    }

    NSString *dirPath = pt_gputracesDirPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *dirErr = nil;
    if (![fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
        return @{
            @"ok": @NO,
            @"error": @"output_dir_failed",
            @"message": dirErr.localizedDescription ?: @"Failed to create gputraces directory"
        };
    }

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyyMMdd-HHmmss-SSS";
    NSString *fileName = [NSString stringWithFormat:@"%@_pid%d_%luf.gputrace",
                          [df stringFromDate:[NSDate date]],
                          (int)getpid(),
                          (unsigned long)clampedFrames];
    NSURL *outputURL = [NSURL fileURLWithPath:[dirPath stringByAppendingPathComponent:fileName]];
    [fm removeItemAtURL:outputURL error:nil];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    os_unfair_lock_lock(&gGPUTRaceLock);
    if (atomic_load(&gGPUTRaceState) != PTGPUTRaceStateIdle || mgr.isCapturing) {
        os_unfair_lock_unlock(&gGPUTRaceLock);
        return @{
            @"ok": @NO,
            @"error": @"gputrace_already_active",
            @"message": @"A .gputrace capture is already in progress."
        };
    }
    gTargetFrames = clampedFrames;
    gCapturedFrames = 0;
    gOutputURL = outputURL;
    gCompletionSem = sem;
    gCaptureError = nil;
    gCaptureStartTS = 0.0;
    gCaptureEndTS = 0.0;
    gCancelRequested = NO;
    atomic_store(&gGPUTRaceActive, false);
    atomic_store(&gGPUTRaceState, PTGPUTRaceStateArmed);
    os_unfair_lock_unlock(&gGPUTRaceLock);

    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(clampedTimeout * NSEC_PER_SEC));
    long waitRes = dispatch_semaphore_wait(sem, deadline);
    if (waitRes != 0) {
        BOOL needStop = NO;
        BOOL canRemovePartial = NO;
        os_unfair_lock_lock(&gGPUTRaceLock);
        int stateOnTimeout = atomic_load(&gGPUTRaceState);
        gCompletionSem = nil;
        if (stateOnTimeout == PTGPUTRaceStateArmed) {
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateIdle);
            atomic_store(&gGPUTRaceActive, false);
            canRemovePartial = YES;
        } else if (stateOnTimeout == PTGPUTRaceStateStarting) {
            gCancelRequested = YES;
        } else if (stateOnTimeout == PTGPUTRaceStateCapturing) {
            needStop = YES;
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateStopping);
        }
        // If PTGPUTRaceStateStopping, frame-boundary thread owns stopCapture & file flush.
        os_unfair_lock_unlock(&gGPUTRaceLock);

        if (needStop) {
            [mgr stopCapture];
            os_unfair_lock_lock(&gGPUTRaceLock);
            atomic_store(&gGPUTRaceState, PTGPUTRaceStateIdle);
            atomic_store(&gGPUTRaceActive, false);
            os_unfair_lock_unlock(&gGPUTRaceLock);
            canRemovePartial = YES;
        }
        if (canRemovePartial) {
            [fm removeItemAtURL:outputURL error:nil];
        }

        return @{
            @"ok": @NO,
            @"error": @"gputrace_timeout",
            @"message": [NSString stringWithFormat:@"Timed out after %.1fs waiting for %lu frame boundary(s).",
                         clampedTimeout, (unsigned long)clampedFrames]
        };
    }

    os_unfair_lock_lock(&gGPUTRaceLock);
    NSError *err = gCaptureError;
    NSUInteger capturedFrames = gCapturedFrames;
    CFTimeInterval durationSec = (gCaptureEndTS > gCaptureStartTS && gCaptureStartTS > 0.0)
        ? (gCaptureEndTS - gCaptureStartTS)
        : 0.0;
    os_unfair_lock_unlock(&gGPUTRaceLock);

    if (err) {
        [fm removeItemAtURL:outputURL error:nil];
        return @{
            @"ok": @NO,
            @"error": @"gputrace_failed",
            @"message": err.localizedDescription ?: @"Metal capture failed."
        };
    }

    uint64_t totalBytes = 0;
    NSUInteger totalFiles = 0;
    NSUInteger textureFiles = 0;
    NSUInteger bufferFiles = 0;
    NSArray<NSDictionary<NSString *, id> *> *topFiles = @[];
    pt_summarizeTraceDirectory(outputURL, &totalBytes, &totalFiles, &textureFiles, &bufferFiles, &topFiles);
    NSDictionary<NSString *, id> *metadata = pt_parseTraceMetadata(outputURL);

    NSDictionary<NSString *, id> *perfSnapshot = [MetalPerfHook metricsSnapshotWithWindowSeconds:0.0];
    NSDictionary<NSString *, id> *rendering = perfSnapshot[@"rendering"];
    NSDictionary<NSString *, id> *latestFrame = [rendering isKindOfClass:[NSDictionary class]]
        ? (rendering[@"latest"] ?: @{})
        : @{};
    NSDictionary<NSString *, id> *resolution = perfSnapshot[@"resolution"] ?: @{};

    return @{
        @"ok": @YES,
        @"path": outputURL.path,
        @"frames": @(capturedFrames),
        @"durationMs": @(pt_gputraceRound2(durationSec * 1000.0)),
        @"sizeBytes": @(totalBytes),
        @"sizeMB": @(pt_gputraceRound2((double)totalBytes / (1024.0 * 1024.0))),
        @"fileCount": @(totalFiles),
        @"textureFileCount": @(textureFiles),
        @"bufferFileCount": @(bufferFiles),
        @"filesTruncated": @(totalFiles > topFiles.count),
        @"topFiles": topFiles,
        @"metadata": metadata,
        @"resolution": resolution,
        @"renderingLatest": latestFrame
    };
}

@end
