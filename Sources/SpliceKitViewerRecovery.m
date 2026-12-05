// FCP 11.1 can finish initializing FFDestVideoDisplay with a NULL CVDisplayLink
// (notably when launched with no active display). Its start method then marks
// the link running even though CVDisplayLinkStart failed. Screen changes only
// restart that NULL link, so audio advances while the viewer remains frozen.
// Repair only this verified state; FCP still owns drawing, locking and cleanup.
#import "SpliceKit.h"
#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>
#import <dlfcn.h>
#include <stdatomic.h>
#include <stddef.h>

typedef struct {
    CVDisplayLinkRef link;
    bool initialized;
    atomic_bool pendingStop;
    void *sync;
    bool running;
} SKViewerLinkPrefix;
_Static_assert(offsetof(SKViewerLinkPrefix, sync) == 16, "Unsupported display-link ABI");
_Static_assert(offsetof(SKViewerLinkPrefix, running) == 24, "Unsupported display-link ABI");
typedef struct { CVTimeStamp now, output; } SKViewerDrawTimes;
typedef void (*SKViewerLock)(void *);
static SKViewerLock sViewerLock, sViewerUnlock;
static IMP sViewerOriginalStart;
static char sViewerNeedsStart;
static BOOL sViewerScanPending;
static BOOL sViewerRepairing;

static const char *kViewerLinkPrefixEncoding =
    "{FFDestDisplayLinkInfo=\"_link\"^{__CVDisplayLink}\"_initialized\"B"
    "\"_queuedStopIsPending\"{atomic<bool>=\"__a_\"{__cxx_atomic_impl<bool, std::__cxx_atomic_base_impl<bool>>=\"__a_value\"AB}}"
    "\"_displayLinkSync\"^{FFSynchronizable}\"_displayLinkIsRunning\"B\"_sleepIntervalStartTime\"";
static const char *kViewerDrawArgument =
    "r^{FFDestDrawTimeStamps={?=IiqQdq{CVSMPTETime=ssIIIssss}QQ}{?=IiqQdq{CVSMPTETime=ssIIIssss}QQ}}";

static BOOL SKViewerMethodMatches(Class cls, SEL sel, const char *result,
                                  unsigned count, const char *arg2, const char *arg3) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || method_getNumberOfArguments(m) != count) return NO;
    char type[512];
    method_getReturnType(m, type, sizeof(type));
    if (strcmp(type, result)) return NO;
    if (arg2) { method_getArgumentType(m, 2, type, sizeof(type)); if (strcmp(type, arg2)) return NO; }
    if (arg3) { method_getArgumentType(m, 3, type, sizeof(type)); if (strcmp(type, arg3)) return NO; }
    return YES;
}

static SKViewerLinkPrefix *SKViewerLink(id dest) {
    Class cls = NSClassFromString(@"FFDestVideoDisplay");
    if (!dest || !cls) return NULL;
    Class actual = object_getClass(dest);
    // Cocoa wraps the live destination in a KVO subclass. Permit that standard
    // wrapper only when it adds no storage; reject other subclasses/layouts.
    if (actual != cls && !(class_getSuperclass(actual) == cls && [dest class] == cls &&
        !strcmp(class_getName(actual), "NSKVONotifying_FFDestVideoDisplay") &&
        class_getInstanceSize(actual) == class_getInstanceSize(cls))) return NULL;
    Ivar iv = class_getInstanceVariable(cls, "_displayLink");
    const char *type = iv ? ivar_getTypeEncoding(iv) : NULL;
    if (!type || strncmp(type, kViewerLinkPrefixEncoding, strlen(kViewerLinkPrefixEncoding))) return NULL;
    ptrdiff_t offset = ivar_getOffset(iv);
    if (offset < 0 || offset % _Alignof(SKViewerLinkPrefix) ||
        (size_t)offset + sizeof(SKViewerLinkPrefix) > class_getInstanceSize(cls)) return NULL;
    if (!SKViewerMethodMatches(actual, NSSelectorFromString(@"_displayTimerCallback:"), "i", 3, kViewerDrawArgument, NULL) ||
        !SKViewerMethodMatches(actual, @selector(stop), "v", 2, NULL, NULL) ||
        !SKViewerMethodMatches(actual, NSSelectorFromString(@"start:reason:"), "v", 4, "@", "@") ||
        !SKViewerMethodMatches(actual, NSSelectorFromString(@"setDisplay:"), "v", 3, "I", NULL)) return NULL;
    return (SKViewerLinkPrefix *)((char *)(__bridge void *)dest + offset);
}

static CVReturn SKViewerFrame(CVDisplayLinkRef link, const CVTimeStamp *now,
                            const CVTimeStamp *output, CVOptionFlags inFlags,
                            CVOptionFlags *outFlags, void *context) {
    @autoreleasepool {
        // Same ABI and autorelease lifetime as FCP's native displayTimerCallback.
        SKViewerDrawTimes times = {*now, *output};
        return ((int (*)(id, SEL, const SKViewerDrawTimes *))objc_msgSend)(
            (__bridge id)context, NSSelectorFromString(@"_displayTimerCallback:"), &times);
    }
}

