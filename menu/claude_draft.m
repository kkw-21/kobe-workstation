// Route Claude Desktop's empty backing window before the Code draft is presented.
// Claude may already have a blank window or allocate one while handling the menu.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

extern int CGSMainConnectionID(void);
extern CGError CGSWindowIsOrderedIn(int connection, CGWindowID window, uint8_t *ordered);
extern CFArrayRef CGSCopySpacesForWindows(int connection, int mask, CFArrayRef windows);

@interface NSObject (BoardWindowPlacement)
- (instancetype)initWithWindows:(NSArray<NSNumber *> *)windows spaceID:(uint64_t)space;
- (void)performWithWMBridgeDelegate;
@end

static NSArray<NSDictionary *> *claudeWindows(pid_t pid) {
    NSArray *records = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
    NSMutableArray *windows = [NSMutableArray array];
    for (NSDictionary *record in records) {
        if ([record[(id)kCGWindowOwnerPID] intValue] != pid || [record[(id)kCGWindowLayer] intValue] != 0) continue;
        CGRect frame;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)record[(id)kCGWindowBounds], &frame)) continue;
        if (frame.size.width >= 400 && frame.size.height >= 320) [windows addObject:record];
    }
    return windows;
}

static BOOL isNotPresented(NSDictionary *record) {
    if ([record[(id)kCGWindowIsOnscreen] boolValue]) return NO;
    uint8_t ordered = 1;
    CGWindowID wid = [record[(id)kCGWindowNumber] unsignedIntValue];
    return CGSWindowIsOrderedIn(CGSMainConnectionID(), wid, &ordered) == kCGErrorSuccess && !ordered;
}

static BOOL assignedTo(NSNumber *wid, uint64_t space) {
    NSArray *spaces = CFBridgingRelease(CGSCopySpacesForWindows(CGSMainConnectionID(), 7, (__bridge CFArrayRef)@[wid]));
    return [spaces isEqual:@[@(space)]];
}

static BOOL frameOnDisplay(NSDictionary *record, CGRect screen) {
    CGRect frame;
    return CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)record[(id)kCGWindowBounds], &frame) &&
           CGRectContainsPoint(screen, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)));
}

// Returns the new window ID, zero if placement could not be verified, or a
// negative result for an unavailable placement API, menu failure or permission.
int64_t boardOpenClaudeDraft(pid_t pid, uint64_t space, CGDirectDisplayID display,
                             AXUIElementRef item, CFArrayRef accessibleWindows, CFArrayRef newSessionTitles) {
    Class operation = NSClassFromString(@"SLSBridgedMoveWindowsToManagedSpaceOperation");
    if (![operation instancesRespondToSelector:@selector(initWithWindows:spaceID:)] ||
        ![operation instancesRespondToSelector:@selector(performWithWMBridgeDelegate)]) return -1;
    if (!CGPreflightScreenCaptureAccess()) return -3; // WindowServer redacts other apps' titles.
    CGRect screen = CGDisplayBounds(display);
    NSMutableSet *existing = [NSMutableSet setWithArray:(__bridge NSArray *)accessibleWindows];
    NSMutableDictionary<NSNumber *, NSNumber *> *requests = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSNumber *> *firstPlacement = [NSMutableDictionary dictionary];
    NSArray *titles = (__bridge NSArray *)newSessionTitles;
    NSArray *initial = claudeWindows(pid);
    for (NSDictionary *record in initial) {
        if (![record[(id)kCGWindowName] isEqual:@""] || !isNotPresented(record)) [existing addObject:record[(id)kCGWindowNumber]];
    }
    void (^prepare)(NSDictionary *) = ^(NSDictionary *record) {
        NSNumber *wid = record[(id)kCGWindowNumber];
        NSString *title = record[(id)kCGWindowName];
        if ([existing containsObject:wid] || firstPlacement[wid] || !title) return;
        // On a fresh allocation the renderer may set its draft title before
        // WindowServer shows it. Existing titled windows were excluded above.
        if (title.length && ![titles containsObject:title.lowercaseString]) return;
        double now = NSProcessInfo.processInfo.systemUptime;
        NSNumber *last = requests[wid];
        if (last && (now - last.doubleValue < 0.012 || (assignedTo(wid,space) && frameOnDisplay(record, screen)))) return;
        if (!isNotPresented(record)) return;
        id command = [[operation alloc] initWithWindows:@[wid] spaceID:space];
        [command performWithWMBridgeDelegate];
        requests[wid] = @(now);
    };
    for (NSDictionary *record in initial) prepare(record);
    // Finish reserving the idle pool before asking Claude to consume it.
    double reservationDeadline = NSProcessInfo.processInfo.systemUptime + 0.6;
    for (NSNumber *wid in requests.allKeys) {
        while (!assignedTo(wid, space)) {
            if (NSProcessInfo.processInfo.systemUptime >= reservationDeadline) return 0;
            [NSThread sleepForTimeInterval:0.003];
        }
    }

    // AXPress is synchronous IPC. Watch WindowServer during the call as well as
    // afterwards, so even the first, unpooled allocation is seen while hidden.
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block AXError press = kAXErrorSuccess;
    CFRetain(item);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        press = AXUIElementPerformAction(item, kAXPressAction);
        CFRelease(item);
        dispatch_semaphore_signal(finished);
    });
    double deadline = NSProcessInfo.processInfo.systemUptime + 4;
    BOOL replied = NO;
    while (NSProcessInfo.processInfo.systemUptime < deadline) {
        @autoreleasepool {
            if (!replied) replied = dispatch_semaphore_wait(finished, DISPATCH_TIME_NOW) == 0;
            for (NSDictionary *record in claudeWindows(pid)) {
                NSNumber *wid = record[(id)kCGWindowNumber];
                if ([existing containsObject:wid]) continue;
                if (![record[(id)kCGWindowIsOnscreen] boolValue]) {
                    prepare(record);
                    continue;
                }
                // A live session is verification-only. Never reposition it.
                BOOL onTarget = assignedTo(wid, space) && frameOnDisplay(record, screen);
                if (!firstPlacement[wid]) firstPlacement[wid] = @(onTarget);
                NSString *title = record[(id)kCGWindowName];
                if (title && [titles containsObject:title.lowercaseString]) {
                    return onTarget && firstPlacement[wid].boolValue ? wid.longLongValue : 0;
                }
            }
            if (replied && press != kAXErrorSuccess && press != kAXErrorCannotComplete) return -2;
            [NSThread sleepForTimeInterval:0.001];
        }
    }
    return 0;
}
