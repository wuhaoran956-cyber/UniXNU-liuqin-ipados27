// SPDX-License-Identifier: BSD-2-Clause-Patent
// LiuqinAudioSession.dylib — injected into WebKit GPU / mediaplaybackd / MobileSafari.
// 1) Downgrades LongFormAudio/LongFormVideo routeSharingPolicy (1, 3) to Default (0)
//    so media routes through ShengAudio.driver.
// 2) Clamps AVAudioSession preferredIOBufferDuration to <= 1024/48000 s (21.33 ms) so
//    WebKit's 4096-frame (85.33 ms) request does not exceed XNU's 50 ms RT quantum on
//    the 19.2 MHz board timer (which caused AQMEIO 3.0s timeout & AudioQueue -66681).
#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <pthread.h>

static pthread_mutex_t gLiuqinHookMu = PTHREAD_MUTEX_INITIALIZER;
static int gLiuqinHookDone = 0;
static char kLiuqinReqPolicyKey;
static char kLiuqinReqModeKey;

static const double kLiuqinMaxBufDur = 1024.0 / 48000.0; // 0.0213333... s (1024 frames @ 48 kHz)

typedef BOOL (*SetCatIMP)(id, SEL, NSString *, NSString *, NSUInteger, NSUInteger, NSError * __autoreleasing *);
typedef NSUInteger (*GetPolicyIMP)(id, SEL);
typedef NSString * (*GetModeIMP)(id, SEL);
typedef BOOL (*SetActOptIMP)(id, SEL, BOOL, NSUInteger, NSError * __autoreleasing *);
typedef BOOL (*SetActIMP)(id, SEL, BOOL, NSError * __autoreleasing *);
typedef BOOL (*SetBufDurIMP)(id, SEL, double, NSError * __autoreleasing *);
typedef double (*GetBufDurIMP)(id, SEL);

static void liuqinClampBufDurIfNeeded(id session, GetBufDurIMP getIMP, SetBufDurIMP setIMP, SEL selGet, SEL selSet) {
    if (!setIMP) return;
    double cur = getIMP ? getIMP(session, selGet) : 0.0;
    if (cur <= 0.0 || cur > kLiuqinMaxBufDur + 0.0001) {
        NSError * __autoreleasing ignoreErr = nil;
        os_log_error(OS_LOG_DEFAULT, "LiuqinAudioSession: force-clamp preferredIOBufferDuration %.6f -> %.6f", cur, kLiuqinMaxBufDur);
        (void)setIMP(session, selSet, kLiuqinMaxBufDur, &ignoreErr);
    }
}

