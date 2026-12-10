import AppKit
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

enum SpacePixels {
    // ScreenCaptureKit calls can stall indefinitely (a window closing mid-capture, a WindowServer hiccup). One stalled
    // read used to keep the live map's read in flight for the rest of the app's life, so previews froze and vanished on
    // the next redraw. Every call is bounded; a late result is dropped.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }
    private struct Box<T>: @unchecked Sendable { let value: T? }
    static func bounded<T>(_ seconds: Double, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        let result: Box<T> = await withCheckedContinuation { continuation in
            let once = Once()
            Task { let value = try? await work(); if once.claim() { continuation.resume(returning:Box(value:value)) } }
            Task { try? await Task.sleep(nanoseconds:UInt64(seconds*1_000_000_000)); if once.claim() { continuation.resume(returning:Box(value:nil)) } }
        }
        return result.value
    }

    // The live map asks about every 0.9 s. Capturing every window of every desktop one after another took ~1.5 s, so
    // the loop never rested and WindowServer stayed busy. Now:
    //   - windows are captured in parallel;
    //   - a window on a desktop nobody is looking at is reused for up to `idleRefresh` seconds while its frame and
    //     title are unchanged (its pixels cannot change much off screen);
    //   - a desktop whose inputs are unchanged is not composed or JPEG-encoded again;
    //   - the caller sends a picture to the page only when its version changed.
    static let idleRefresh: TimeInterval = 15
    private struct Shot { let signature: String; let image: CGImage; let at: TimeInterval }
    private struct Frame { let fingerprint: String; let image: String; let version: Int; let status: String }
    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var shots: [String:Shot] = [:]   // "<window id>@<width>"
        var frames: [String:Frame] = [:] // "<space key>@<width>"
        var version = 0
    }
    private static let store = Store()
    private struct Request: @unchecked Sendable { let key: String; let window: SCWindow; let size: CGSize; let signature: String }

    /// Fills `image` (base64 JPEG) and `version` for each desktop. `image` is left out when `sent` already holds that
    /// version for the desktop, unless the desktop is the one being inspected.
    static func attach(to inventory: [String:SpaceInventory.Space], detail: String?, sent: [String:Int] = [:]) async -> [String:SpaceInventory.Space] {
        var result = inventory
        guard CGPreflightScreenCaptureAccess() else {
            for key in inventory.keys { result[key]?.status = "需要为菜板开启屏幕录制权限" }
            return result
        }
        guard let content = await bounded(4,{ try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:false) }) else {
            for key in inventory.keys { result[key]?.status = "窗口列表读取失败或超时" }
            return result
        }
        let backgrounds = await DesktopBackdrop.sources()
        let aerials = DesktopBackdrop.AerialSelection()
        let sources = Dictionary(content.windows.map { ($0.windowID,$0) }, uniquingKeysWith: { a,_ in a })
        let now = ProcessInfo.processInfo.systemUptime

        // Work out which window pictures are stale, then take them all at once.
        func width(_ key:String) -> Int { key == detail ? 1440 : 480 }
        func box(_ tile:SpaceInventory.Tile,_ space:SpaceInventory.Space,_ w:Int,_ h:Int) -> CGRect {
            let scale = CGFloat(w)/space.frame.width
            return CGRect(x:(tile.bounds.minX-space.frame.minX)*scale,y:CGFloat(h)-(tile.bounds.maxY-space.frame.minY)*scale,
                          width:tile.bounds.width*scale,height:tile.bounds.height*scale)
        }
        var wanted: [Request] = []
        var seen = Set<String>()
        store.lock.withLock {
        for (key,space) in inventory {
            let w = width(key), h = max(1,Int(Double(w)*space.frame.height/space.frame.width))
            for tile in space.windows {
                guard let window = sources[tile.id] else { continue }
                let shotKey = "\(tile.id)@\(w)"
                guard seen.insert(shotKey).inserted else { continue }
                let signature = "\(tile.bounds)|\(tile.title ?? "")"
                if let old = store.shots[shotKey], old.signature == signature,
                   !space.active && key != detail, now - old.at < idleRefresh { continue }
                let b = box(tile,space,w,h)
                let factor = min(1,1800/max(b.width,b.height,1))
                wanted.append(Request(key:shotKey,window:window,size:CGSize(width:max(2,b.width*factor),height:max(2,b.height*factor)),signature:signature))
            }
        }
        }
        let taken: [(Request,CGImage?)] = await withTaskGroup(of:(Request,CGImage?).self) { group in
            for request in wanted {
                group.addTask {
                    let config = SCStreamConfiguration()
                    config.width = Int(request.size.width)
                    config.height = Int(request.size.height)
                    config.showsCursor = false
                    config.ignoreShadowsSingleWindow = true
                    let filter = SCContentFilter(desktopIndependentWindow:request.window)
                    // bounded() returns on its own, so a stalled capture cannot hold the group open.
                    let image = await bounded(2,{ try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config) })
                    return (request,image ?? SpaceInventory.lastFrame(of:request.window.windowID))
                }
            }
            var all: [(Request,CGImage?)] = []
            for await item in group { all.append(item) }
            return all
        }
        let shots: [String:Shot] = store.lock.withLock {
            for (request,image) in taken {
                if let image { store.shots[request.key] = Shot(signature:request.signature,image:image,at:now) }
                else { store.shots[request.key] = nil }
            }
            // Forget pictures of windows that no longer exist.
            store.shots = store.shots.filter { seen.contains($0.key) }
            return store.shots
        }

        for (key,space) in inventory {
            let w = width(key), h = max(1,Int(Double(w)*space.frame.height/space.frame.width))
            let backdrop = aerials.url(space:key,display:space.displayID) ?? backgrounds.first { $0.frame == space.frame }?.url
            let parts = space.windows.map { tile -> String in
                let shot = shots["\(tile.id)@\(w)"]
                return "\(tile.id):\(tile.bounds):\(shot?.at ?? -1)"
            }
            let fingerprint = "\(w)x\(h)|\(backdrop?.path ?? "-")|" + parts.joined(separator:",")
            let frameKey = "\(key)@\(w)"
            let cached = store.lock.withLock { store.frames[frameKey] }
            var frame = cached
            if cached?.fingerprint != fingerprint {
                guard let canvas = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { continue }
                DesktopBackdrop.draw(in:canvas,size:CGSize(width:w,height:h),url:backdrop)
                var drawn = 0
                for tile in space.windows {
                    let b = box(tile,space,w,h)
                    if let shot = shots["\(tile.id)@\(w)"] { canvas.draw(shot.image,in:b); drawn += 1 }
                    else { canvas.setFillColor(gray:0.26,alpha:1); canvas.fill(b) }
                }
                let status = space.windows.isEmpty ? "空桌面" : "窗口画面 \(drawn)/\(space.windows.count)"
                guard let image = canvas.makeImage() else { continue }
                let data = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(data,UTType.jpeg.identifier as CFString,1,nil) else { continue }
                CGImageDestinationAddImage(dest,image,[kCGImageDestinationLossyCompressionQuality:0.82] as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { continue }
                let encoded = "data:image/jpeg;base64,"+(data as Data).base64EncodedString()
                frame = store.lock.withLock {
                    // Identical pixels keep their version, so the page is not sent the same picture again.
                    let version: Int
                    if let cached, cached.image == encoded { version = cached.version } else { store.version += 1; version = store.version }
                    let made = Frame(fingerprint:fingerprint,image:encoded,version:version,status:status)
                    store.frames[frameKey] = made
                    return made
                }
            }
            guard let frame else { continue }
            result[key]?.status = frame.status
            result[key]?.version = frame.version
            if sent[key] != frame.version || key == detail { result[key]?.image = frame.image }
        }
        let live = Set(inventory.keys.flatMap { ["\($0)@480","\($0)@1440"] })
        store.lock.withLock { store.frames = store.frames.filter { live.contains($0.key) } }
        return result
    }
}
