//
//  PlayLoader.m
//  PlayTools
//

#include <Foundation/Foundation.h>
#include <errno.h>
#include <sys/sysctl.h>

#import "PlayLoader.h"
#import "MetalGPUTRaceCapture.h"
#import "PlaySandbox.h"
#import <PlayTools/PlayTools-Swift.h>
#import <sys/utsname.h>
#import "NSObject+Swizzle.h"
#import <dlfcn.h>

@import MachO;

// Get device model from playcover .plist
// With a null terminator
#define DEVICE_MODEL [[[PlaySettings shared] deviceModel] cStringUsingEncoding:NSUTF8StringEncoding]
#define OEM_ID [[[PlaySettings shared] oemID] cStringUsingEncoding:NSUTF8StringEncoding]
#define PLATFORM_IOS 2

// Define dyld_get_active_platform function for interpose
int dyld_get_active_platform(void);
int pt_dyld_get_active_platform(void) { return PLATFORM_IOS; }

// A guest fishhook rewrites this image's GOT for sysctl, sysctlbyname, and
// uname, then calls the pointer it saved — these wrappers. A by-name call
// tail-calls that GOT entry and recurses until the stack guard. Dyld binds
// the interpose replacee to the real libsystem function before any code runs,
// and fishhook does not walk __interpose. dlsym(RTLD_NEXT) returns the
// wrapper, so the real call has to load this slot. optnone keeps the load
// from being folded back into a GOT-relative call of the same symbol.
__attribute__((noinline, optnone))
static void *pc_bound_replacee(const void * const *replaceeSlot) {
    return *(void *volatile *)replaceeSlot;
}

static int pt_uname(struct utsname *uts);
static int pt_sysctl(int *name, u_int types, void *buf, size_t *size, void *arg0, size_t arg1);
static int pt_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen);

typedef int (*pc_uname_fn)(struct utsname *);
typedef int (*pc_sysctl_fn)(int *, u_int, void *, size_t *, void *, size_t);
typedef int (*pc_sysctlbyname_fn)(const char *, void *, size_t *, void *, size_t);

__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_uname
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_uname,
        (const void *)(unsigned long)&uname,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_sysctlbyname
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_sysctlbyname,
        (const void *)(unsigned long)&sysctlbyname,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_sysctl
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_sysctl,
        (const void *)(unsigned long)&sysctl,
};

// Change the machine output by uname to match expected output on iOS
static int pt_uname(struct utsname *uts) {
    pc_uname_fn real_uname = (pc_uname_fn)pc_bound_replacee(&_interpose_uname.replacee);
    real_uname(uts);
    strncpy(uts->machine, DEVICE_MODEL, sizeof(uts->machine) - 1);
    uts->machine[sizeof(uts->machine) - 1] = '\0';
    return 0;
}


// Update output of sysctl for key values hw.machine, hw.product and hw.target to match iOS output
// This spoofs the device type to apps allowing us to report as any iOS device
static int pt_sysctl(int *name, u_int types, void *buf, size_t *size, void *arg0, size_t arg1) {
    if (name[0] == CTL_HW && (name[1] == HW_MACHINE || name[0] == HW_PRODUCT)) {
        if (NULL == buf) {
            *size = strlen(DEVICE_MODEL) + 1;
        } else {
            if (*size > strlen(DEVICE_MODEL) + 1) {
                strcpy(buf, DEVICE_MODEL);
            } else {
                return ENOMEM;
            }
        }
        return 0;
    } else if (name[0] == CTL_HW && (name[1] == HW_TARGET)) {
        if (NULL == buf) {
            *size = strlen(OEM_ID) + 1;
        } else {
            if (*size > strlen(OEM_ID) + 1) {
                strcpy(buf, OEM_ID);
            } else {
                return ENOMEM;
            }
        }
        return 0;
    }

    pc_sysctl_fn real_sysctl = (pc_sysctl_fn)pc_bound_replacee(&_interpose_sysctl.replacee);
    return real_sysctl(name, types, buf, size, arg0, arg1);
}

