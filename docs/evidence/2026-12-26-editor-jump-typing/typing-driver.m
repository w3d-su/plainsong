// Typing driver for docs/perf/2026-12-26-editor-jump-typing.md. It began as the driver of docs/perf/2026-12-24-find-query-typing.md.
//
// Loaded with DYLD_INSERT_LIBRARIES into a re-signed copy of an unmodified Release build. It opens Find through its menu
// command and field, and types through NSTextInputClient.
// A separate thread sets the key times, so a key that waits for a busy main thread counts the wait.
//
// With DRIVE_TURN=0 or 1 two copies of the app run at once and type in turns, so that both meet the same state of the Mac:
// DRIVE_BLOCK keys each, in the order 0 1 1 0, from the same DRIVE_START on (in seconds since 1970).
//
// Output, one line each, times in ms, instructions and cycles in millions for the whole process:
//   KEY|kind|planned time|wait for the main thread|the pass that handles the key|its main thread CPU|instructions|cycles|since the last committed edit|the file was saved since that edit
//   BUSY|since the last key|since the last committed edit|length|main thread CPU|instructions|cycles     every other main thread pass over 1 ms
#import <AppKit/AppKit.h>
#include <objc/runtime.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/task_policy.h>
#include <pthread.h>

static FILE *out;
static NSView<NSTextInputClient> *view;
static NSString *path;
static double nowMs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static double cpuMs(void) { return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) / 1e6; }
typedef struct { double ins, cyc; } Use;
static Use use(void) {
    struct rusage_info_v4 i; proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&i);
    return (Use){ i.ri_instructions / 1e6, i.ri_cycles / 1e6 };
}
static NSView *findNamed(NSView *v, NSString *n) {
    if ([NSStringFromClass(v.class) containsString:n]) return v;
    for (NSView *s in v.subviews) { NSView *r = findNamed(s, n); if (r) return r; }
    return nil;
}
static double modified(void) {
    return [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil][NSFileModificationDate] timeIntervalSince1970];
}
static void after(double s, dispatch_block_t b) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, s * NSEC_PER_SEC), dispatch_get_main_queue(), b); }

static void logCaret(const char *label) {
    NSRange s = view.selectedRange;
    NSRect r = [view firstRectForCharacterRange:NSMakeRange(s.location, 0) actualRange:NULL];
    r = [view convertRect:[view.window convertRectFromScreen:r] fromView:nil];
    NSClipView *clip = view.enclosingScrollView.contentView; NSRect shown = [view convertRect:clip.bounds fromView:clip];
    fprintf(out, "%s|caret %lu|in view %d|document height %.0f\n", label, (unsigned long)s.location, NSMinY(r) >= NSMinY(shown) - 1 && NSMaxY(r) <= NSMaxY(shown) + 1, view.frame.size.height);
}

// One planned key: when (ms from the start), what kind, and the text it carries.
@interface Key : NSObject
@property double at; @property NSString *kind; @property NSString *text;
@property double posted, started, cpu, ins, cyc, sinceCommit; @property BOOL afterSave;
@end
@implementation Key @end

static NSMutableArray<Key *> *plan, *pending;
static double length;  // ms from the start until both copies have typed, 0 for a copy that types alone
static double wokeAt, wokeCpu, lastKey, lastCommit, lastModified; static Use wokeUse;

static void perform(Key *k) {
    Use u = use();
    k.started = nowMs(); k.cpu = cpuMs(); k.ins = u.ins; k.cyc = u.cyc;
    k.sinceCommit = lastCommit > 0 ? k.posted - lastCommit : -1;
    lastKey = k.posted;
    [view insertText:k.text replacementRange:NSMakeRange(NSNotFound, 0)];
    lastCommit = k.posted;
    [pending addObject:k];
}

// The main thread is about to sleep: close the pass that started when it last woke up.
static void settle(void) {
    double t = nowMs(), c = cpuMs();
    if (pending.count) {
        Use u = use();
        for (Key *k in pending)
            fprintf(out, "KEY|%s|%.1f|%.2f|%.2f|%.2f|%.2f|%.2f|%.0f|%d\n", k.kind.UTF8String, k.at, k.started - k.posted, t - k.started, c - k.cpu, u.ins - k.ins, u.cyc - k.cyc, k.sinceCommit, k.afterSave);
        [pending removeAllObjects];
    } else if (wokeAt > 0 && t - wokeAt > 1.0) {
        Use u = use();
        fprintf(out, "BUSY|%.0f|%.0f|%.2f|%.2f|%.2f|%.2f\n", wokeAt - lastKey, lastCommit > 0 ? wokeAt - lastCommit : -1, t - wokeAt, c - wokeCpu, u.ins - wokeUse.ins, u.cyc - wokeUse.cyc);
    }
    wokeAt = 0;
}

