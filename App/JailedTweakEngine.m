#import "JailedTweakEngine.h"

#import <JavaScriptCore/JavaScriptCore.h>
#import <dispatch/dispatch.h>
#import <math.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

#import "L1ghtRemoteCall.h"
#import "L1ghtTerminusBridge.h"
#import "tweaks/remote_objc.h"

// ---------------------------------------------------------------------------
// JS value helpers
// ---------------------------------------------------------------------------

static uint64_t JailedJSToUInt64(JSValue *value) {
    if (!value || [value isUndefined] || [value isNull]) return 0;
    if ([value isString]) {
        NSString *text = [value toString];
        if (!text.length) return 0;
        return strtoull(text.UTF8String, NULL, 0);
    }
    if ([value isBoolean]) return [value toBool] ? 1 : 0;
    if ([value isNumber]) {
        double number = [value toDouble];
        if (!isfinite(number) || number < 0) return 0;
        return (uint64_t)number;
    }
    return 0;
}

static NSString *JailedHexString(uint64_t value) {
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static void JailedJSLog(NSString *name, NSString *message) {
    if (!message) return;
    NSString *line = [NSString stringWithFormat:@"[JS][%@] %@", name ?: @"tweak", message];
    L1ghtRemoteCallAppendLogCString(line.UTF8String);
}

static NSString *JailedPrefKey(NSString *tweakID, NSString *key) {
    return [NSString stringWithFormat:@"jailedtweak.%@.%@", tweakID ?: @"tweak", key ?: @""];
}

// ---------------------------------------------------------------------------
// Per-tweak run state (all state mutations happen on the serial JS queue)
// ---------------------------------------------------------------------------

@interface JailedTweakRun : NSObject
@property (nonatomic, copy) NSString *tweakID;
@property (nonatomic, copy) NSString *tweakName;
@property (nonatomic, strong, nullable) JSContext *context;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id> *timers;
@property (nonatomic, assign) int nextTimerID;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, copy, nullable) NSString *lastError;
@end

@implementation JailedTweakRun
@end

static dispatch_queue_t gJailedJSQueue;
static void *gJailedJSQueueKey = &gJailedJSQueueKey;
static NSMutableDictionary<NSString *, JailedTweakRun *> *gJailedRuns;
static NSMutableSet<NSString *> *gJailedActiveIDs;

static dispatch_queue_t JailedJSQueue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gJailedJSQueue = dispatch_queue_create("com.jaycetheog.sileojailed.js.tweaks", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(gJailedJSQueue, &gJailedJSQueueKey, (__bridge void *)gJailedJSQueue, NULL);
        gJailedRuns = [NSMutableDictionary dictionary];
        gJailedActiveIDs = [NSMutableSet set];
    });
    return gJailedJSQueue;
}

static void JailedSetActive(NSString *tweakID, BOOL active) {
    if (!tweakID.length) return;
    @synchronized (gJailedActiveIDs) {
        if (active) [gJailedActiveIDs addObject:tweakID];
        else [gJailedActiveIDs removeObject:tweakID];
    }
}

static void JailedStopRunOnQueue(JailedTweakRun *run) {
    if (!run) return;
    run.active = NO;
    NSArray *timers = run.timers.allValues;
    [run.timers removeAllObjects];
    for (id source in timers) {
        if (source) dispatch_source_cancel((dispatch_source_t)source);
    }
    if (run.tweakID.length) {
        if (gJailedRuns[run.tweakID] == run) [gJailedRuns removeObjectForKey:run.tweakID];
        JailedSetActive(run.tweakID, NO);
    }
    run.context = nil;
}

static BOOL JailedRunIsActive(JailedTweakRun *run) {
    return run && run.active;
}

// ---------------------------------------------------------------------------
// Bridge injection
// ---------------------------------------------------------------------------