static void liuqinTryInstallHook(void) {
    pthread_mutex_lock(&gLiuqinHookMu);
    if (gLiuqinHookDone) {
        pthread_mutex_unlock(&gLiuqinHookMu);
        return;
    }
    Class cls = objc_getClass("AVAudioSession");
    if (!cls) {
        pthread_mutex_unlock(&gLiuqinHookMu);
        return;
    }

    SEL selSet = @selector(setCategory:mode:routeSharingPolicy:options:error:);
    SEL selGet = @selector(routeSharingPolicy);
    SEL selMode = @selector(mode);
    SEL selActOpt = @selector(setActive:withOptions:error:);
    SEL selAct = @selector(setActive:error:);
    SEL selSetBufDur = @selector(setPreferredIOBufferDuration:error:);
    SEL selGetBufDur = @selector(preferredIOBufferDuration);

    Method mSet = class_getInstanceMethod(cls, selSet);
    Method mGet = class_getInstanceMethod(cls, selGet);
    Method mMode = class_getInstanceMethod(cls, selMode);
    Method mActOpt = class_getInstanceMethod(cls, selActOpt);
    Method mAct = class_getInstanceMethod(cls, selAct);
    Method mSetBufDur = class_getInstanceMethod(cls, selSetBufDur);
    Method mGetBufDur = class_getInstanceMethod(cls, selGetBufDur);

    static SetCatIMP origSet = NULL;
    static GetPolicyIMP origGet = NULL;
    static GetModeIMP origMode = NULL;
    static SetActOptIMP origActOpt = NULL;
    static SetActIMP origAct = NULL;
    static SetBufDurIMP origSetBufDur = NULL;
    static GetBufDurIMP origGetBufDur = NULL;

    if (mGetBufDur) {
        origGetBufDur = (GetBufDurIMP)method_getImplementation(mGetBufDur);
    }
    if (mSetBufDur) {
        origSetBufDur = (SetBufDurIMP)method_getImplementation(mSetBufDur);
        IMP newSetBufDur = imp_implementationWithBlock(^BOOL(id self, double duration, NSError * __autoreleasing *outErr) {
            if (duration > kLiuqinMaxBufDur + 0.0001) {
                os_log_error(OS_LOG_DEFAULT, "LiuqinAudioSession: clamp preferredIOBufferDuration %.6f -> %.6f", duration, kLiuqinMaxBufDur);
                duration = kLiuqinMaxBufDur;
            }
            return origSetBufDur(self, selSetBufDur, duration, outErr);
        });
        method_setImplementation(mSetBufDur, newSetBufDur);
    }

    if (mSet) {
        origSet = (SetCatIMP)method_getImplementation(mSet);
        IMP newSet = imp_implementationWithBlock(^BOOL(id self, NSString *cat, NSString *mode, NSUInteger policy, NSUInteger opts, NSError * __autoreleasing *outErr) {
            objc_setAssociatedObject(self, &kLiuqinReqPolicyKey, @(policy), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (mode) {
                objc_setAssociatedObject(self, &kLiuqinReqModeKey, mode, OBJC_ASSOCIATION_COPY_NONATOMIC);
            }
            NSUInteger effPolicy = (policy == 1 || policy == 3) ? 0 : policy;
            NSString *effMode = mode;
            if (effPolicy != policy && mode && [mode isEqualToString:@"AVAudioSessionModeMoviePlayback"]) {
                effMode = @"AVAudioSessionModeDefault";
            }
            BOOL ok = origSet(self, selSet, cat, effMode, effPolicy, opts, outErr);
            if (ok) {
                liuqinClampBufDurIfNeeded(self, origGetBufDur, origSetBufDur, selGetBufDur, selSetBufDur);
            }
            return ok;
        });
        method_setImplementation(mSet, newSet);
    }

    if (mGet) {
        origGet = (GetPolicyIMP)method_getImplementation(mGet);
        IMP newGet = imp_implementationWithBlock(^NSUInteger(id self) {
            NSNumber *saved = objc_getAssociatedObject(self, &kLiuqinReqPolicyKey);
            if (saved) return [saved unsignedIntegerValue];
            return origGet(self, selGet);
        });
        method_setImplementation(mGet, newGet);
    }

    if (mMode) {
        origMode = (GetModeIMP)method_getImplementation(mMode);
        IMP newMode = imp_implementationWithBlock(^NSString *(id self) {
            NSString *saved = objc_getAssociatedObject(self, &kLiuqinReqModeKey);
            if (saved) return saved;
            return origMode(self, selMode);
        });
        method_setImplementation(mMode, newMode);
    }

    if (mActOpt) {
        origActOpt = (SetActOptIMP)method_getImplementation(mActOpt);
        IMP newActOpt = imp_implementationWithBlock(^BOOL(id self, BOOL active, NSUInteger opts, NSError * __autoreleasing *outErr) {
            if (active) {
                liuqinClampBufDurIfNeeded(self, origGetBufDur, origSetBufDur, selGetBufDur, selSetBufDur);
            }
            return origActOpt(self, selActOpt, active, opts, outErr);
        });
        method_setImplementation(mActOpt, newActOpt);
    }

    if (mAct) {
        origAct = (SetActIMP)method_getImplementation(mAct);
        IMP newAct = imp_implementationWithBlock(^BOOL(id self, BOOL active, NSError * __autoreleasing *outErr) {
            if (active) {
                liuqinClampBufDurIfNeeded(self, origGetBufDur, origSetBufDur, selGetBufDur, selSetBufDur);
            }
            return origAct(self, selAct, active, outErr);
        });
        method_setImplementation(mAct, newAct);
    }

    gLiuqinHookDone = 1;
    os_log_error(OS_LOG_DEFAULT, "LiuqinAudioSession: hooks installed (policy + bufDur<=%.6f)", kLiuqinMaxBufDur);
    pthread_mutex_unlock(&gLiuqinHookMu);
}

static void liuqinOnImageAdded(const struct mach_header *mh, intptr_t slide) {
    (void)mh;
    (void)slide;
    if (!gLiuqinHookDone) liuqinTryInstallHook();
}

__attribute__((constructor))
static void liuqinAudioSessionInit(void) {
    liuqinTryInstallHook();
    if (!gLiuqinHookDone) {
        _dyld_register_func_for_add_image(liuqinOnImageAdded);
    }
}