static void logBar(NSWindow *w);

static void *post(void *unused) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    double begin = nowMs() + 50;
    if (length > 0) {
        begin = nowMs() + atof(getenv("DRIVE_START")) * 1000 - clock_gettime_nsec_np(CLOCK_REALTIME) / 1e6;
        if (begin < nowMs()) { fprintf(out, "not ready at DRIVE_START\n"); exit(7); }
    }
    for (Key *k in plan) {
        mach_wait_until((uint64_t)((begin + k.at) * 1e6 * tb.denom / tb.numer));
        // Did the file on disk change since the previous committed edit? Read off the main thread.
        double m = modified(); k.afterSave = lastModified > 0 && m != lastModified; lastModified = m;
        k.posted = nowMs();
        dispatch_async(dispatch_get_main_queue(), ^{ perform(k); });
    }
    // A copy that ended earlier would disturb the last keys of the other.
    if (length > 0) mach_wait_until((uint64_t)((begin + length) * 1e6 * tb.denom / tb.numer));
    usleep(2500000);
    dispatch_async(dispatch_get_main_queue(), ^{ logCaret("END"); if (getenv("DRIVE_FIND")) logBar(view.window); fprintf(out, "DONE\n"); fflush(out); exit(0); });
    return NULL;
}

static void add(double at, NSString *kind, NSString *text) {
    Key *k = [Key new]; k.at = at; k.kind = kind; k.text = text; [plan addObject:k];
}