// YES means a missing link remains eligible for a bounded retry. Existing native
// links, including normally stopped/idle links, are never replaced or restarted.
static BOOL SKViewerRecover(id dest, CGDirectDisplayID display) {
    if (![NSThread isMainThread]) return NO;
    SKViewerLinkPrefix *p = SKViewerLink(dest);
    if (!p || !p->initialized || !p->sync || !sViewerLock || !sViewerUnlock) return NO;
    BOOL retryStart = [objc_getAssociatedObject(dest, &sViewerNeedsStart) boolValue];
    if (p->link && !retryStart) return NO;
    if (!display || !CGDisplayIsActive(display)) return YES;
    if (atomic_load(&p->pendingStop)) return YES;

    if (!p->link) {
        CVDisplayLinkRef candidate = NULL;
        CVReturn result = CVDisplayLinkCreateWithActiveCGDisplays(&candidate);
        if (result == kCVReturnSuccess && candidate)
            result = CVDisplayLinkSetOutputCallback(candidate, SKViewerFrame, (__bridge void *)dest);
        if (result == kCVReturnSuccess && candidate)
            result = CVDisplayLinkSetCurrentCGDisplay(candidate, display);
        if (result != kCVReturnSuccess || !candidate) {
            if (candidate) CVDisplayLinkRelease(candidate);
            return YES; // No mutation if creation/configuration fails.
        }

        ((void (*)(id, SEL))objc_msgSend)(dest, @selector(stop));
        sViewerLock(p->sync);
        BOOL installed = !p->link && !p->running && !atomic_load(&p->pendingStop);
        if (installed) { p->link = candidate; candidate = NULL; }
        sViewerUnlock(p->sync);
        if (candidate) CVDisplayLinkRelease(candidate);
        if (!installed) return !p->link;
        // Ownership transfers to FCP; its existing cleanup releases this link
        // and stops callbacks before releasing the destination.
        objc_setAssociatedObject(dest, &sViewerNeedsStart, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    ((void (*)(id, SEL, unsigned))objc_msgSend)(dest, NSSelectorFromString(@"setDisplay:"), display);
    sViewerRepairing = YES;
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(dest, NSSelectorFromString(@"start:reason:"), nil,
                                             @"SpliceKit missing display-link recovery");
    } @finally { sViewerRepairing = NO; }
    if (!CVDisplayLinkIsRunning(p->link)) {
        // FCP ignores CVDisplayLinkStart's result. Clear its stale running flag
        // through its native stop method so a later wake/activation can retry.
        ((void (*)(id, SEL))objc_msgSend)(dest, @selector(stop));
        return YES;
    }
    objc_setAssociatedObject(dest, &sViewerNeedsStart, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SpliceKit_log(@"[ViewerRecovery] Restored missing display link on display %u", display);
    return NO;
}

static id SKViewerObject(id object, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    return [object respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(object, sel) : nil;
}

static BOOL SKViewerScan(void) {
    BOOL retry = NO;
    Class playerView = NSClassFromString(@"FFPlayerView");
    if (!playerView) return NO;
    for (NSWindow *window in NSApp.windows) {
        if (!window.visible || !window.contentView) continue;
        CGDirectDisplayID display = [window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:window.contentView];
        while (views.count) {
            NSView *view = views.lastObject;
            [views removeLastObject];
            [views addObjectsFromArray:view.subviews];
            if (![view isKindOfClass:playerView] || view.hiddenOrHasHiddenAncestor) continue;
            id dest = SKViewerObject(SKViewerObject(view, @"playerVideoModule"), @"destVideo");
            retry |= SKViewerRecover(dest, display);
        }
    }
    return retry;
}

static void SKViewerSchedule(unsigned attempts, double delay) {
    // All scheduling state belongs to the main queue, including calls originating
    // from a native render thread. Coalesce repeated native start notifications.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sViewerScanPending) return;
        sViewerScanPending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            BOOL retry = SKViewerScan();
            sViewerScanPending = NO;
            if (retry && attempts > 1) SKViewerSchedule(attempts - 1, 1.0);
        });
    });
}

static void SKViewerStart(id self, SEL cmd, id sender, id reason) {
    ((void (*)(id, SEL, id, id))sViewerOriginalStart)(self, cmd, sender, reason);
    if ([NSThread isMainThread]) {
        if (sViewerRepairing) return;
        SKViewerLinkPrefix *p = SKViewerLink(self);
        if (!p || (p->link && !objc_getAssociatedObject(self, &sViewerNeedsStart))) return;
    }
    SKViewerSchedule(5, 0);
}

void SpliceKit_installViewerRecovery(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"FFDestVideoDisplay");
        sViewerLock = (SKViewerLock)dlsym(RTLD_DEFAULT, "_ZN16FFSynchronizable4LockEv");
        sViewerUnlock = (SKViewerLock)dlsym(RTLD_DEFAULT, "_ZN16FFSynchronizable6UnlockEv");
        if (!sViewerLock || !sViewerUnlock ||
            !SKViewerMethodMatches(cls, NSSelectorFromString(@"start:reason:"), "v", 4, "@", "@")) {
            SpliceKit_log(@"[ViewerRecovery] Unsupported native API; leaving playback unchanged");
            return;
        }
        sViewerOriginalStart = SpliceKit_swizzleMethod(cls, NSSelectorFromString(@"start:reason:"), (IMP)SKViewerStart);
        if (!sViewerOriginalStart) return;
        void (^changed)(NSNotification *) = ^(NSNotification *note) { SKViewerSchedule(5, 0.25); };
        NSNotificationCenter *app = NSNotificationCenter.defaultCenter;
        for (NSString *name in @[NSApplicationDidBecomeActiveNotification, NSApplicationDidChangeScreenParametersNotification])
            [app addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:changed];
        NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
        for (NSString *name in @[NSWorkspaceDidWakeNotification, NSWorkspaceSessionDidBecomeActiveNotification])
            [workspace addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:changed];
        [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.screenIsUnlocked" object:nil
            queue:NSOperationQueue.mainQueue usingBlock:changed];
        SKViewerSchedule(5, 0);
        SpliceKit_log(@"[ViewerRecovery] Missing display-link recovery installed");
    });
}
