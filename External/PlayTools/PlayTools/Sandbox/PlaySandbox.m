//
//  PlaySandbox.m
//  PlayTools
//

#import "PlaySandbox.h"

#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <pwd.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>
#import <sys/file.h>
#import <time.h>
#import <unistd.h>

static os_unfair_lock gSandboxLock = OS_UNFAIR_LOCK_INIT;
static _Atomic(BOOL) gSandboxBootstrapped = NO;
static _Thread_local BOOL tInSandboxBootstrap = NO;

static BOOL gSandboxActive = NO;
static BOOL gSpoofBundleID = NO;
static int gSandboxLockFD = -1;

static NSString *gSandboxName = nil;
static NSString *gSandboxRoot = nil;
static NSString *gRuntimeBundleID = @"";
static NSString *gOriginalBundleID = @"";
static CFStringRef gOriginalBundleIDCF = NULL;
static NSString *gLaunchID = nil;
static NSString *gIDFVString = nil;
static NSUUID *gSandboxIDFV = nil;
static NSDictionary<NSString *, id> *gSpoofedInfoDictionary = nil;
static CFDictionaryRef gSpoofedInfoDictionaryCF = NULL;

// Original ObjC IMPs saved strictly before calling method_setImplementation
static IMP gOrigBundleIdentifierIMP = NULL;
static IMP gOrigObjectForInfoKeyIMP = NULL;
static IMP gOrigInfoDictionaryIMP = NULL;
static IMP gOrigIDFVIMP = NULL;

__attribute__((noinline, optnone))
static void *ps_bound_replacee(const void * const *replaceeSlot) {
    return *(void *volatile *)replaceeSlot;
}

static NSString * _Nullable ps_nonEmptyEnv(const char *name) {
    const char *val = getenv(name);
    if (val == NULL || val[0] == '\0') {
        return nil;
    }
    NSString *str = [NSString stringWithUTF8String:val];
    return str.length > 0 ? str : nil;
}

static NSString *ps_resolveRealUserHome(void) {
    struct passwd *pw = getpwuid(getuid());
    if (pw != NULL && pw->pw_dir != NULL && pw->pw_dir[0] != '\0') {
        NSString *home = [NSString stringWithUTF8String:pw->pw_dir];
        if (home.length > 0) {
            return home;
        }
    }
    return NSHomeDirectory();
}

static NSDictionary<NSString *, id> * _Nullable ps_readSandboxMeta(NSString *sandboxRoot) {
    if (sandboxRoot.length == 0) {
        return nil;
    }
    NSString *metaPath = [sandboxRoot stringByAppendingPathComponent:@"meta.json"];
    NSData *data = [NSData dataWithContentsOfFile:metaPath];
    if (!data || data.length == 0) {
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [parsed isKindOfClass:[NSDictionary class]] ? (NSDictionary<NSString *, id> *)parsed : nil;
}

static BOOL ps_shouldSpoofForCaller(void *retAddr) {
    if (retAddr == NULL) {
        return NO;
    }
    Dl_info info;
    if (dladdr(retAddr, &info) == 0 || info.dli_fname == NULL) {
        return NO;
    }
    const char *path = info.dli_fname;
    if (strncmp(path, "/System/", 8) == 0 ||
        strncmp(path, "/usr/lib/", 9) == 0 ||
        strncmp(path, "/Library/Apple/", 15) == 0) {
        return NO;
    }
    if (strstr(path, "PlayTools.framework") != NULL ||
        strstr(path, "AKInterface.bundle") != NULL) {
        return NO;
    }
    return YES;
}

#pragma mark - CFBundle Interpose (Spoof Mode)

static CFStringRef pt_CFBundleGetIdentifier(CFBundleRef bundle);
static CFTypeRef pt_CFBundleGetValueForInfoDictionaryKey(CFBundleRef bundle, CFStringRef key);
static CFDictionaryRef pt_CFBundleGetInfoDictionary(CFBundleRef bundle);

typedef CFStringRef (*ps_cfbundle_id_fn)(CFBundleRef);
typedef CFTypeRef (*ps_cfbundle_value_fn)(CFBundleRef, CFStringRef);
typedef CFDictionaryRef (*ps_cfbundle_info_fn)(CFBundleRef);

__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_CFBundleGetIdentifier
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_CFBundleGetIdentifier,
        (const void *)(unsigned long)&CFBundleGetIdentifier,
};

