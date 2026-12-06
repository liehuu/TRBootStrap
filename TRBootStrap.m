// TRBootStrap.m
//
// Boot-time launcher for TrollRecorder's background service on rootHide.
//
// Why this exists:
//   The daemon (wiki.qaq.trservices) is registered in the *user* launchd
//   domain, so nothing loads it at boot. `launchctl bootstrap system` is
//   rejected ("Operation not permitted") under rootHide, so moving the job
//   into the system domain is not possible.
//   The original deb ships liblaunchpadstub.dylib which does exactly this job,
//   but it is never deployed: no filter plist exists in DynamicLibraries/.
//   It also cannot be reused directly (it links CocoaLumberjack and resolves
//   @loader_path/.jbroot/... which point at the appex, not at SpringBoard).
//
// What this does:
//   Injects into SpringBoard, watches the lock state, and after the device is
//   unlocked once per boot, asks SpringBoardServices to launch the app in the
//   background. The app then bootstraps its own daemon as usual.
//
// Safety rules (a crash here means a crashed SpringBoard):
//   - every entry point is wrapped in @try/@catch
//   - if any dependency is missing we simply return; never abort/assert
//   - never spawn processes, never touch the filesystem outside a read
//   - at most ONE launch attempt per boot, enforced by kern.boottime

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <notify.h>
#import <sys/sysctl.h>
#import <time.h>
#import <os/log.h>
#import <stdint.h>

// SpringBoardServices, loaded weakly so a missing symbol cannot kill us.
//
// Signature verified by disassembling the original liblaunchpadstub.dylib
// (call site 0x49ec):
//     x0 = CFStringRef  bundleID  ("wiki.qaq.trapp")
//     x1 = CFDictionaryRef options
//     w2 = Boolean      launchSuspended   (32-bit, NOT an NSError**)
//     returns int32     SBSApplicationLaunchingError, 0 == success
//   confirmed by "result: %d" / "failed: %d" format strings at 0x1cac8/0x1cae8
typedef int32_t (*SBSLaunchFn)(CFTypeRef bundleID, CFDictionaryRef options, Boolean suspended);
static SBSLaunchFn sSBSLaunch = NULL;

typedef const char *(*SBSErrorStringFn)(int32_t);
static SBSErrorStringFn sSBSLaunchErrorString = NULL;

// libroothide, resolved lazily
typedef char *(*JBRootPathFn)(void);
static JBRootPathFn sJBRootPath = NULL;

static NSString *const kBundleID        = @"wiki.qaq.trapp";
static NSString *const kNotifyLaunched  = @"wiki.qaq.trapp.daemon.launched";

#pragma mark - logging (no CocoaLumberjack dependency)

// File-scope statics instead of function-local ones: the latter emit the C++
// static-init guards (__cxa_guard_*) into an ObjC file, adding a libstdc++
// dependency for no benefit.
static os_log_t gLog = NULL;
static dispatch_once_t gLogOnce;

static void TRLog(NSString *fmt, ...) {
    // SpringBoard has no useful stderr; use os_log so Console.app can show it.
    dispatch_once(&gLogOnce, ^{
        gLog = os_log_create("wiki.qaq.trappboot", "bootstrap");
    });
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (gLog) os_log(gLog, "%{public}@", msg);
}

#pragma mark - dependency resolution

static void TRResolveSymbols(void) {
    if (!sSBSLaunch) {
        void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                         RTLD_LAZY);
        if (h) {
            sSBSLaunch = (SBSLaunchFn)dlsym(h, "SBSLaunchApplicationWithIdentifierAndLaunchOptions");
            sSBSLaunchErrorString = (SBSErrorStringFn)dlsym(h, "SBSApplicationLaunchingErrorString");
        }
    }
    if (!sJBRootPath) {
        void *h = dlopen("libroothide.dylib", RTLD_LAZY);
        if (!h) h = dlopen("/usr/lib/libroothide.dylib", RTLD_LAZY);
        if (h) sJBRootPath = (JBRootPathFn)dlsym(h, "libroot_jbrootpath");
    }
}

static NSString *gJBRoot = nil;
static dispatch_once_t gJBRootOnce;

