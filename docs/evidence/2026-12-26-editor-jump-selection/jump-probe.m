// Does the selection stay where a jump put it? Evidence for docs/editor-find-gates.md F4.
//
// Loaded with DYLD_INSERT_LIBRARIES into a re-signed copy of an unmodified Release build. It works the app through its menu
// commands, fields, buttons and result rows, and logs after each step what the editor has selected:
//   STEP|step|selected range|the match it is, or the text around the caret|order|replaced|first responder|covered|key
// Order, in the turns since the step began: J a window update applies a jump, R a window update sets another selection,
// D Replace selects the match itself, o any other change, f the find field is updated (once per window update).
#import <AppKit/AppKit.h>
#include <objc/runtime.h>

static FILE *out;
static NSWindow *window;
static NSString *query;
static NSMutableString *order;

static void after(double s, dispatch_block_t b) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, s * NSEC_PER_SEC), dispatch_get_main_queue(), b); }
static void fail(NSString *why) { fprintf(out, "FAILED|%s\n", why.UTF8String); fflush(out); exit(2); }

static NSView *find(NSView *v, BOOL (^test)(NSView *)) {
    if (test(v)) return v;
    for (NSView *s in v.subviews) { NSView *r = find(s, test); if (r) return r; }
    return nil;
}
static NSView *named(NSString *n) { return find(window.contentView, ^BOOL(NSView *v) { return [NSStringFromClass(v.class) containsString:n]; }); }
static id control(Class c, NSString *identifier) {
    return find(window.contentView, ^BOOL(NSView *v) { return [v isKindOfClass:c] && [v.accessibilityIdentifier isEqual:identifier]; });
}
static NSView<NSTextInputClient> *editor(void) { return (id)named(@"STTextView"); }
static NSTextLayoutManager *layout(void) { return [(id)editor() valueForKey:@"textLayoutManager"]; }
static NSString *text(void) { return [(id)layout().textContentManager valueForKeyPath:@"textStorage.string"]; }

static NSArray<NSValue *> *matches(NSString *t, NSString *q) {
    NSMutableArray *all = [NSMutableArray array]; NSRange r = NSMakeRange(0, 0);
    while ((r = [t rangeOfString:q options:0 range:NSMakeRange(NSMaxRange(r), t.length - NSMaxRange(r))]).location != NSNotFound) [all addObject:[NSValue valueWithRange:r]];
    return all;
}
static NSString *plain(NSString *s) { return [[s stringByReplacingOccurrencesOfString:@"\n" withString:@"⏎"] stringByReplacingOccurrencesOfString:@"|" withString:@"¦"]; }

static NSString *holder(void) {
    NSResponder *r = window.firstResponder; NSString *name = [r isKindOfClass:NSView.class] ? ((NSView *)r).accessibilityIdentifier : nil;
    return [NSStringFromClass(r.class) stringByAppendingFormat:@" %@", name ?: @""];
}
static void report(NSString *step) {
    NSRange s = editor().selectedRange; NSString *t = text(), *what;
    NSUInteger k = [matches(t, query) indexOfObject:[NSValue valueWithRange:s]];
    if (k != NSNotFound) what = [NSString stringWithFormat:@"match %lu of %lu", (unsigned long)k + 1, (unsigned long)matches(t, query).count];
    else {
        NSUInteger a = s.location > 8 ? s.location - 8 : 0, b = MIN(t.length, NSMaxRange(s) + 8);
        what = [NSString stringWithFormat:@"%@‸%@", plain([t substringWithRange:NSMakeRange(a, s.location - a)]), plain([t substringWithRange:NSMakeRange(s.location, b - s.location)])];
    }
    fprintf(out, "STEP|%s|%lu,%lu|%s|%s|%lu|%s|%d|%d\n", step.UTF8String, (unsigned long)s.location, (unsigned long)s.length, what.UTF8String, order.UTF8String,
            (unsigned long)matches(t, @"換字").count, holder().UTF8String,
            !(window.occlusionState & NSWindowOcclusionStateVisible), window.isKeyWindow);
}

