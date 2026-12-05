// Compile the real recovery implementation against a simulated native owner
// and fault-injectable CoreVideo calls. No Final Cut process is needed.
#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/runtime.h>
#include <assert.h>
typedef struct { bool running; CVDisplayLinkOutputCallback callback; void *context; } FakeLink;
static int creates, releases, stops, starts, locks, draws, failure;
static bool active = true, held, raceLink, raceStop;
static CVReturn TestCreate(CVDisplayLinkRef *out) {
    creates++;
    if (failure == 1) return kCVReturnError;
    if (failure == 2) { *out = NULL; return kCVReturnSuccess; }
    *out = (CVDisplayLinkRef)calloc(1, sizeof(FakeLink));
    return kCVReturnSuccess;
}
static CVReturn TestCallback(CVDisplayLinkRef link, CVDisplayLinkOutputCallback cb, void *ctx) {
    if (failure == 3) return kCVReturnError;
    ((FakeLink *)link)->callback = cb; ((FakeLink *)link)->context = ctx;
    return kCVReturnSuccess;
}
static CVReturn TestDisplay(CVDisplayLinkRef link, CGDirectDisplayID display) {
    return failure == 4 ? kCVReturnError : kCVReturnSuccess;
}
static void TestRelease(CVDisplayLinkRef link) { releases++; free((void *)link); }
static Boolean TestRunning(CVDisplayLinkRef link) { return ((FakeLink *)link)->running; }
static uint32_t TestActive(CGDirectDisplayID display) { return active; }
#define CVDisplayLinkCreateWithActiveCGDisplays TestCreate
#define CVDisplayLinkSetOutputCallback TestCallback
#define CVDisplayLinkSetCurrentCGDisplay TestDisplay
#define CVDisplayLinkRelease TestRelease
#define CVDisplayLinkIsRunning TestRunning
#define CGDisplayIsActive TestActive
#include "../../Sources/SpliceKitViewerRecovery.m"

void SpliceKit_log(NSString *format, ...) {}
IMP SpliceKit_swizzleMethod(Class cls, SEL selector, IMP replacement) { return NULL; }
static void Lock(void *sync) { assert(!held); held = true; locks++; }
static void Unlock(void *sync) { assert(held); held = false; }
static void Stop(id self, SEL cmd) {
    stops++;
    SKViewerLinkPrefix *p = SKViewerLink(self);
    p->running = false;
    if (p->link) ((FakeLink *)p->link)->running = false;
    if (raceLink) { p->link = (CVDisplayLinkRef)calloc(1, sizeof(FakeLink)); raceLink = false; }
    if (raceStop) atomic_store(&p->pendingStop, true);
}
static void Start(id self, SEL cmd, id sender, id reason) {
    starts++;
    SKViewerLinkPrefix *p = SKViewerLink(self);
    assert(!held && p->link);
    p->running = true;
    ((FakeLink *)p->link)->running = failure != 5;
}
static void SetDisplay(id self, SEL cmd, unsigned display) { assert(display == 1); }
static int Draw(id self, SEL cmd, const SKViewerDrawTimes *times) {
    assert(times->now.videoTime == 123 && times->output.videoTime == 456);
    draws++;
    return 23;
}
static Class ObservedClass(id self, SEL cmd) { return NSClassFromString(@"FFDestVideoDisplay"); }