__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_CFBundleGetValueForInfoDictionaryKey
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_CFBundleGetValueForInfoDictionaryKey,
        (const void *)(unsigned long)&CFBundleGetValueForInfoDictionaryKey,
};

__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_CFBundleGetInfoDictionary
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_CFBundleGetInfoDictionary,
        (const void *)(unsigned long)&CFBundleGetInfoDictionary,
};

static CFStringRef pt_CFBundleGetIdentifier(CFBundleRef bundle) {
    ps_cfbundle_id_fn real_fn = (ps_cfbundle_id_fn)ps_bound_replacee(&_interpose_CFBundleGetIdentifier.replacee);
    if (atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire) &&
        gSandboxActive && gSpoofBundleID && gOriginalBundleIDCF != NULL &&
        bundle != NULL && bundle == CFBundleGetMainBundle()) {
        if (ps_shouldSpoofForCaller(__builtin_return_address(0))) {
            return gOriginalBundleIDCF;
        }
    }
    return real_fn(bundle);
}

static CFTypeRef pt_CFBundleGetValueForInfoDictionaryKey(CFBundleRef bundle, CFStringRef key) {
    ps_cfbundle_value_fn real_fn = (ps_cfbundle_value_fn)ps_bound_replacee(&_interpose_CFBundleGetValueForInfoDictionaryKey.replacee);
    if (atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire) &&
        gSandboxActive && gSpoofBundleID && gOriginalBundleIDCF != NULL &&
        bundle != NULL && bundle == CFBundleGetMainBundle() &&
        key != NULL && CFEqual(key, kCFBundleIdentifierKey)) {
        if (ps_shouldSpoofForCaller(__builtin_return_address(0))) {
            return gOriginalBundleIDCF;
        }
    }
    return real_fn(bundle, key);
}

static CFDictionaryRef pt_CFBundleGetInfoDictionary(CFBundleRef bundle) {
    ps_cfbundle_info_fn real_fn = (ps_cfbundle_info_fn)ps_bound_replacee(&_interpose_CFBundleGetInfoDictionary.replacee);
    if (atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire) &&
        gSandboxActive && gSpoofBundleID && gSpoofedInfoDictionaryCF != NULL &&
        bundle != NULL && bundle == CFBundleGetMainBundle()) {
        if (ps_shouldSpoofForCaller(__builtin_return_address(0))) {
            return gSpoofedInfoDictionaryCF;
        }
    }
    return real_fn(bundle);
}

#pragma mark - ObjC Swizzles

static NSString *ps_swizzled_bundleIdentifier(id selfObj, SEL _cmd) {
    if (gSandboxActive && gSpoofBundleID && gOriginalBundleID.length > 0 && selfObj == [NSBundle mainBundle]) {
        if (ps_shouldSpoofForCaller(__builtin_return_address(0))) {
            return gOriginalBundleID;
        }
    }
    return ((NSString *(*)(id, SEL))gOrigBundleIdentifierIMP)(selfObj, _cmd);
}

static id ps_swizzled_objectForInfoDictionaryKey(id selfObj, SEL _cmd, NSString *key) {
    if (gSandboxActive && gSpoofBundleID && gOriginalBundleID.length > 0 &&
        selfObj == [NSBundle mainBundle] && [key isEqualToString:@"CFBundleIdentifier"]) {
        if (ps_shouldSpoofForCaller(__builtin_return_address(0))) {
            return gOriginalBundleID;
        }
    }
    return ((id (*)(id, SEL, NSString *))gOrigObjectForInfoKeyIMP)(selfObj, _cmd, key);
}