static NSMenuItem *menuItem(NSMenu *m, NSString *title) {
    for (NSMenuItem *i in m.itemArray) { if ([i.title isEqual:title]) return i; if (i.submenu) { NSMenuItem *r = menuItem(i.submenu, title); if (r) return r; } }
    return nil;
}
// SwiftUI fills a menu in only when it is about to open, so ask for that first, as AppKit does.
static void press(NSString *title) {
    NSMenu *m = menuItem(NSApp.mainMenu, title).menu;
    if ([m.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [m.delegate menuNeedsUpdate:m];
    [m update];
    NSMenuItem *i = menuItem(NSApp.mainMenu, title);
    if (!i || !i.enabled) { fprintf(out, "no enabled menu item %s\n", title.UTF8String); exit(3); }
    [i.menu performActionForItemAtIndex:[i.menu indexOfItem:i]];
}
static NSTextField *field(NSView *v, NSString *identifier) {
    if ([v isKindOfClass:NSTextField.class] && [v.accessibilityIdentifier isEqual:identifier]) return (id)v;
    for (NSView *s in v.subviews) { NSTextField *r = field(s, identifier); if (r) return r; }
    return nil;
}
static NSWindow *documentWindow(void) {
    for (NSWindow *x in NSApp.windows) if (findNamed(x.contentView, @"STTextView")) return x;
    return nil;
}
static void makePlan(int count, double gap) {
    plan = [NSMutableArray array]; pending = [NSMutableArray array];
    const char *turn = getenv("DRIVE_TURN");
    int block = turn ? atoi(getenv("DRIVE_BLOCK")) : count;
    double each = block * gap + 500;  // The pause lets the work after the last key of a block end.
    for (int b = 0; b < (turn ? 2 * count / block : 1); b++) {
        if (turn && (b % 4 == 1 || b % 4 == 2) != (atoi(turn) == 1)) continue;
        for (int i = 0; i < block; i++) add(b * each + i * gap, i < 5 ? @"warm" : @"steady", @"字");
    }
    length = turn ? 2 * count / block * each : 0;
}

// Is the bar in the state the workload asks for, and does the editor have the keyboard?
static void logBar(NSWindow *w) {
    BOOL shown = field(w.contentView, @"plainsong.editorFind.queryField") != nil;
    fprintf(out, "FIND BAR|%s|editor focused %d\n", shown ? "open" : "closed", w.firstResponder == view);
    if (shown != (getenv("DRIVE_BAR_OPEN") != NULL) || w.firstResponder != view) exit(6);
}

// "Find…" works only in the key window. This window never becomes key, so say it is while the bar is opened.
static IMP realKeyWindow;
static void pretendKeyWindow(NSWindow *w) {
    Method m = class_getInstanceMethod(NSApp.class, @selector(keyWindow));
    if (w && !realKeyWindow) realKeyWindow = method_setImplementation(m, imp_implementationWithBlock(^NSWindow *(id app) { return w; }));
    if (!w && realKeyWindow) { method_setImplementation(m, realKeyWindow); realKeyWindow = NULL; }
}

// Walk the caret to the end of a body paragraph about 5,000 characters into the document, the middle of the
// post, with the editor's own commands. Inserting text with an explicit range would not move the caret.
static void walk(NSUInteger at) {
    [view doCommandBySelector:@selector(moveToBeginningOfDocument:)];
    for (int i = 0; i < 3000 && view.selectedRange.location < at; i++) [view doCommandBySelector:@selector(moveDown:)];
    [view doCommandBySelector:@selector(moveToEndOfParagraph:)];
}

static void type(void) {
    NSWindow *w = documentWindow(); view = (id)findNamed(w.contentView, @"STTextView");
    if (!view) { fprintf(out, "no editor view\n"); exit(2); }
    // Scheduling role of a frontmost app, without taking the focus from the person at this Mac.
    [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical reason:@"measurement"];
    struct task_category_policy p = { TASK_FOREGROUND_APPLICATION };
    kern_return_t r = task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY, (task_policy_t)&p, TASK_CATEGORY_POLICY_COUNT);
    double load[3]; getloadavg(load, 3); NSSize e = view.enclosingScrollView.frame.size;
    fprintf(out, "SETUP|file %s|role %s|load %.1f|window %.0fx%.0f|editor %.0fx%.0f|preview %d\n", w.representedURL.lastPathComponent.UTF8String, r ? "not set" : "foreground", load[0],
            w.frame.size.width, w.frame.size.height, e.width, e.height, findNamed(w.contentView, @"WKWebView") != nil);
    makePlan(atoi(getenv("DRIVE_COUNT")), atof(getenv("DRIVE_GAP")));

    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSUInteger from = MIN(text.length / 2, 6000);
    NSUInteger at = [text rangeOfString:@(getenv("DRIVE_PARAGRAPH")) options:0 range:NSMakeRange(from, text.length - from)].location;
    if (at == NSNotFound) { fprintf(out, "no such paragraph\n"); exit(4); }
    at += 2;
    [w makeFirstResponder:view];
    walk(at);
    logCaret("START");
    // The first line wrap after opening a file stalls once in every version, so pass it before the timed keys.
    for (int i = 0; i < 40; i++) after(i * 0.03, ^{ [view insertText:@"字" replacementRange:NSMakeRange(NSNotFound, 0)]; });
    if (getenv("DRIVE_FIND")) {
        after(1.6, ^{ pretendKeyWindow(w); press(@"Find…"); });
        after(2.4, ^{
            NSTextField *f = field(w.contentView, @"plainsong.editorFind.queryField");
            if (!f) { fprintf(out, "no find field\n"); exit(5); }
            [w makeFirstResponder:f]; NSTextView *e = (id)f.currentEditor;
            [e insertText:@(getenv("DRIVE_FIND")) replacementRange:NSMakeRange(NSNotFound, 0)];
            fprintf(out, "FIND|%s\n", f.stringValue.UTF8String);
        });
        after(3.6, ^{
            // Back to the text: Escape closes the bar and keeps the query, a click would leave the bar open.
            [w makeFirstResponder:view];
            if (!getenv("DRIVE_BAR_OPEN")) [view doCommandBySelector:@selector(cancelOperation:)];
            pretendKeyWindow(nil);
            logCaret("FOUND");
            // One build keeps the caret at the match and the other does not, so go back to the same place in both.
            walk(at);
        });
        after(4.4, ^{ logBar(w); logCaret("BACK"); });
    }
    after(5, ^{
        CFRunLoopObserverRef woke = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopAfterWaiting, true, -10000000, ^(CFRunLoopObserverRef o, CFRunLoopActivity x) { wokeAt = nowMs(); wokeCpu = cpuMs(); wokeUse = use(); });
        CFRunLoopObserverRef sleeps = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, true, 10000000, ^(CFRunLoopObserverRef o, CFRunLoopActivity x) { settle(); });
        CFRunLoopAddObserver(CFRunLoopGetMain(), woke, kCFRunLoopCommonModes); CFRunLoopAddObserver(CFRunLoopGetMain(), sleeps, kCFRunLoopCommonModes);
        lastModified = modified();
        pthread_t thread; pthread_create(&thread, NULL, post, NULL); pthread_detach(thread);
    });
}

__attribute__((constructor)) static void start(void) {
    if (!getenv("DRIVE_OUT")) return;
    out = fopen(getenv("DRIVE_OUT"), "w"); setlinebuf(out); path = @(getenv("DRIVE_FILE"));
    // The person at this Mac should not see or click the test window.
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidUpdateNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        NSWindow *w = n.object; if (w.alphaValue != 0) { w.alphaValue = 0; w.ignoresMouseEvents = YES; }
    }];
    after(atof(getenv("DRIVE_DELAY")), ^{ type(); });
}
