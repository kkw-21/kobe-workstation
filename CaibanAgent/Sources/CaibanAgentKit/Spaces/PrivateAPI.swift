import ApplicationServices
import CaibanObjC
import CoreGraphics
import Foundation

/// Every private WindowServer / HIServices entry point the agent uses, in one place and resolved
/// at run time. A symbol Apple removes turns into "unavailable" here instead of a launch failure
/// (the old targets bound them at link time with @_silgen_name, in four different files).
enum PrivateAPI {
    private static let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func symbol<T>(_ names: [String], _: T.Type) -> T? {
        for name in names {
            if let skylight, let address = dlsym(skylight, name) { return unsafeBitCast(address, to: T.self) }
            if let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) { return unsafeBitCast(address, to: T.self) }
        }
        return nil
    }
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias DisplaysFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias MembershipFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias AnimatingFn = @convention(c) (Int32, CFString) -> Bool
    private typealias AXWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let connectionFn = symbol(["SLSMainConnectionID", "CGSMainConnectionID"], ConnectionFn.self)
    private static let displaysFn = symbol(["SLSCopyManagedDisplaySpaces", "CGSCopyManagedDisplaySpaces"], DisplaysFn.self)
    private static let membershipFn = symbol(["SLSCopySpacesForWindows", "CGSCopySpacesForWindows"], MembershipFn.self)
    private static let animatingFn = symbol(["SLSManagedDisplayIsAnimating", "CGSManagedDisplayIsAnimating"], AnimatingFn.self)
    private static let axWindowFn = symbol(["_AXUIElementGetWindow"], AXWindowFn.self)

    /// Which entry points this macOS still has, for the self-test and the status report.
    static var availability: [String: Bool] {
        ["connection": connectionFn != nil, "managedDisplaySpaces": displaysFn != nil,
         "spacesForWindows": membershipFn != nil, "displayIsAnimating": animatingFn != nil,
         "axWindowID": axWindowFn != nil, "moveWindowToSpace": boardMoveWindowAvailable() == 1]
    }

    static func connection() -> Int32 { connectionFn?() ?? 0 }

    static func managedDisplaySpaces() -> [[String: Any]]? {
        guard let connectionFn, let displaysFn else { return nil }
        return displaysFn(connectionFn())?.takeRetainedValue() as? [[String: Any]]
    }

    /// The managed Space IDs the given windows are on (mask 7 = every kind of Space).
    static func spaces(forWindows windows: [NSNumber]) -> [NSNumber]? {
        guard let connectionFn, let membershipFn else { return nil }
        return membershipFn(connectionFn(), 7, windows as CFArray)?.takeRetainedValue() as? [NSNumber]
    }

    static func displayIsAnimating(_ display: String) -> Bool {
        guard let connectionFn, let animatingFn else { return false }
        return animatingFn(connectionFn(), display as CFString)
    }

    static func windowID(_ element: AXUIElement) -> CGWindowID? {
        guard let axWindowFn else { return nil }
        var id: CGWindowID = 0
        return axWindowFn(element, &id) == .success && id != 0 ? id : nil
    }

    static func moveWindow(_ window: UInt32, toSpace space: UInt64) { boardMoveWindow(window, space) }
}