static NSDictionary *ps_swizzled_infoDictionary(id selfObj, SEL _cmd) {
    if (gSandboxActive && gSpoofBundleID && gSpoofedInfoDictionary != nil && selfObj == [NSBundle mainBundle]) {
        if (ps_shouldSpoofForCaller(__builtin_return_address(0))) {
            return gSpoofedInfoDictionary;
        }
    }
    return ((NSDictionary *(*)(id, SEL))gOrigInfoDictionaryIMP)(selfObj, _cmd);
}

static NSUUID *ps_swizzled_identifierForVendor(id selfObj, SEL _cmd) {
    if (gSandboxActive && gSandboxIDFV != nil) {
        return gSandboxIDFV;
    }
    return ((NSUUID *(*)(id, SEL))gOrigIDFVIMP)(selfObj, _cmd);
}

static void ps_installIDFVHook(void) {
    Method m = class_getInstanceMethod([UIDevice class], @selector(identifierForVendor));
    if (m != NULL) {
        gOrigIDFVIMP = method_getImplementation(m);
        method_setImplementation(m, (IMP)ps_swizzled_identifierForVendor);
    }
}

static void ps_installBundleSpoofHooks(NSDictionary<NSString *, id> *rawInfo) {
    if (rawInfo != nil) {
        NSMutableDictionary<NSString *, id> *copy = [rawInfo mutableCopy];
        copy[@"CFBundleIdentifier"] = gOriginalBundleID;
        gSpoofedInfoDictionary = [copy copy];
        gSpoofedInfoDictionaryCF = (CFDictionaryRef)CFRetain((__bridge CFDictionaryRef)gSpoofedInfoDictionary);
    }

    Class bundleCls = [NSBundle class];
    Method mId = class_getInstanceMethod(bundleCls, @selector(bundleIdentifier));
    if (mId != NULL) {
        gOrigBundleIdentifierIMP = method_getImplementation(mId);
        method_setImplementation(mId, (IMP)ps_swizzled_bundleIdentifier);
    }

    Method mObj = class_getInstanceMethod(bundleCls, @selector(objectForInfoDictionaryKey:));
    if (mObj != NULL) {
        gOrigObjectForInfoKeyIMP = method_getImplementation(mObj);
        method_setImplementation(mObj, (IMP)ps_swizzled_objectForInfoDictionaryKey);
    }

    Method mInfo = class_getInstanceMethod(bundleCls, @selector(infoDictionary));
    if (mInfo != NULL) {
        gOrigInfoDictionaryIMP = method_getImplementation(mInfo);
        method_setImplementation(mInfo, (IMP)ps_swizzled_infoDictionary);
    }
}

static void ps_acquireSandboxLockFile(NSString *sandboxRoot) {
    if (sandboxRoot.length == 0) {
        return;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:sandboxRoot
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    NSString *lockPath = [sandboxRoot stringByAppendingPathComponent:@".sandbox.lock"];
    int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) {
        NSLog(@"[PlayTools/Sandbox] Failed to open lock file at %@: errno=%d", lockPath, errno);
        return;
    }

    int flockResult = -1;
    for (int attempt = 0; attempt < 5; attempt++) {
        flockResult = flock(fd, LOCK_EX | LOCK_NB);
        if (flockResult == 0) {
            break;
        }
        if (errno != EWOULDBLOCK && errno != EAGAIN && errno != EINTR) {
            break;
        }
        struct timespec ts = { 0, 20000000L };
        nanosleep(&ts, NULL);
    }

    if (flockResult == 0) {
        if (ftruncate(fd, 0) == 0) {
            char buf[64];
            int len = snprintf(buf, sizeof(buf), "%d\n", (int)getpid());
            if (len > 0) {
                ssize_t written = write(fd, buf, (size_t)len);
                (void)written;
            }
        }
        gSandboxLockFD = fd;
    } else if (errno == EWOULDBLOCK || errno == EAGAIN) {
        NSLog(@"[PlayTools/Sandbox] Another process already holds .sandbox.lock at %@; terminating duplicate sandbox process.", lockPath);
        close(fd);
        _exit(1);
    } else {
        NSLog(@"[PlayTools/Sandbox] flock failed for %@: errno=%d", lockPath, errno);
        close(fd);
    }
}