/// Current jbroot prefix, or "" when unknown.
///
/// Priority: libroothide's live answer, then a filesystem scan. Never a
/// hard-coded path -- the .jbroot-XXXX suffix changes between bootstraps.
static NSString *TRCurrentJBRoot(void) {
    dispatch_once(&gJBRootOnce, ^{
        TRResolveSymbols();
        if (sJBRootPath) {
            @try {
                char *p = sJBRootPath();
                if (p && *p) gJBRoot = [NSString stringWithUTF8String:p];
            } @catch (__unused NSException *e) {}
        }
        if (!gJBRoot.length) {
            // Fallback: look for the directory that actually holds the app.
            NSArray<NSString *> *roots = @[
                @"/var/containers/Bundle/Application",
                @"/rootfs/private/var/mobile/Containers/Shared/AppGroup",
            ];
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSString *root in roots) {
                NSArray<NSString *> *kids = [fm contentsOfDirectoryAtPath:root error:NULL];
                for (NSString *kid in kids) {
                    if (![kid hasPrefix:@".jbroot-"]) continue;
                    NSString *cand = [root stringByAppendingPathComponent:kid];
                    NSString *app = [cand stringByAppendingPathComponent:
                                     @"Applications/TRApp.app"];
                    if ([fm fileExistsAtPath:app]) { gJBRoot = cand; break; }
                }
                if (gJBRoot.length) break;
            }
        }
    });
    return gJBRoot ?: @"";
}

/// The daemon plist for the *current* jbroot, or nil.
static NSString *TRDaemonPlistPath(void) {
    NSString *jb = TRCurrentJBRoot();
    if (!jb.length) return nil;
    NSString *p = [jb stringByAppendingPathComponent:
                   @"Library/LaunchDaemons/wiki.qaq.trservices.plist"];
    return [[NSFileManager defaultManager] fileExistsAtPath:p] ? p : nil;
}

#pragma mark - prefs

static BOOL TRPrefBool(NSString *key, BOOL dflt) {
    // Read straight from the file: SpringBoard's cfprefsd may hold a stale
    // copy and -boolForKey: would silently return the default.
    NSString *jb = TRCurrentJBRoot();
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (jb.length) {
        [candidates addObject:[jb stringByAppendingPathComponent:
                          @"var/mobile/Library/Preferences/wiki.qaq.trapp.plist"]];
    }
    [candidates addObject:@"/var/mobile/Library/Preferences/wiki.qaq.trapp.plist"];

    for (NSString *path in candidates) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!d) continue;
        id v = d[key];
        if (v) return [v boolValue];
    }
    return dflt;
}

#pragma mark - one-shot per boot

static BOOL TRAlreadyLaunchedThisBoot(void) {
    // Reuse the marker the original stub wrote, so we do not fight with it.
    NSString *marker = @"/var/mobile/Library/Preferences/.wiki.qaq.trapp.launchpad.launched";
    NSDictionary *attrs = [[NSFileManager defaultManager]
                           attributesOfItemAtPath:marker error:NULL];
    double previous = attrs ? [[attrs fileModificationDate] timeIntervalSince1970] : 0;

    struct timeval bt = {0};
    size_t len = sizeof(bt);
    int mib[2] = {CTL_KERN, KERN_BOOTTIME};
    double boot = 0;
    if (sysctl(mib, 2, &bt, &len, NULL, 0) == 0) {
        boot = bt.tv_sec + bt.tv_usec / 1e6;
    }

    // If kern.boottime is unreadable we cannot tell boots apart. Fail safe:
    // refuse to launch rather than risk launching on every unlock.
    if (boot <= 0) {
        TRLog(@"boottime unreadable; skip launch to avoid a loop");
        return YES;
    }

    // A marker newer than the current boot means we already ran this boot.
    if (previous > boot) {
        TRLog(@"already launched this boot (marker %.0f > boot %.0f)", previous, boot);
        return YES;
    }
    return NO;
}

static void TRMarkLaunched(void) {
    NSString *marker = @"/var/mobile/Library/Preferences/.wiki.qaq.trapp.launchpad.launched";
    NSFileManager *fm = [NSFileManager defaultManager];
    // createFileAtPath: does NOT refresh mtime on an existing file, which would
    // leave a stale timestamp and make the next boot think it already ran.
    [fm removeItemAtPath:marker error:NULL];
    [fm createFileAtPath:marker contents:[NSData data] attributes:nil];
    // Belt and braces: force the mtime to "now" even if creation was a no-op.
    [fm setAttributes:@{NSFileModificationDate: [NSDate date]}
         ofItemAtPath:marker error:NULL];
}