static int pt_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    if ((strcmp(name, "hw.machine") == 0) || (strcmp(name, "hw.product") == 0) || (strcmp(name, "hw.model") == 0)) {
        if (oldp == NULL) {
            *oldlenp = strlen(DEVICE_MODEL) + 1;
            return 0;
        }
        else if (oldp != NULL) {
            if (*oldlenp < strlen(DEVICE_MODEL) + 1) {
                return ENOMEM;
            }
            strcpy((char *)oldp, DEVICE_MODEL);
            *oldlenp = strlen(DEVICE_MODEL) + 1;
            return 0;
        } else {
            pc_sysctlbyname_fn real_sysctlbyname = (pc_sysctlbyname_fn)pc_bound_replacee(&_interpose_sysctlbyname.replacee);
            int ret = real_sysctlbyname(name, oldp, oldlenp, newp, newlen);
            return ret;
        }
    } else if ((strcmp(name, "hw.target") == 0)) {
        if (oldp == NULL) {
            *oldlenp = strlen(OEM_ID) + 1;
            return 0;
        } else if (oldp != NULL) {
            if (*oldlenp < strlen(OEM_ID) + 1) {
                return ENOMEM;
            }
            strcpy((char *)oldp, OEM_ID);
            *oldlenp = strlen(OEM_ID) + 1;
            return 0;
        } else {
            pc_sysctlbyname_fn real_sysctlbyname = (pc_sysctlbyname_fn)pc_bound_replacee(&_interpose_sysctlbyname.replacee);
            int ret = real_sysctlbyname(name, oldp, oldlenp, newp, newlen);
            return ret;
        }
    } else {
        pc_sysctlbyname_fn real_sysctlbyname = (pc_sysctlbyname_fn)pc_bound_replacee(&_interpose_sysctlbyname.replacee);
        return real_sysctlbyname(name, oldp, oldlenp, newp, newlen);
    }
}

// Interpose the functions create the wrapper
DYLD_INTERPOSE(pt_dyld_get_active_platform, dyld_get_active_platform)

// Interpose Apple Keychain functions (SecItemCopyMatching, SecItemAdd, SecItemUpdate, SecItemDelete)
// This allows us to intercept keychain requests and return our own data

// Use the implementations from PlayKeychain
static OSStatus pt_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result);
static OSStatus pt_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result);
static OSStatus pt_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate);
static OSStatus pt_SecItemDelete(CFDictionaryRef query);
static SecKeyRef pt_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error);
static OSStatus pt_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey);

typedef OSStatus (*pc_sec_copy_fn)(CFDictionaryRef, CFTypeRef *);
typedef OSStatus (*pc_sec_add_fn)(CFDictionaryRef, CFTypeRef *);
typedef OSStatus (*pc_sec_update_fn)(CFDictionaryRef, CFDictionaryRef);
typedef OSStatus (*pc_sec_delete_fn)(CFDictionaryRef);
typedef SecKeyRef (*pc_sec_rand_key_fn)(CFDictionaryRef, CFErrorRef *);
typedef OSStatus (*pc_sec_gen_pair_fn)(CFDictionaryRef, SecKeyRef *, SecKeyRef *);

__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_SecItemCopyMatching
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_SecItemCopyMatching,
        (const void *)(unsigned long)&SecItemCopyMatching,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_SecItemAdd
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_SecItemAdd,
        (const void *)(unsigned long)&SecItemAdd,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_SecItemUpdate
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_SecItemUpdate,
        (const void *)(unsigned long)&SecItemUpdate,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_SecItemDelete
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_SecItemDelete,
        (const void *)(unsigned long)&SecItemDelete,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_SecKeyCreateRandomKey
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_SecKeyCreateRandomKey,
        (const void *)(unsigned long)&SecKeyCreateRandomKey,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_SecKeyGeneratePair
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_SecKeyGeneratePair,
        (const void *)(unsigned long)&SecKeyGeneratePair,
};

static OSStatus pt_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    OSStatus retval;
    if (PlaySandboxIsActive() || [[PlaySettings shared] playChain]) {
        retval = [PlayKeychain copyMatching:(__bridge NSDictionary * _Nonnull)(query) result:result];
    } else {
        pc_sec_copy_fn real_fn = (pc_sec_copy_fn)pc_bound_replacee(&_interpose_SecItemCopyMatching.replacee);
        retval = real_fn(query, result);
    }
    if (result != NULL) {
        if ([[PlaySettings shared] playChainDebugging]) {
            [PlayKeychain debugLogger:[NSString stringWithFormat:@"SecItemCopyMatching: %@", query]];
            [PlayKeychain debugLogger:[NSString stringWithFormat:@"SecItemCopyMatching result: %@", *result]];
        }
    }
    return retval;
}