void PlaySandboxBootstrap(void) {
    if (atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire) || tInSandboxBootstrap) {
        return;
    }

    os_unfair_lock_lock(&gSandboxLock);
    if (atomic_load_explicit(&gSandboxBootstrapped, memory_order_relaxed)) {
        os_unfair_lock_unlock(&gSandboxLock);
        return;
    }
    tInSandboxBootstrap = YES;

    // Capture untouched bundle metadata before installing any Bundle swizzles.
    NSBundle *mainBundle = [NSBundle mainBundle];
    NSDictionary<NSString *, id> *rawInfo = mainBundle.infoDictionary ?: @{};
    NSString *rawRuntimeID = rawInfo[@"CFBundleIdentifier"];
    if (![rawRuntimeID isKindOfClass:[NSString class]] || rawRuntimeID.length == 0) {
        rawRuntimeID = mainBundle.bundleIdentifier ?: @"";
    }
    gRuntimeBundleID = [rawRuntimeID copy] ?: @"";

    NSString *plistOrigID = rawInfo[@"PlayCoverOriginalBundleID"];
    NSString *plistSandboxName = rawInfo[@"PlayCoverSandboxName"];
    NSString *envSandboxName = ps_nonEmptyEnv("PLAYCOVER_SANDBOX_NAME");
    NSString *resolvedSandboxName = (envSandboxName.length > 0) ? envSandboxName
        : ([plistSandboxName isKindOfClass:[NSString class]] && plistSandboxName.length > 0 ? plistSandboxName : nil);

    if (resolvedSandboxName.length > 0) {
        gSandboxActive = YES;
        gSandboxName = [[resolvedSandboxName lowercaseString] copy];

        if ([plistOrigID isKindOfClass:[NSString class]] && plistOrigID.length > 0) {
            gOriginalBundleID = [plistOrigID copy];
        } else {
            gOriginalBundleID = gRuntimeBundleID;
        }
        gOriginalBundleIDCF = (CFStringRef)CFRetain((__bridge CFStringRef)gOriginalBundleID);

        NSString *envRoot = ps_nonEmptyEnv("PLAYCOVER_SANDBOX_ROOT");
        if (envRoot.length > 0) {
            gSandboxRoot = [envRoot copy];
        } else {
            NSString *containerRoot = [ps_resolveRealUserHome()
                stringByAppendingPathComponent:@"Library/Containers/io.playcover.PlayCover/Sandboxes"];
            gSandboxRoot = [[[containerRoot stringByAppendingPathComponent:gOriginalBundleID]
                stringByAppendingPathComponent:gSandboxName] copy];
        }

        gLaunchID = [ps_nonEmptyEnv("PLAYCOVER_SANDBOX_LAUNCH_ID") copy];

        // Fallback to meta.json when launched directly (e.g., from Finder) without CLI env vars.
        NSDictionary<NSString *, id> *metaDict = nil;
        NSString *envIDFV = ps_nonEmptyEnv("PLAYCOVER_SANDBOX_IDFV");
        if (envIDFV.length > 0) {
            NSUUID *parsed = [[NSUUID alloc] initWithUUIDString:envIDFV];
            if (parsed != nil) {
                gSandboxIDFV = parsed;
                gIDFVString = [parsed.UUIDString copy];
            }
        }
        if (gSandboxIDFV == nil) {
            metaDict = ps_readSandboxMeta(gSandboxRoot);
            NSString *metaIDFV = metaDict[@"idfvUUID"];
            if ([metaIDFV isKindOfClass:[NSString class]] && metaIDFV.length > 0) {
                NSUUID *parsed = [[NSUUID alloc] initWithUUIDString:metaIDFV];
                if (parsed != nil) {
                    gSandboxIDFV = parsed;
                    gIDFVString = [parsed.UUIDString copy];
                }
            }
        }
        if (gSandboxIDFV == nil) {
            gSandboxIDFV = [NSUUID UUID];
            gIDFVString = [gSandboxIDFV.UUIDString copy];
        }

        NSString *spoofEnv = ps_nonEmptyEnv("PLAYCOVER_SANDBOX_SPOOF_BUNDLE_ID");
        if (spoofEnv != nil) {
            gSpoofBundleID = ([spoofEnv isEqualToString:@"1"] || [[spoofEnv lowercaseString] isEqualToString:@"true"]);
        } else {
            if (metaDict == nil) {
                metaDict = ps_readSandboxMeta(gSandboxRoot);
            }
            id metaSpoof = metaDict[@"spoofBundleId"];
            gSpoofBundleID = [metaSpoof isKindOfClass:[NSNumber class]] ? [metaSpoof boolValue] : NO;
        }

        ps_acquireSandboxLockFile(gSandboxRoot);
        ps_installIDFVHook();
        if (gSpoofBundleID && ![gOriginalBundleID isEqualToString:gRuntimeBundleID]) {
            ps_installBundleSpoofHooks(rawInfo);
        }

        NSLog(@"[PlayTools/Sandbox] Active sandbox='%@' origBundle='%@' runtimeBundle='%@' spoof=%d",
              gSandboxName, gOriginalBundleID, gRuntimeBundleID, gSpoofBundleID);
    } else {
        gSandboxActive = NO;
        gOriginalBundleID = gRuntimeBundleID;
        gOriginalBundleIDCF = (CFStringRef)CFRetain((__bridge CFStringRef)gOriginalBundleID);
    }

    tInSandboxBootstrap = NO;
    atomic_store_explicit(&gSandboxBootstrapped, YES, memory_order_release);
    os_unfair_lock_unlock(&gSandboxLock);
}