#pragma mark - the launch itself

static void TRLaunchAppOnce(const char *reason) {
    @try {
        TRResolveSymbols();

        if (!TRPrefBool(@"IsServiceEnabled", YES)) {
            TRLog(@"[%s] service disabled, skip", reason);
            return;
        }
        if (!TRPrefBool(@"LaunchServiceWhenDeviceBoots", NO)) {
            TRLog(@"[%s] LaunchServiceWhenDeviceBoots off, skip", reason);
            return;
        }
        if (TRAlreadyLaunchedThisBoot()) return;

        if (!sSBSLaunch) {
            TRLog(@"[%s] SBSLaunchApplicationWithIdentifierAndLaunchOptions unavailable", reason);
            return;
        }
        if (!TRDaemonPlistPath()) {
            TRLog(@"[%s] daemon plist not found under current jbroot", reason);
            return;
        }

        TRLog(@"[%s] launching %@ in background", reason, kBundleID);

        // "launchSuspended" == false means: bring it up in the background
        // without taking over the screen.
        int32_t rc = sSBSLaunch((__bridge CFTypeRef)kBundleID, NULL, false);
        if (rc == 0) {
            TRLog(@"[%s] launch ok", reason);
            TRMarkLaunched();
        } else {
            TRLog(@"[%s] launch failed rc=%d (%s)", reason, rc,
                  sSBSLaunchErrorString ? sSBSLaunchErrorString(rc) : "?");
        }
    } @catch (NSException *e) {
        TRLog(@"[%s] exception: %@", reason, e);
    }
}

#pragma mark - lock state

static void TRLockStateChanged(void) {
    @try {
        void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                         RTLD_LAZY);
        if (!h) return;

        // Signature verified against TRCallMonitor's call site 0x1000d4854:
        //     x1 = &outLocked  (uint8_t*)   x2 = &outFully  (uint16_t*)
        // both are out-parameters; there is no return value.
        typedef void (*LockStatusFn)(uint8_t *locked, uint16_t *fully);
        LockStatusFn status = (LockStatusFn)dlsym(h, "SBGetScreenLockStatus");
        if (!status) return;

        uint8_t isLocked = 1;   // fail closed: assume locked
        uint16_t fully = 0;
        @try { status(&isLocked, &fully); }
        @catch (__unused NSException *e) { return; }

        if (isLocked & 1) {
            TRLog(@"lock state changed: locked, waiting for unlock");
            return;
        }
        TRLog(@"lock state changed: unlocked");
        TRLaunchAppOnce("unlock");
    } @catch (NSException *e) {
        TRLog(@"TRLockStateChanged exception: %@", e);
    }
}

static void TRDarwinNotify(CFNotificationCenterRef center, void *observer,
                           CFStringRef name, const void *object,
                           CFDictionaryRef info) {
    @try {
        NSString *n = (__bridge NSString *)name;
        if ([n containsString:@"lockstate"]) {
            TRLockStateChanged();
        } else if ([n isEqualToString:kNotifyLaunched]) {
            TRLog(@"daemon announced it is up");
        }
    } @catch (NSException *e) {
        TRLog(@"notify handler exception: %@", e);
    }
}

#pragma mark - constructor

__attribute__((constructor))
static void TRBootStrapInit(void) {
    @try {
        TRLog(@"loaded into pid %d, jbroot=%@", getpid(), TRCurrentJBRoot());

        CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
        CFNotificationCenterAddObserver(darwin, NULL, TRDarwinNotify,
                                        CFSTR("com.apple.springboard.lockstate"),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(darwin, NULL, TRDarwinNotify,
                                        (__bridge CFStringRef)kNotifyLaunched,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        // If we are loaded after the device is already unlocked (e.g. a
        // respring), the lockstate notification never fires. Try once now;
        // the once-per-boot marker keeps this from looping.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            TRLaunchAppOnce("initial");
        });
    } @catch (NSException *e) {
        TRLog(@"init exception: %@", e);
    }
}