static NSMenuItem *item(NSMenu *m, NSString *title) {
    for (NSMenuItem *i in m.itemArray) { if ([i.title isEqual:title]) return i; if (i.submenu) { NSMenuItem *r = item(i.submenu, title); if (r) return r; } }
    return nil;
}
// SwiftUI fills a menu in only when it is about to open, so ask for that first, as AppKit does.
static void menu(NSString *title) {
    NSMenu *m = item(NSApp.mainMenu, title).menu;
    if ([m.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [m.delegate menuNeedsUpdate:m];
    [m update];
    NSMenuItem *i = item(NSApp.mainMenu, title);
    if (!i.enabled) fail([@"no enabled menu item " stringByAppendingString:title]);
    [i.menu performActionForItemAtIndex:[i.menu indexOfItem:i]];
}
static NSTextView *fieldEditor(NSString *identifier) {
    NSTextField *f = control(NSTextField.class, identifier); if (!f) fail([@"no field " stringByAppendingString:identifier]);
    if (!f.currentEditor) [window makeFirstResponder:f];
    return (NSTextView *)f.currentEditor;
}
static void type(NSString *identifier, NSString *s) { [fieldEditor(identifier) insertText:s replacementRange:NSMakeRange(NSNotFound, 0)]; }

static NSString *const findField = @"plainsong.editorFind.queryField", *const searchField = @"plainsong.workspaceSearch.queryField";

// A real click: both events go through the event queue of the app.
static void click(NSInteger row) {
    NSTableView *t = (id)find(window.contentView, ^BOOL(NSView *v) { return [v isKindOfClass:NSTableView.class] && !v.isHiddenOrHasHiddenAncestor && ((NSTableView *)v).numberOfRows > 2; });
    if (!t || row >= t.numberOfRows) fail([NSString stringWithFormat:@"no result row %ld of %ld", (long)row, (long)t.numberOfRows]);
    [t scrollRowToVisible:row]; [t layoutSubtreeIfNeeded];
    NSRect r = [t rectOfRow:row]; NSPoint p = [t convertPoint:NSMakePoint(NSMidX(r), NSMidY(r)) toView:nil];
    for (NSNumber *kind in @[@(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp)])
        [NSApp postEvent:[NSEvent mouseEventWithType:kind.integerValue location:p modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
                                             context:nil eventNumber:0 clickCount:1 pressure:1] atStart:NO];
}
static NSInteger rows(void) {
    NSTableView *t = (id)find(window.contentView, ^BOOL(NSView *v) { return [v isKindOfClass:NSTableView.class] && !v.isHiddenOrHasHiddenAncestor && ((NSTableView *)v).numberOfRows > 2; });
    return t.numberOfRows;
}
static void results(SEL command) {
    NSView *router = named(@"WorkspaceSearchKeyRouterView"); if (window.firstResponder != router) fail([@"the results do not have the keyboard, but " stringByAppendingString:NSStringFromClass(window.firstResponder.class)]);
    [router doCommandBySelector:command];
}
static void compose(NSString *s) {
    [editor() setMarkedText:s selectedRange:NSMakeRange(s.length, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
}

// The shortcut itself, through the event queue of the app only, sent to whatever has the keyboard. The key comes up
// 80 ms later, as under a finger.
static void press(CGKeyCode code, CGEventFlags flags) {
    void (^post)(BOOL) = ^(BOOL down) {
        CGEventRef e = CGEventCreateKeyboardEvent(NULL, code, down); CGEventSetFlags(e, flags);
        [NSApp postEvent:[NSEvent eventWithCGEvent:e] atStart:NO]; CFRelease(e);
    };
    post(YES); after(0.08, ^{ post(NO); });
}

typedef void (^Action)(void);
static void run(NSArray<NSArray *> *steps, NSUInteger i) {
    if (i == steps.count) { fprintf(out, "DONE\n"); fflush(out); exit(0); }
    [order setString:@""];
    ((Action)steps[i][1])();
    after(steps[i].count > 2 ? [steps[i][2] doubleValue] : 0.6, ^{ report(steps[i][0]); run(steps, i + 1); });
}

// The window never becomes key, so it says that it is. Find, Replace and the sidebar all ask.
static void pretendKey(void) {
    method_setImplementation(class_getInstanceMethod(NSApp.class, @selector(keyWindow)), imp_implementationWithBlock(^NSWindow *(id app) { return window; }));
    Method k = class_getInstanceMethod(NSWindow.class, @selector(isKeyWindow)); BOOL (*real)(id, SEL) = (void *)method_getImplementation(k);
    method_setImplementation(k, imp_implementationWithBlock(^BOOL(NSWindow *x) { return x == window || real(x, @selector(isKeyWindow)); }));
}
static void watchSelections(void) {
    Method m = class_getInstanceMethod(NSTextLayoutManager.class, @selector(setTextSelections:));
    void (*real)(id, SEL, NSArray *) = (void *)method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(NSTextLayoutManager *lm, NSArray<NSTextSelection *> *all) {
        if (lm != layout()) [order appendString:@"f"];
        else {
            NSString *stack = [NSThread.callStackSymbols componentsJoinedByString:@"\n"];
            BOOL inUpdate = [stack containsString:@"updateRepresented"], jump = [stack containsString:@"performNavigation"];
            [order appendString:jump ? (inUpdate ? @"J" : @"D") : inUpdate ? @"R" : @"o"];
        }
        real(lm, @selector(setTextSelections:), all);
    }));
}

static void begin(void) {
    for (NSWindow *x in NSApp.windows) { window = x; if (editor()) break; window = nil; }
    if (!window) fail(@"no editor");
    // Above the person's windows, also beside a full-screen app, nearly transparent and without the mouse or the keyboard.
    window.collectionBehavior = (window.collectionBehavior & ~(NSWindowCollectionBehaviorFullScreenPrimary | NSWindowCollectionBehaviorFullScreenNone | NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorManaged))
        | NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    window.ignoresMouseEvents = YES; window.level = NSFloatingWindowLevel; [window orderFrontRegardless];
    pretendKey();
    // Walk the caret into the middle of the post with the editor's own commands.
    [window makeFirstResponder:editor()];
    [editor() doCommandBySelector:@selector(moveToBeginningOfDocument:)];
    for (int i = 0; i < 3000 && editor().selectedRange.location < 5000; i++) [editor() doCommandBySelector:@selector(moveDown:)];
    [editor() doCommandBySelector:@selector(moveToEndOfParagraph:)];
    order = [NSMutableString string]; watchSelections(); report(@"start");

    Action nextMatch = ^{ menu(@"Find Next"); };
    // Zhuyin after a jump: symbols, then the characters, then Return. The next key shows where the caret went.
    NSArray *zhuyin = @[ @[@"compose ㄘㄜ", ^{ compose(@"ㄘㄜ"); }], @[@"compose 測試", ^{ compose(@"測試"); }], @[@"commit 測試", ^{ [editor() insertText:@"測試" replacementRange:NSMakeRange(NSNotFound, 0)]; }],
                         @[@"type 吧", ^{ [editor() insertText:@"吧" replacementRange:NSMakeRange(NSNotFound, 0)]; }] ];
    if ([@(getenv("JUMP_MODE")) isEqual:@"find"]) {
        Action enter = ^{ [fieldEditor(findField) doCommandBySelector:@selector(insertNewline:)]; };
        Action replace = ^{ NSButton *b = control(NSButton.class, @"plainsong.editorFind.replace"); if (!b.enabled) fail(@"Replace is disabled"); [b performClick:nil]; };
        run([@[ @[@"⌘F", ^{ menu(@"Find and Replace…"); }], @[@"type 寫", ^{ type(findField, @"寫"); }], @[@"type 作", ^{ type(findField, @"作"); }],
                @[@"Return", enter], @[@"Return", enter], @[@"⌘G", nextMatch], @[@"⌘G", nextMatch], @[@"⇧⌘G", ^{ menu(@"Find Previous"); }],
                @[@"type a replacement", ^{ type(@"plainsong.editorFind.replacementField", @"換字"); }], @[@"Replace", replace], @[@"Replace", replace], @[@"Replace", replace],
                @[@"Escape", ^{ [fieldEditor(findField) doCommandBySelector:@selector(cancelOperation:)]; }], @[@"⌘G, bar closed", nextMatch], @[@"⌘G, bar closed", nextMatch]
             ] arrayByAddingObjectsFromArray:zhuyin], 0);
        return;
    }
    if ([@(getenv("JUMP_MODE")) isEqual:@"focus"]) {
        // Which has the keyboard, is the bar open, and does the command come from the menu or as a key?
        Action key = ^{ press(5, kCGEventFlagMaskCommand); }, back = ^{ press(5, kCGEventFlagMaskCommand | kCGEventFlagMaskShift); };
        run(@[ @[@"⌘F", ^{ menu(@"Find…"); }], @[@"type 寫作", ^{ type(findField, query); }],
               @[@"field, open, menu ⌘G", nextMatch], @[@"field, open, key ⌘G", key], @[@"field, open, key ⌘G", key], @[@"field, open, key ⇧⌘G", back],
               @[@"focus the editor", ^{ [window makeFirstResponder:editor()]; }],
               @[@"editor, open, menu ⌘G", nextMatch], @[@"editor, open, menu ⌘G", nextMatch], @[@"editor, open, key ⌘G", key], @[@"editor, open, key ⌘G", key], @[@"editor, open, key ⇧⌘G", back],
               @[@"Escape", ^{ [fieldEditor(findField) doCommandBySelector:@selector(cancelOperation:)]; }],
               @[@"editor, closed, menu ⌘G", nextMatch], @[@"editor, closed, key ⌘G", key], @[@"editor, closed, key ⌘G", key], @[@"editor, closed, key ⇧⌘G", back] ], 0);
        return;
    }
    // Result rows: the heading of the first file, its matches, the heading of the second file and as many matches. Some launches
    // have two more rows above them, so count from the end.
    NSInteger inFirst = matches(text(), query).count;
    void (^result)(NSInteger) = ^(NSInteger row) { click(rows() - 2 * (inFirst + 1) + row); };
    run([@[ @[@"⇧⌘F", ^{ menu(@"Toggle Workspace Search"); }], @[@"type 寫作", ^{ type(searchField, query); }, @2],
            @[@"click result 5", ^{ fprintf(out, "ROWS|%ld|matches in the first file %ld\n", (long)rows(), (long)inFirst); result(5); }],
            @[@"click result 9", ^{ result(9); }], @[@"↓ Return", ^{ results(@selector(moveDown:)); results(@selector(insertNewline:)); }],
            @[@"click result 2 of the other file", ^{ result(inFirst + 1 + 2); }, @1], @[@"click result 7 of the other file", ^{ result(inFirst + 1 + 7); }],
            @[@"click result 3 of the first file", ^{ result(3); }, @1],
            @[@"Escape", ^{ results(@selector(cancelOperation:)); }], @[@"Escape", ^{ [fieldEditor(searchField) doCommandBySelector:@selector(cancelOperation:)]; }]
         ] arrayByAddingObjectsFromArray:zhuyin], 0);
}

__attribute__((constructor)) static void start(void) {
    if (!getenv("JUMP_OUT")) return;
    out = fopen(getenv("JUMP_OUT"), "w"); setlinebuf(out); query = @"寫作";
    // The person at this Mac should not see or click the test window.
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidUpdateNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        NSWindow *w = n.object; if (fabs(w.alphaValue - 0.02) > 0.001) { w.alphaValue = 0.02; w.ignoresMouseEvents = YES; }
    }];
    BOOL folder = getenv("JUMP_FOLDER") != NULL;
    if (folder) after(1.5, ^{ [NSApp.delegate application:NSApp openURLs:@[[NSURL fileURLWithPath:@(getenv("JUMP_FOLDER")) isDirectory:YES]]]; });
    after(folder ? 4 : 2.5, ^{ begin(); });
}
