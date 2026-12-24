// Typing driver for docs/perf/2026-12-24-file-tree-updates.md.
//
// Loaded with DYLD_INSERT_LIBRARIES into a re-signed copy of an unmodified Release build. It opens files and folders
// through the app delegate, the search through its menu command and field, and types through NSTextInputClient.
// A separate thread sets the key times, so a key that waits for a busy main thread counts the wait.
//
// Output, one line each, times in ms, instructions and cycles in millions for the whole process:
//   KEY|kind|planned time|wait for the main thread|the pass that handles the key|its main thread CPU|instructions|cycles|since the last committed edit|the file was saved since that edit
//   BUSY|since the last key|since the last committed edit|length|main thread CPU|instructions|cycles     every other main thread pass over 1 ms
#import <AppKit/AppKit.h>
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
@property double at; @property NSString *kind; @property NSString *text; @property BOOL marks;
@property double posted, started, cpu, ins, cyc, sinceCommit; @property BOOL afterSave;
@end
@implementation Key @end

static NSMutableArray<Key *> *plan, *pending;
static double wokeAt, wokeCpu, lastKey, lastCommit, lastModified; static Use wokeUse;

static void perform(Key *k) {
    Use u = use();
    k.started = nowMs(); k.cpu = cpuMs(); k.ins = u.ins; k.cyc = u.cyc;
    k.sinceCommit = lastCommit > 0 ? k.posted - lastCommit : -1;
    lastKey = k.posted;
    if (k.marks) {
        NSAttributedString *s = [[NSAttributedString alloc] initWithString:k.text attributes:@{ NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle), NSMarkedClauseSegmentAttributeName: @0 }];
        [view setMarkedText:s selectedRange:NSMakeRange(k.text.length, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    } else {
        [view insertText:k.text replacementRange:NSMakeRange(NSNotFound, 0)];
        lastCommit = k.posted;
    }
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

static void *post(void *unused) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    double begin = nowMs() + 50;
    for (Key *k in plan) {
        mach_wait_until((uint64_t)((begin + k.at) * 1e6 * tb.denom / tb.numer));
        // Did the file on disk change since the previous committed edit? Read off the main thread.
        if (!k.marks) { double m = modified(); k.afterSave = lastModified > 0 && m != lastModified; lastModified = m; }
        k.posted = nowMs();
        dispatch_async(dispatch_get_main_queue(), ^{ perform(k); });
    }
    usleep(2500000);
    dispatch_async(dispatch_get_main_queue(), ^{ logCaret("END"); fprintf(out, "DONE\n"); fflush(out); exit(0); });
    return NULL;
}

static void add(double at, NSString *kind, NSString *text, BOOL marks) {
    Key *k = [Key new]; k.at = at; k.kind = kind; k.text = text; k.marks = marks; [plan addObject:k];
}

// One phrase as the macOS Zhuyin input method sends it: symbols, then the character on the tone key, then Return.
static double phrase(double t, int which, double gap, NSString *suffix) {
    NSArray *phrases = @[
        @[ @[@"今",@"ㄐㄧㄣ"], @[@"天",@"ㄊㄧㄢ"], @[@"天",@"ㄊㄧㄢ"], @[@"氣",@"ㄑㄧ"], @[@"很",@"ㄏㄣ"], @[@"好",@"ㄏㄠ"] ],
        @[ @[@"我",@"ㄨㄛ"], @[@"想",@"ㄒㄧㄤ"], @[@"寫",@"ㄒㄧㄝ"], @[@"文",@"ㄨㄣ"], @[@"章",@"ㄓㄤ"] ],
        @[ @[@"先",@"ㄒㄧㄢ"], @[@"整",@"ㄓㄥ"], @[@"理",@"ㄌㄧ"], @[@"筆",@"ㄅㄧ"], @[@"記",@"ㄐㄧ"], @[@"再",@"ㄗㄞ"], @[@"說",@"ㄕㄨㄛ"] ] ];
    NSString *done = @"";
    for (NSArray *c in phrases[which % phrases.count]) {
        NSString *symbols = c[1];
        for (NSUInteger i = 1; i <= symbols.length; i++) { add(t, [@"mark" stringByAppendingString:suffix], [done stringByAppendingString:[symbols substringToIndex:i]], YES); t += gap; }
        done = [done stringByAppendingString:c[0]];
        add(t, [@"mark" stringByAppendingString:suffix], done, YES); t += gap;
    }
    add(t, [@"commit" stringByAppendingString:suffix], done, NO);
    return t;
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
static NSTextField *searchField(NSView *v) {
    if ([v isKindOfClass:NSTextField.class] && [v.accessibilityIdentifier isEqual:@"plainsong.workspaceSearch.queryField"]) return (id)v;
    for (NSView *s in v.subviews) { NSTextField *r = searchField(s); if (r) return r; }
    return nil;
}
static NSWindow *documentWindow(void) {
    for (NSWindow *x in NSApp.windows) if (findNamed(x.contentView, @"STTextView")) return x;
    return nil;
}
static void prepare(void) {
    if (!getenv("DRIVE_FOLDER")) return;
    // The app shows the first Markdown file of a folder, which is DRIVE_FILE.
    after(1.5, ^{ [NSApp.delegate application:NSApp openURLs:@[[NSURL fileURLWithPath:@(getenv("DRIVE_FOLDER")) isDirectory:YES]]]; });
    if (!getenv("DRIVE_QUERY")) return;
    after(5.5, ^{ press(@"Toggle Workspace Search"); });
    after(6.5, ^{
        NSWindow *w = documentWindow(); NSTextField *f = searchField(w.contentView);
        [w makeFirstResponder:f]; NSTextView *e = (id)f.currentEditor;
        [e insertText:@(getenv("DRIVE_QUERY")) replacementRange:NSMakeRange(NSNotFound, 0)];
        fprintf(out, "SEARCH|%s\n", f.stringValue.UTF8String);
    });
    // Back to the file list. The search stays behind, as it does for a person who goes on writing.
    after(9.0, ^{ press(@"Toggle Workspace Search"); });
}

static void makePlan(NSString *mode, int count, double gap) {
    plan = [NSMutableArray array]; pending = [NSMutableArray array];
    double t = 0;
    if ([mode isEqual:@"steady"]) {
        for (int i = 0; i < count; i++) { add(t, i < 5 ? @"warm" : @"steady", @"字", NO); t += gap; }
    } else if ([mode isEqual:@"pause"]) {
        // Bursts of six keys, each followed by a pause long enough for an autosave.
        for (int c = 0; c < count; c++) {
            for (int i = 0; i < 6; i++) { add(t, c == 0 ? @"warm" : (i == 0 ? @"first" : @"steady"), @"字", NO); t += gap; }
            t += 2600 - gap;
        }
    } else if ([mode isEqual:@"sweep"] || [mode isEqual:@"aimed"]) {
        // Bursts of three keys, with a different pause before each. The folder read that follows the autosave ends
        // about 1.35 to 1.43 s after the last key. "sweep" spreads the first keys over 0.7 s, "aimed" puts them there.
        const double spread[] = { 1300, 1700, 1450, 1900, 1550, 1350, 1800, 1500, 1650, 1400, 1600, 2000, 1750 };
        const double there[] = { 1360, 1400, 1350, 1390, 1370, 1410, 1380 };
        const BOOL aimed = [mode isEqual:@"aimed"]; const double *pauses = aimed ? there : spread;
        const int kinds = aimed ? sizeof(there) / sizeof(*there) : sizeof(spread) / sizeof(*spread);
        for (int c = 0; c <= count * kinds; c++) {
            for (int i = 0; i < 3; i++) { add(t, c == 0 ? @"warm" : (i == 0 ? @"first" : @"steady"), @"字", NO); t += gap; }
            t += pauses[c % kinds] - gap;
        }
    } else if ([mode isEqual:@"zhuyin"]) {
        // Pairs of phrases: the second follows at once, then a pause of 1.8 s to think.
        for (int c = 0; c < count; c++) {
            t = phrase(t, 2 * c, gap, c == 0 ? @"-warm" : @"-afterpause") + gap;
            t = phrase(t, 2 * c + 1, gap, c == 0 ? @"-warm" : @"-next") + 1800;
        }
    }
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
    makePlan(@(getenv("DRIVE_MODE")), atoi(getenv("DRIVE_COUNT")), 150);

    // Walk the caret to the end of a body paragraph about 5,000 characters into the document, the middle of the
    // post, with the editor's own commands. Inserting text with an explicit range would not move the caret.
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSUInteger from = MIN(text.length / 2, 6000);
    NSUInteger at = [text rangeOfString:@(getenv("DRIVE_PARAGRAPH")) options:0 range:NSMakeRange(from, text.length - from)].location;
    if (at == NSNotFound) { fprintf(out, "no such paragraph\n"); exit(4); }
    at += 2;
    [w makeFirstResponder:view];
    [view doCommandBySelector:@selector(moveToBeginningOfDocument:)];
    for (int i = 0; i < 3000 && view.selectedRange.location < at; i++) [view doCommandBySelector:@selector(moveDown:)];
    [view doCommandBySelector:@selector(moveToEndOfParagraph:)];
    logCaret("START");
    // The first line wrap after opening a file stalls once in every version, so pass it before the timed keys.
    for (int i = 0; i < 40; i++) after(i * 0.03, ^{ [view insertText:@"字" replacementRange:NSMakeRange(NSNotFound, 0)]; });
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
    prepare();
    after(atof(getenv("DRIVE_DELAY")), ^{ type(); });
}
