#import <Foundation/Foundation.h>

@interface NSObject (BoardSpaceOperation)
- (instancetype)initWithWindows:(NSArray<NSNumber *> *)windows spaceID:(uint64_t)space;
- (void)performWithWMBridgeDelegate;
@end

// Resolve the optional SkyLight operation at runtime on newer macOS.
void boardMoveWindow(uint32_t windowID, uint64_t spaceID) {
    Class cls = NSClassFromString(@"SLSBridgedMoveWindowsToManagedSpaceOperation");
    if (![cls instancesRespondToSelector:@selector(initWithWindows:spaceID:)] ||
        ![cls instancesRespondToSelector:@selector(performWithWMBridgeDelegate)]) return;
    id operation = [[cls alloc] initWithWindows:@[@(windowID)] spaceID:spaceID];
    [operation performWithWMBridgeDelegate];
}

// Read-only probe for the self-test: does this macOS still have the operation?
int boardMoveWindowAvailable(void) {
    Class cls = NSClassFromString(@"SLSBridgedMoveWindowsToManagedSpaceOperation");
    return [cls instancesRespondToSelector:@selector(initWithWindows:spaceID:)] &&
           [cls instancesRespondToSelector:@selector(performWithWMBridgeDelegate)];
}