static void JailedInstallBridge(JailedTweakRun *run) {
    __weak JailedTweakRun *weakRun = run;
    JSContext *context = run.context;

    context.exceptionHandler = ^(JSContext *ctx, JSValue *exception) {
        JailedTweakRun *strong = weakRun;
        NSString *message = [exception toString] ?: @"JavaScript exception";
        if (strong) strong.lastError = message;
        JailedJSLog(strong.tweakName ?: strong.tweakID ?: @"tweak", [NSString stringWithFormat:@"ERROR: %@", message]);
    };

    context[@"log"] = ^(NSString *message) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return;
        JailedJSLog(strong.tweakName ?: strong.tweakID ?: @"tweak", [message copy] ?: @"");
    };

    context[@"setInterval"] = ^JSValue *(JSValue *function, JSValue *delay) {
        JSContext *current = [JSContext currentContext];
        JailedTweakRun *strong = weakRun;
        if (!current || !JailedRunIsActive(strong) || ![function isObject]) {
            return [JSValue valueWithInt32:0 inContext:current];
        }
        int timerID = ++strong.nextTimerID;
        if (timerID == 0) timerID = ++strong.nextTimerID;
        uint64_t ms = [delay toUInt32];
        if (ms < 16) ms = 16;

        __weak JailedTweakRun *weakStrong = strong;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, JailedJSQueue());
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)),
                                  (uint64_t)(ms * NSEC_PER_MSEC),
                                  (uint64_t)((ms / 10) * NSEC_PER_MSEC));
        dispatch_source_set_event_handler(timer, ^{
            JailedTweakRun *activeRun = weakStrong;
            if (!JailedRunIsActive(activeRun)) return;
            BOOL session = L1ghtRemoteCallRunInSession(^BOOL{
                [function callWithArguments:@[]];
                return activeRun.context != nil && activeRun.context.exception == nil;
            });
            if (!session) {
                JailedJSLog(activeRun.tweakName ?: activeRun.tweakID ?: @"tweak",
                            @"timer skipped: RemoteCall session unavailable");
            }
        });
        strong.timers[@(timerID)] = timer;
        dispatch_resume(timer);
        return [JSValue valueWithInt32:timerID inContext:current];
    };

    context[@"setTimeout"] = ^JSValue *(JSValue *function, JSValue *delay) {
        JSContext *current = [JSContext currentContext];
        JailedTweakRun *strong = weakRun;
        if (!current || !JailedRunIsActive(strong) || ![function isObject]) {
            return [JSValue valueWithInt32:0 inContext:current];
        }
        int timerID = ++strong.nextTimerID;
        if (timerID == 0) timerID = ++strong.nextTimerID;
        uint64_t ms = [delay toUInt32];

        __weak JailedTweakRun *weakStrong = strong;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, JailedJSQueue());
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)),
                                  DISPATCH_TIME_FOREVER,
                                  0);
        dispatch_source_set_event_handler(timer, ^{
            JailedTweakRun *activeRun = weakStrong;
            if (JailedRunIsActive(activeRun)) {
                (void)L1ghtRemoteCallRunInSession(^BOOL{
                    [function callWithArguments:@[]];
                    return activeRun.context != nil && activeRun.context.exception == nil;
                });
            }
            if (activeRun) {
                NSNumber *key = @(timerID);
                id source = activeRun.timers[key];
                [activeRun.timers removeObjectForKey:key];
                if (source) dispatch_source_cancel((dispatch_source_t)source);
            }
        });
        strong.timers[@(timerID)] = timer;
        dispatch_resume(timer);
        return [JSValue valueWithInt32:timerID inContext:current];
    };

    id clearTimer = ^(JSValue *timerIDValue) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return;
        NSNumber *key = @([timerIDValue toInt32]);
        id source = strong.timers[key];
        [strong.timers removeObjectForKey:key];
        if (source) dispatch_source_cancel((dispatch_source_t)source);
    };
    context[@"clearInterval"] = clearTimer;
    context[@"clearTimeout"] = clearTimer;

    context[@"dz_zero_system_file_page"] = ^NSNumber *(NSString *path, JSValue *offsetValue) {
        (void)path;
        (void)offsetValue;
        JailedTweakRun *strong = weakRun;
        JailedJSLog(strong.tweakName ?: strong.tweakID ?: @"tweak",
                    @"dz_zero_system_file_page is not available in this build; use RemoteCall APIs instead");
        return @NO;
    };

    context[@"r_class"] = ^NSString *(NSString *className) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong) || ![className isKindOfClass:NSString.class]) return JailedHexString(0);
        __block uint64_t result = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = r_class(className.UTF8String);
            return YES;
        });
        return JailedHexString(result);
    };

    context[@"r_sel"] = ^NSString *(NSString *selName) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong) || ![selName isKindOfClass:NSString.class]) return JailedHexString(0);
        __block uint64_t result = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = r_sel(selName.UTF8String);
            return YES;
        });
        return JailedHexString(result);
    };

    context[@"r_nsstr"] = ^NSString *(NSString *text) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong) || ![text isKindOfClass:NSString.class]) return JailedHexString(0);
        __block uint64_t result = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = r_nsstr_retained(text.UTF8String);
            return YES;
        });
        return JailedHexString(result);
    };

    context[@"r_nsstr_read"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return @"";
        NSArray *args = [JSContext currentArguments];
        if (args.count < 1) return @"";
        uint64_t target = JailedJSToUInt64(args[0]);
        if (!r_is_objc_ptr(target)) return @"";
        char buffer[4096] = {0};
        __block BOOL ok = NO;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            ok = r_read_nsstring(target, buffer, sizeof(buffer));
            return YES;
        });
        if (!ok) return @"";
        NSString *text = [NSString stringWithUTF8String:buffer];
        return text ?: @"";
    };

    context[@"r_pref_num"] = ^NSNumber *(NSString *key) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong) || ![key isKindOfClass:NSString.class]) return @0;
        NSString *storageKey = JailedPrefKey(strong.tweakID, key);
        id value = [[NSUserDefaults standardUserDefaults] objectForKey:storageKey];
        if ([value isKindOfClass:NSNumber.class]) return (NSNumber *)value;
        if ([value isKindOfClass:NSString.class]) return @([(NSString *)value doubleValue]);
        return @0;
    };

    context[@"r_pref_str"] = ^NSString *(NSString *key) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong) || ![key isKindOfClass:NSString.class]) return @"";
        NSString *storageKey = JailedPrefKey(strong.tweakID, key);
        id value = [[NSUserDefaults standardUserDefaults] objectForKey:storageKey];
        if ([value isKindOfClass:NSString.class]) return (NSString *)value;
        if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
        return @"";
    };

    context[@"r_pref_bool"] = ^NSNumber *(NSString *key) {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong) || ![key isKindOfClass:NSString.class]) return @NO;
        NSString *storageKey = JailedPrefKey(strong.tweakID, key);
        id value = [[NSUserDefaults standardUserDefaults] objectForKey:storageKey];
        if ([value isKindOfClass:NSNumber.class]) return @([(NSNumber *)value boolValue]);
        if ([value isKindOfClass:NSString.class]) return @([(NSString *)value boolValue]);
        return @NO;
    };

    context[@"r_responds"] = ^NSNumber *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return @NO;
        NSArray *args = [JSContext currentArguments];
        if (args.count < 2) return @NO;
        uint64_t target = JailedJSToUInt64(args[0]);
        NSString *selector = [args[1] toString];
        if (!selector.length) return @NO;
        __block BOOL result = NO;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = r_responds(target, selector.UTF8String);
            return YES;
        });
        return @(result);
    };

    context[@"r_msg2"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return JailedHexString(0);
        NSArray *args = [JSContext currentArguments];
        if (args.count < 2) return JailedHexString(0);
        uint64_t target = JailedJSToUInt64(args[0]);
        NSString *selector = [args[1] toString];
        if (!selector.length) return JailedHexString(0);
        uint64_t a1 = args.count > 2 ? JailedJSToUInt64(args[2]) : 0;
        uint64_t a2 = args.count > 3 ? JailedJSToUInt64(args[3]) : 0;
        uint64_t a3 = args.count > 4 ? JailedJSToUInt64(args[4]) : 0;
        uint64_t a4 = args.count > 5 ? JailedJSToUInt64(args[5]) : 0;
        __block uint64_t result = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = r_msg2(target, selector.UTF8String, a1, a2, a3, a4);
            return YES;
        });
        return JailedHexString(result);
    };

    context[@"r_msg2_main"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return JailedHexString(0);
        NSArray *args = [JSContext currentArguments];
        if (args.count < 2) return JailedHexString(0);
        uint64_t target = JailedJSToUInt64(args[0]);
        NSString *selector = [args[1] toString];
        if (!selector.length) return JailedHexString(0);
        uint64_t a1 = args.count > 2 ? JailedJSToUInt64(args[2]) : 0;
        uint64_t a2 = args.count > 3 ? JailedJSToUInt64(args[3]) : 0;
        uint64_t a3 = args.count > 4 ? JailedJSToUInt64(args[4]) : 0;
        uint64_t a4 = args.count > 5 ? JailedJSToUInt64(args[5]) : 0;
        __block uint64_t result = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = r_msg2_main(target, selector.UTF8String, a1, a2, a3, a4);
            return YES;
        });
        return JailedHexString(result);
    };

    context[@"r_is_objc_ptr"] = ^NSNumber *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return @NO;
        NSArray *args = [JSContext currentArguments];
        if (args.count < 1) return @NO;
        return @(r_is_objc_ptr(JailedJSToUInt64(args[0])));
    };

    context[@"r_release"] = ^void() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return;
        NSArray *args = [JSContext currentArguments];
        if (args.count < 1) return;
        uint64_t target = JailedJSToUInt64(args[0]);
        if (!r_is_objc_ptr(target)) return;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            r_release(target);
            return YES;
        });
    };

    context[@"r_ivar"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return JailedHexString(0);
        NSArray *args = [JSContext currentArguments];
        if (args.count < 2) return JailedHexString(0);
        uint64_t target = JailedJSToUInt64(args[0]);
        NSString *ivarName = [args[1] toString];
        if (!ivarName.length) return JailedHexString(0);
        __block uint64_t result = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = r_ivar_value(target, ivarName.UTF8String);
            return YES;
        });
        return JailedHexString(result);
    };

    // Direct Terminus kernel read/write helpers. They go through the unified
    // L1ght kernel facade inside an active RemoteCall fast-IO session so they
    // work on both Terminus (iOS 27) and DarkSword devices.
    context[@"kread64"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return JailedHexString(0);
        NSArray *args = [JSContext currentArguments];
        if (args.count < 1) return JailedHexString(0);
        uint64_t address = JailedJSToUInt64(args[0]);
        __block uint64_t value = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            return L1ghtKernelRead64(address, &value) == 0;
        });
        return JailedHexString(value);
    };

    context[@"kwrite64"] = ^NSNumber *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return @NO;
        NSArray *args = [JSContext currentArguments];
        if (args.count < 2) return @NO;
        uint64_t address = JailedJSToUInt64(args[0]);
        uint64_t value = JailedJSToUInt64(args[1]);
        __block BOOL result = NO;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = L1ghtKernelWrite64(address, value) == 0;
            return result;
        });
        return @(result);
    };

    context[@"kread32"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return JailedHexString(0);
        NSArray *args = [JSContext currentArguments];
        if (args.count < 1) return JailedHexString(0);
        uint64_t address = JailedJSToUInt64(args[0]);
        __block uint32_t value = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            return L1ghtKernelReadBuffer(address, &value, sizeof(value)) == 0;
        });
        return [NSString stringWithFormat:@"0x%x", (unsigned)value];
    };

    context[@"kwrite32"] = ^NSNumber *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return @NO;
        NSArray *args = [JSContext currentArguments];
        if (args.count < 2) return @NO;
        uint64_t address = JailedJSToUInt64(args[0]);
        uint32_t value = (uint32_t)JailedJSToUInt64(args[1]);
        __block BOOL result = NO;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            result = L1ghtKernelWriteBuffer(address, &value, sizeof(value)) == 0;
            return result;
        });
        return @(result);
    };

    context[@"kbase"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return JailedHexString(0);
        __block uint64_t value = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            value = L1ghtKernelBaseAddress();
            return YES;
        });
        return JailedHexString(value);
    };

    context[@"kslide"] = ^NSString *() {
        JailedTweakRun *strong = weakRun;
        if (!JailedRunIsActive(strong)) return JailedHexString(0);
        __block uint64_t value = 0;
        (void)L1ghtRemoteCallRunInSession(^BOOL{
            value = L1ghtKernelSlideValue();
            return YES;
        });
        return JailedHexString(value);
    };
}