BOOL PlaySandboxIsActive(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gSandboxActive;
}

NSString * _Nullable PlaySandboxName(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gSandboxName;
}

NSString * _Nullable PlaySandboxRoot(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gSandboxRoot;
}

NSString *PlaySandboxOriginalBundleID(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gOriginalBundleID ?: @"";
}

NSString *PlaySandboxRuntimeBundleID(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gRuntimeBundleID ?: @"";
}

NSString * _Nullable PlaySandboxLaunchID(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gLaunchID;
}

NSString * _Nullable PlaySandboxIDFVString(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gIDFVString;
}

BOOL PlaySandboxIsSpoofBundleIDEnabled(void) {
    if (!atomic_load_explicit(&gSandboxBootstrapped, memory_order_acquire)) {
        PlaySandboxBootstrap();
    }
    return gSpoofBundleID;
}

NSString *PlaySandboxRealUserHome(void) {
    return ps_resolveRealUserHome();
}

static NSString *ps_adjustedWindowTitle(NSString *title) {
    if (!gSandboxActive || gSandboxName.length == 0 || title == nil || title.length == 0) {
        return title;
    }
    NSString *suffix = [NSString stringWithFormat:@" [%@]", gSandboxName];
    if ([title hasSuffix:suffix]) {
        return title;
    }
    return [title stringByAppendingString:suffix];
}

void PlaySandboxInstallWindowTitleHook(void) {
    if (!PlaySandboxIsActive()) {
        return;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class nsWindowCls = NSClassFromString(@"NSWindow");
        Class nsPanelCls = NSClassFromString(@"NSPanel");
        if (!nsWindowCls) {
            return;
        }
        Method setTitleMethod = class_getInstanceMethod(nsWindowCls, @selector(setTitle:));
        if (!setTitleMethod) {
            return;
        }
        IMP origSetTitle = method_getImplementation(setTitleMethod);
        id block = ^(id selfObj, NSString *title) {
            NSString *finalTitle = title;
            if (!nsPanelCls || ![selfObj isKindOfClass:nsPanelCls]) {
                finalTitle = ps_adjustedWindowTitle(title);
            }
            ((void (*)(id, SEL, NSString *))origSetTitle)(selfObj, @selector(setTitle:), finalTitle);
        };
        method_setImplementation(setTitleMethod, imp_implementationWithBlock(block));
    });
}

__attribute__((visibility("hidden")))
@interface PlaySandboxEarlyLoader : NSObject
@end

@implementation PlaySandboxEarlyLoader
+ (void)load {
    PlaySandboxBootstrap();
}
@end
