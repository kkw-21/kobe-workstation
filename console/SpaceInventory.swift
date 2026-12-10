import Foundation
import CoreGraphics
import ApplicationServices

// Read-only WindowServer membership calls already used by the menu bridge.
// Resolve at runtime so an OS change can disable the live map independently.
enum SpaceInventory {
    private static let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func symbol<T>(_ name: String, _: T.Type) -> T? {
        guard let library, let address = dlsym(library, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }
    private typealias Connection = @convention(c) () -> Int32
    private typealias Displays = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias Membership = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private static let connection = symbol("SLSMainConnectionID", Connection.self)
    private static let displays = symbol("SLSCopyManagedDisplaySpaces", Displays.self)
    private static let membership = symbol("SLSCopySpacesForWindows", Membership.self)
    private typealias HardwareCapture = @convention(c) (Int32, UnsafePointer<CGWindowID>, Int32, UInt32) -> Unmanaged<CFArray>?
    private static let hardwareCapture = symbol("SLSHWCaptureWindowList", HardwareCapture.self)

    /// The picture WindowServer last composed for a window. ScreenCaptureKit refuses a full-screen window whose Space
    /// is off screen (error -3811), so a full-screen app showed as a grey block until its Space was visited.
    /// Needs the same screen recording grant as ScreenCaptureKit.
    static func lastFrame(of window: CGWindowID) -> CGImage? {
        guard let connection, let hardwareCapture else { return nil }
        var id = window
        // 0x0800: ignore the clip of the Space it is on; 0x0200: points, not pixels (the tile is far smaller).
        guard let images = hardwareCapture(connection(),&id,1,0x0800 | 0x0200)?.takeRetainedValue() as [AnyObject]?,
              let first = images.first, CFGetTypeID(first) == CGImage.typeID else { return nil }
        return (first as! CGImage)
    }

    struct Tile: Codable {
        var id: CGWindowID
        var bounds: CGRect
        var app: String
        var title: String?
        var x, y, w, h: Int // thousandths of the logical display bounds
    }
    struct Space: Codable {
        var frame: CGRect
        var displayID: String = ""
        var status: String?
        var image: String?
        var version: Int?
        var active: Bool
        var windows: [Tile] = []
    }
    static func read() -> [String: Space]? {
        guard let connection, let displays, let membership else { return nil }
        let cid = connection()
        guard let groups = displays(cid)?.takeRetainedValue() as? [[String:Any]],
              let windows = CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],0) as? [[String:Any]] else { return nil }
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0,nil,&count) == .success else { return nil }
        var ids = [CGDirectDisplayID](repeating:0,count:Int(count))
        guard CGGetActiveDisplayList(count,&ids,&count) == .success else { return nil }
        var screens: [String:CGRect] = ["Main":CGDisplayBounds(CGMainDisplayID())]
        for id in ids.prefix(Int(count)) {
            if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
                screens[CFUUIDCreateString(nil,uuid) as String] = CGDisplayBounds(id)
            }
        }
        var target: [UInt64:(String,CGRect)] = [:]
        var result: [String:Space] = [:]
        for group in groups {
            guard let display = group["Display Identifier"] as? String, let frame = screens[display],
                  let spaces = group["Spaces"] as? [[String:Any]] else { continue }
            let current = (group["Current Space"] as? [String:Any])?["ManagedSpaceID"] as? UInt64
            for space in spaces {
                guard let id = space["ManagedSpaceID"] as? UInt64 else { continue }
                let uuid = space["uuid"] as? String ?? ""
                let key = uuid.isEmpty ? "managed-\(id)" : uuid
                target[id] = (key,frame)
                result[key] = Space(frame:frame,displayID:display,active: id == current)
            }
        }
        for window in windows.reversed() {
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let id = window[kCGWindowNumber as String] as? NSNumber,
                  let owner = window[kCGWindowOwnerName as String] as? String,
                  let box = window[kCGWindowBounds as String] as? [String:Any],
                  let bounds = CGRect(dictionaryRepresentation:box as CFDictionary),
                  bounds.width > 1, bounds.height > 1,
                  let members = membership(cid,7,[id] as CFArray)?.takeRetainedValue() as? [UInt64] else { continue }
            for member in members {
                guard let (key,frame) = target[member] else { continue }
                let rect = bounds.intersection(frame)
                guard !rect.isEmpty else { continue }
                result[key]?.windows.append(Tile(id:id.uint32Value,bounds:bounds,app:owner,title:window[kCGWindowName as String] as? String,
                    x:Int(1000*(rect.minX-frame.minX)/frame.width),y:Int(1000*(rect.minY-frame.minY)/frame.height),
                    w:Int(1000*rect.width/frame.width),h:Int(1000*rect.height/frame.height)))
            }
        }
        return result
    }
}