// ---------------------------------------------------------------------------
// Run lifecycle
// ---------------------------------------------------------------------------

static void JailedStartRunOnQueue(NSString *tweakID,
                                  NSString *tweakName,
                                  NSString *script,
                                  void (^done)(BOOL ok, NSString *message)) {
    JailedTweakRun *existing = gJailedRuns[tweakID];
    if (existing) JailedStopRunOnQueue(existing);

    JailedTweakRun *run = [[JailedTweakRun alloc] init];
    run.tweakID = tweakID;
    run.tweakName = tweakName.length ? tweakName : tweakID;
    run.timers = [NSMutableDictionary dictionary];
    run.active = YES;

    JSContext *context = [[JSContext alloc] init];
    run.context = context;
    JailedInstallBridge(run);

    gJailedRuns[tweakID] = run;
    JailedSetActive(tweakID, YES);

    NSString *friendlyName = run.tweakName;
    BOOL sessionReady = L1ghtRemoteCallRunInSession(^BOOL{
        [context evaluateScript:script];
        return context.exception == nil;
    });

    if (!sessionReady) {
        NSString *message = run.lastError.length
            ? run.lastError
            : [NSString stringWithFormat:@"RemoteCall session unavailable (%@)", L1ghtRemoteCallStatus() ?: @"not ready"];
        JailedJSLog(friendlyName, message);
        JailedStopRunOnQueue(run);
        done(NO, message);
        return;
    }
    if (run.lastError.length) {
        NSString *message = run.lastError;
        JailedStopRunOnQueue(run);
        done(NO, message);
        return;
    }

    NSUInteger timerCount = run.timers.count;
    NSString *message = timerCount > 0
        ? [NSString stringWithFormat:@"Applied (%lu timer%@ active)", (unsigned long)timerCount, timerCount == 1 ? @"" : @"s"]
        : @"Applied";
    done(YES, message);
}