static id MakeDest(NSString *test) {
    Class cls = objc_allocateClassPair(NSObject.class, "FFDestVideoDisplay", 0);
    NSString *type = [NSString stringWithFormat:@"%s{atomic<double>=\"__a_\"{__cxx_atomic_impl<double, std::__cxx_atomic_base_impl<double>>=\"__a_value\"Ad}}}", kViewerLinkPrefixEncoding];
    if ([test isEqual:@"unknown_layout"]) type = [type stringByReplacingOccurrencesOfString:@"_displayLinkSync" withString:@"_unknownMember"];
    assert(class_addIvar(cls, "_displayLink", [test isEqual:@"truncated_layout"] ? 16 : 64, 3, type.UTF8String));
    assert(class_addMethod(cls, @selector(stop), (IMP)Stop, "v16@0:8"));
    assert(class_addMethod(cls, NSSelectorFromString(@"start:reason:"), (IMP)Start, "v32@0:8@16@24"));
    assert(class_addMethod(cls, NSSelectorFromString(@"setDisplay:"), (IMP)SetDisplay, "v20@0:8I16"));
    NSString *drawType = [NSString stringWithFormat:@"i24@0:8%s16", kViewerDrawArgument];
    if ([test isEqual:@"wrong_callback_abi"]) drawType = @"v24@0:8^v16";
    assert(class_addMethod(cls, NSSelectorFromString(@"_displayTimerCallback:"), (IMP)Draw, drawType.UTF8String));
    objc_registerClassPair(cls);
    Class allocationClass = cls;
    if ([test hasPrefix:@"kvo_"]) {
        allocationClass = objc_allocateClassPair(cls, "NSKVONotifying_FFDestVideoDisplay", 0);
        class_addMethod(allocationClass, @selector(class), (IMP)ObservedClass, "#16@0:8");
        if ([test isEqual:@"kvo_unknown_storage"]) class_addIvar(allocationClass, "unexpected", 8, 3, "q");
        objc_registerClassPair(allocationClass);
    }
    id dest = [[allocationClass alloc] init];
    SKViewerLinkPrefix *p = SKViewerLink(dest);
    if ([test isEqual:@"unknown_layout"] || [test isEqual:@"truncated_layout"] || [test isEqual:@"wrong_callback_abi"] || [test isEqual:@"kvo_unknown_storage"]) {
        assert(!p);
        return dest;
    }
    assert(p);
    p->initialized = true; p->running = true; p->sync = (void *)1;
    atomic_init(&p->pendingStop, false);
    sViewerLock = Lock; sViewerUnlock = Unlock;
    return dest;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *test = @(argv[1]);
        id dest = MakeDest(test);
        SKViewerLinkPrefix *p = SKViewerLink(dest);
        if (!p) {
            assert(!SKViewerRecover(dest, 1));
            assert(!creates && !stops && !starts);
            puts("passed"); return 0;
        } else if ([test isEqual:@"recover_and_repeat"] || [test isEqual:@"kvo_recovery"]) {
            assert(!SKViewerRecover(dest, 1));
            assert(p->link && p->running && TestRunning(p->link));
            assert(creates == 1 && stops == 1 && starts == 1 && locks == 1 && releases == 0);
            CVDisplayLinkRef original = p->link;
            for (int i = 0; i < 10; i++) assert(!SKViewerRecover(dest, 1));
            assert(p->link == original && creates == 1 && stops == 1 && starts == 1);
            FakeLink *f = (FakeLink *)p->link;
            CVTimeStamp now = {0}, output = {0}; now.videoTime = 123; output.videoTime = 456;
            assert(f->callback(p->link, &now, &output, 0, NULL, f->context) == 23 && draws == 1);
        } else if ([test hasPrefix:@"existing_"]) {
            p->link = (CVDisplayLinkRef)calloc(1, sizeof(FakeLink));
            p->running = [test isEqual:@"existing_running"];
            ((FakeLink *)p->link)->running = p->running;
            CVDisplayLinkRef original = p->link;
            assert(!SKViewerRecover(dest, 1));
            assert(p->link == original && !creates && !stops && !starts && !locks);
        } else if ([test hasPrefix:@"configure_failure_"]) {
            failure = [[test componentsSeparatedByString:@"_"].lastObject intValue];
            assert(SKViewerRecover(dest, 1));
            assert(!p->link && p->running && creates == 1 && !stops && !starts && !locks);
            assert(releases == (failure >= 3 ? 1 : 0));
        } else if ([test isEqual:@"start_failure_retry"]) {
            failure = 5;
            assert(SKViewerRecover(dest, 1));
            assert(p->link && !p->running && !TestRunning(p->link));
            CVDisplayLinkRef original = p->link;
            failure = 0;
            assert(!SKViewerRecover(dest, 1));
            assert(p->link == original && creates == 1 && starts == 2 && TestRunning(p->link));
            assert(!objc_getAssociatedObject(dest, &sViewerNeedsStart));
        } else if ([test isEqual:@"inactive_display"]) {
            active = false;
            assert(SKViewerRecover(dest, 1));
            assert(SKViewerRecover(dest, 0));
            assert(!creates && !stops && !starts && p->running);
        } else if ([test isEqual:@"pending_stop"]) {
            atomic_store(&p->pendingStop, true);
            assert(SKViewerRecover(dest, 1));
            assert(!creates && !stops && !starts);
        } else if ([test isEqual:@"competing_link"]) {
            raceLink = true;
            assert(!SKViewerRecover(dest, 1));
            assert(p->link && creates == 1 && releases == 1 && !starts);
        } else if ([test isEqual:@"stop_race"]) {
            raceStop = true;
            assert(SKViewerRecover(dest, 1));
            assert(!p->link && creates == 1 && releases == 1 && !starts);
        } else if ([test isEqual:@"uninitialized"]) {
            p->initialized = false;
            assert(!SKViewerRecover(dest, 1));
            assert(!creates && !stops);
        } else if ([test isEqual:@"missing_lock"]) {
            sViewerLock = NULL;
            assert(!SKViewerRecover(dest, 1));
            assert(!creates && !stops);
        } else if ([test isEqual:@"missing_sync"]) {
            p->sync = NULL;
            assert(!SKViewerRecover(dest, 1));
            assert(!creates && !stops);
        } else if ([test isEqual:@"unsupported_abi"]) {
            Class cls = object_getClass(dest);
            assert(!SKViewerRecover([NSObject new], 1));
            assert(!SKViewerMethodMatches(cls, @selector(stop), "i", 2, NULL, NULL));
            assert(!SKViewerMethodMatches(cls, NSSelectorFromString(@"setDisplay:"), "v", 3, "Q", NULL));
            Class sub = objc_allocateClassPair(cls, "UnknownViewerSubclass", 0); objc_registerClassPair(sub);
            assert(!SKViewerLink([[sub alloc] init]));
            assert(!creates && !stops);
        } else if ([test isEqual:@"off_main_thread"]) {
            dispatch_group_t group = dispatch_group_create();
            dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ assert(!SKViewerRecover(dest, 1)); });
            dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            assert(!creates && !stops && !starts);
        } else if ([test isEqual:@"repair_does_not_reschedule"]) {
            sViewerOriginalStart = (IMP)Start;
            class_replaceMethod(object_getClass(dest), NSSelectorFromString(@"start:reason:"), (IMP)SKViewerStart, "v32@0:8@16@24");
            failure = 5;
            assert(SKViewerRecover(dest, 1));
            // Drain queued work: a failed recovery must not restart its retry
            // budget through its own start hook (an infinite retry loop).
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:0.05];
            while ([until timeIntervalSinceNow] > 0) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:until];
            assert(!sViewerScanPending && creates == 1 && starts == 1);
        } else { assert(!"Unknown test"); }
        if (p->link) { TestRelease(p->link); p->link = NULL; }
        puts("passed");
    }
}
