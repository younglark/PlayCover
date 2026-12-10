//
//  PlaySandbox.h
//  PlayTools
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// Initializes sandbox context, acquires .sandbox.lock, and installs IDFV / optional Bundle ID hooks.
/// Safe to call multiple times from +load or constructors (idempotent, thread-safe).
void PlaySandboxBootstrap(void);

BOOL PlaySandboxIsActive(void);
NSString * _Nullable PlaySandboxName(void);
NSString * _Nullable PlaySandboxRoot(void);
NSString *PlaySandboxOriginalBundleID(void);
NSString *PlaySandboxRuntimeBundleID(void);
NSString * _Nullable PlaySandboxLaunchID(void);
NSString * _Nullable PlaySandboxIDFVString(void);
BOOL PlaySandboxIsSpoofBundleIDEnabled(void);
NSString *PlaySandboxRealUserHome(void);

/// Installs an idempotent -[NSWindow setTitle:] hook to append [<sandboxName>] on host windows.
void PlaySandboxInstallWindowTitleHook(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
