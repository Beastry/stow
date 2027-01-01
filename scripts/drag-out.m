// Drags everything in Stow's list to where `check-release-build.py` (`dragging`) says, without the pointer.
//
// Loaded into a copy of a finished Stow (DYLD_INSERT_LIBRARIES), so that older versions can be checked as well. It takes
// the list's own promises, as AppKit does when a drag begins, and has them kept as AppKit does when it ends.
// STOW_DRAG_OUT has a line for each item: the path it's promised at, a tab, and a ticket that lets a sandboxed app
// write there. Finder gives the same with a drop, and no more: nothing else in that folder is open to Stow.

#import <AppKit/AppKit.h>

extern long long sandbox_extension_consume(const char *ticket);

static void say(NSString *text) {
    printf("release-run %s\n", text.UTF8String);
    fflush(stdout);
}

static NSOutlineView *listIn(NSView *view) {
    if ([view isKindOfClass:NSOutlineView.class] && [NSStringFromClass([((NSOutlineView *)view).dataSource class]) containsString:@"DragSource"]) return (NSOutlineView *)view;
    for (NSView *inside in view.subviews) {
        NSOutlineView *list = listIn(inside);
        if (list) return list;
    }
    return nil;
}

static NSArray *promises(void) {
    NSMutableArray *found = NSMutableArray.array;
    for (NSWindow *window in NSApp.windows) {
        NSOutlineView *list = window.isVisible ? listIn(window.contentView) : nil;
        for (NSInteger row = 0; row < list.numberOfRows; row++) {
            id promise = [(id)list.dataSource outlineView:list pasteboardWriterForItem:[list itemAtRow:row]];
            if (promise) [found addObject:promise];
        }
    }
    return found;
}

static void dragOut(NSDictionary<NSString *, NSArray *> *places, int tries) {
    static NSArray<NSFilePromiseProvider *> *dragged; // Kept until the end, as a pasteboard would.
    dragged = promises();
    if (dragged.count < places.count) {
        if (tries == 0) { say(@"stuck the list has nothing to drag"); exit(0); }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ dragOut(places, tries - 1); });
        return;
    }
    __block NSUInteger left = dragged.count;
    for (NSFilePromiseProvider *promise in dragged) {
        NSString *name = [promise.delegate filePromiseProvider:promise fileNameForType:promise.fileType];
        NSArray *place = places[name.precomposedStringWithCanonicalMapping];
        if (!place || sandbox_extension_consume([place[1] UTF8String]) < 0) { say([@"stuck no way to drop " stringByAppendingString:name]); exit(0); }
        [promise.delegate filePromiseProvider:promise writePromiseToURL:[NSURL fileURLWithPath:place[0]] completionHandler:^(NSError *error) {
            say(error ? [NSString stringWithFormat:@"stuck %@ wasn't dropped: %@", name, error.localizedDescription] : [@"dropped " stringByAppendingString:name]);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (--left > 0) return;
                say(@"exited");
                // The check still reads how much this process has written.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ exit(0); });
            });
        }];
    }
}

__attribute__((constructor)) static void start(void) {
    const char *given = getenv("STOW_DRAG_OUT");
    if (!given) return;
    unsetenv("DYLD_INSERT_LIBRARIES"); // Not for the engine.
    NSMutableDictionary *places = NSMutableDictionary.dictionary;
    for (NSString *line in [@(given) componentsSeparatedByString:@"\n"]) {
        NSArray *place = [line componentsSeparatedByString:@"\t"];
        if (place.count == 2) places[[place[0] lastPathComponent].precomposedStringWithCanonicalMapping] = place;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ dragOut(places, 750); });
}