static OSStatus pt_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    OSStatus retval;
    if (PlaySandboxIsActive() || [[PlaySettings shared] playChain]) {
        retval = [PlayKeychain add:(__bridge NSDictionary * _Nonnull)(attributes) result:result];
    } else {
        pc_sec_add_fn real_fn = (pc_sec_add_fn)pc_bound_replacee(&_interpose_SecItemAdd.replacee);
        retval = real_fn(attributes, result);
    }
    if (result != NULL) {
        if ([[PlaySettings shared] playChainDebugging]) {
            [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecItemAdd: %@", attributes]];
            [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecItemAdd result: %@", *result]];
        }
    }
    return retval;
}

static OSStatus pt_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    OSStatus retval;
    if (PlaySandboxIsActive() || [[PlaySettings shared] playChain]) {
        retval = [PlayKeychain update:(__bridge NSDictionary * _Nonnull)(query) attributesToUpdate:(__bridge NSDictionary * _Nonnull)(attributesToUpdate)];
    } else {
        pc_sec_update_fn real_fn = (pc_sec_update_fn)pc_bound_replacee(&_interpose_SecItemUpdate.replacee);
        retval = real_fn(query, attributesToUpdate);
    }
    if (attributesToUpdate != NULL) {
        if ([[PlaySettings shared] playChainDebugging]) {
            [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecItemUpdate: %@", query]];
            [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecItemUpdate attributesToUpdate: %@", attributesToUpdate]];
        }
    }
    return retval;
}

static OSStatus pt_SecItemDelete(CFDictionaryRef query) {
    OSStatus retval;
    if (PlaySandboxIsActive() || [[PlaySettings shared] playChain]) {
        retval = [PlayKeychain delete:(__bridge NSDictionary * _Nonnull)(query)];
    } else {
        pc_sec_delete_fn real_fn = (pc_sec_delete_fn)pc_bound_replacee(&_interpose_SecItemDelete.replacee);
        retval = real_fn(query);
    }
    if ([[PlaySettings shared] playChainDebugging]) {
        [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecItemDelete: %@", query]];
    }
    return retval;
}

static SecKeyRef pt_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    SecKeyRef result;
    if (PlaySandboxIsActive() || [[PlaySettings shared] playChain]) {
        result = [PlayKeychain keyCreateRandomKey:(__bridge NSDictionary * _Nonnull)(parameters) error:error];
    } else {
        pc_sec_rand_key_fn real_fn = (pc_sec_rand_key_fn)pc_bound_replacee(&_interpose_SecKeyCreateRandomKey.replacee);
        result = real_fn(parameters, error);
    }

    if ([[PlaySettings shared] playChainDebugging]) {
        [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecKeyCreateRandomKey: %@", parameters]];
        [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecKeyCreateRandomKey result: %@", result]];
    }

    return result;
}

// Deprecated, but some apps might still use it.
static OSStatus pt_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    OSStatus retval;
    if (PlaySandboxIsActive() || [[PlaySettings shared] playChain]) {
        retval = [PlayKeychain keyGeneratePair:(__bridge NSDictionary * _Nonnull)(parameters) publicKey:(void *)publicKey privateKey:(void *)privateKey];
    } else {
        pc_sec_gen_pair_fn real_fn = (pc_sec_gen_pair_fn)pc_bound_replacee(&_interpose_SecKeyGeneratePair.replacee);
        retval = real_fn(parameters, publicKey, privateKey);
    }

    if ([[PlaySettings shared] playChainDebugging]) {
        [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecKeyGeneratePair: %@", parameters]];
        [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecKeyGeneratePair public key result: %@", publicKey != NULL ? *publicKey : nil]];
        [PlayKeychain debugLogger: [NSString stringWithFormat:@"SecKeyGeneratePair private key result: %@", privateKey != NULL ? *privateKey : nil]];
    }

    return retval;
}

static uint8_t ue_status = 0;

static char const* ue_fix_filename(char const* filename) {
    if (filename == NULL || ue_status != 2) {
        return filename;
    }

    static char UE_PATTERN[1024] = "//Users/";
    static dispatch_once_t ue_pattern_once;
    dispatch_once(&ue_pattern_once, ^{
        getlogin_r(UE_PATTERN + 8, sizeof(UE_PATTERN) - 8);
    });

    char const* p = filename;
    char const* last_p = p;
    while ((p = strstr(p, UE_PATTERN))) {
        last_p = ++p;
    }
    return last_p;
}

static int pt_open(char const* restrict filename, int oflag, ...);
static int pt_stat(char const* restrict path, struct stat* restrict buf);
static int pt_access(char const* path, int mode);
static int pt_rename(char const* restrict old_name, char const* restrict new_name);
static int pt_unlink(char const* path);

typedef int (*pc_open_creat_fn)(char const*, int, ...);
typedef int (*pc_stat_fn)(char const*, struct stat*);
typedef int (*pc_access_fn)(char const*, int);
typedef int (*pc_rename_fn)(char const*, char const*);
typedef int (*pc_unlink_fn)(char const*);

__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_open
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_open,
        (const void *)(unsigned long)&open,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_stat
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_stat,
        (const void *)(unsigned long)&stat,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_access
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_access,
        (const void *)(unsigned long)&access,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_rename
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_rename,
        (const void *)(unsigned long)&rename,
};
__attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_unlink
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)(unsigned long)&pt_unlink,
        (const void *)(unsigned long)&unlink,
};

static int pt_open(char const* restrict filename, int oflag, ... ) {
    filename = ue_fix_filename(filename);

    pc_open_creat_fn real_open = (pc_open_creat_fn)pc_bound_replacee(&_interpose_open.replacee);
    if ((oflag & O_CREAT) != 0) {
        int mod;
        va_list ap;
        va_start(ap, oflag);
        mod = va_arg(ap, int);
        va_end(ap);

        return real_open(filename, oflag, mod);
    }

    return real_open(filename, oflag);
}

static int pt_stat(char const* restrict path, struct stat* restrict buf) {
    pc_stat_fn real_stat = (pc_stat_fn)pc_bound_replacee(&_interpose_stat.replacee);
    return real_stat(ue_fix_filename(path), buf);
}

static int pt_access(char const* path, int mode) {
    pc_access_fn real_access = (pc_access_fn)pc_bound_replacee(&_interpose_access.replacee);
    return real_access(ue_fix_filename(path), mode);
}

static int pt_rename(char const* restrict old_name, char const* restrict new_name) {
    pc_rename_fn real_rename = (pc_rename_fn)pc_bound_replacee(&_interpose_rename.replacee);
    return real_rename(ue_fix_filename(old_name), ue_fix_filename(new_name));
}

static int pt_unlink(char const* path) {
    pc_unlink_fn real_unlink = (pc_unlink_fn)pc_bound_replacee(&_interpose_unlink.replacee);
    return real_unlink(ue_fix_filename(path));
}

static NSMutableDictionary *thread_sleep_counters = nil;
static NSMutableDictionary *last_sleep_attempts = nil;
static dispatch_once_t thread_sleep_once;
static NSLock *thread_sleep_lock = nil;

static int pt_usleep(useconds_t time) {
    dispatch_once(&thread_sleep_once, ^{
        thread_sleep_counters = [NSMutableDictionary dictionary];
        last_sleep_attempts = [NSMutableDictionary dictionary];
        thread_sleep_lock = [[NSLock alloc] init];
        [thread_sleep_lock lock];
    });
    
    if ([[PlaySettings shared] blockSleepSpamming]) {
        int thread_id = pthread_mach_thread_np(pthread_self());
        NSNumber *threadKey = @(thread_id);
        
        int thread_sleep_counter = [thread_sleep_counters[threadKey] intValue];
        int last_sleep_attempt = [last_sleep_attempts[threadKey] intValue];
        
        if (time == 100000) {
            int timestamp = (int)[[NSDate date] timeIntervalSince1970];
            // If it sleeps too fast, increase counter
            if (timestamp - last_sleep_attempt < 2) {
                thread_sleep_counter++;
            } else {
                thread_sleep_counter = 1;
            }
            last_sleep_attempt = timestamp;
            thread_sleep_counters[threadKey] = @(thread_sleep_counter);
            last_sleep_attempts[threadKey] = @(last_sleep_attempt);
            
        }
        
        if (thread_sleep_counter > 100) {
            // Stop this thread from spamming usleep calls
            NSLog(@"[PC] Thread %i exceeded usleep limit. Seem sus, stopping this "
                  @"thread FOREVER",
                  thread_id);
            
            [thread_sleep_lock lock];
            [thread_sleep_lock unlock];
            
            return 0;
        }
    }
    
    return usleep(time);
}


DYLD_INTERPOSE(pt_usleep, usleep)

@implementation PlayLoader

static void __attribute__((constructor)) initialize(void) {
    PlaySandboxBootstrap();
    [MetalGPUTRaceCapture prepareEnvironmentBeforeMetalInit];
    [PlayCover launch];
    
    if (ue_status == 0) {
        if (PlayInfo.isUnrealEngine) {
            ue_status = 2;
        }
    }
    
    if (ue_status == 2) {
        [PlayKeychain debugLogger: [NSString stringWithFormat:@"UnrealEngine Hooked"]];
    }

    if ([[PlaySettings shared] blockSleepSpamming]) {
        // Add an observer so we can unlock threads on app termination
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillTerminateNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            [thread_sleep_lock unlock];
        }];
    }
}

@end