void JailedTweakEngineRun(NSString *tweakID,
                          NSString *tweakName,
                          NSString *script,
                          void (^ _Nullable completion)(BOOL ok, NSString *message)) {
    if (!tweakID.length || !script.length) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, @"Missing tweak id or JavaScript");
            });
        }
        return;
    }
    NSString *safeID = [tweakID copy];
    NSString *safeName = [tweakName copy] ?: safeID;
    NSString *safeScript = [script copy];
    dispatch_async(JailedJSQueue(), ^{
        @autoreleasepool {
            JailedStartRunOnQueue(safeID, safeName, safeScript, ^(BOOL ok, NSString *message) {
                if (!completion) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(ok, message ?: @"");
                });
            });
        }
    });
}

BOOL JailedTweakEngineRunSync(NSString *tweakID,
                              NSString *tweakName,
                              NSString *script,
                              NSString * _Nullable * _Nullable message) {
    if (!tweakID.length || !script.length) {
        if (message) *message = @"Missing tweak id or JavaScript";
        return NO;
    }
    if (dispatch_get_specific(&gJailedJSQueueKey)) {
        if (message) *message = @"Cannot run synchronously on the JavaScript queue";
        return NO;
    }

    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block BOOL runOK = NO;
    __block NSString *runMessage = nil;
    NSString *safeID = [tweakID copy];
    NSString *safeName = [tweakName copy] ?: safeID;
    NSString *safeScript = [script copy];

    dispatch_async(JailedJSQueue(), ^{
        @autoreleasepool {
            JailedStartRunOnQueue(safeID, safeName, safeScript, ^(BOOL ok, NSString *text) {
                runOK = ok;
                runMessage = [text copy] ?: @"";
                dispatch_semaphore_signal(semaphore);
            });
        }
    });

    if (dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC)) != 0) {
        if (message) *message = @"Timed out after 60 seconds while evaluating JavaScript";
        return NO;
    }
    if (message) *message = runMessage ?: @"";
    return runOK;
}

void JailedTweakEngineStop(NSString *tweakID) {
    if (!tweakID.length) return;
    NSString *safeID = [tweakID copy];
    dispatch_async(JailedJSQueue(), ^{
        JailedTweakRun *run = gJailedRuns[safeID];
        if (run) JailedStopRunOnQueue(run);
    });
}

void JailedTweakEngineStopAll(void) {
    dispatch_async(JailedJSQueue(), ^{
        NSArray<JailedTweakRun *> *runs = [gJailedRuns.allValues copy];
        for (JailedTweakRun *run in runs) {
            JailedStopRunOnQueue(run);
        }
        [gJailedRuns removeAllObjects];
        @synchronized (gJailedActiveIDs) {
            [gJailedActiveIDs removeAllObjects];
        }
    });
}

BOOL JailedTweakEngineHasActiveRun(NSString *tweakID) {
    if (!tweakID.length) return NO;
    (void)JailedJSQueue();
    @synchronized (gJailedActiveIDs) {
        return [gJailedActiveIDs containsObject:tweakID];
    }
}
