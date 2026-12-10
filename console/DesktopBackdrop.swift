import AppKit
import ImageIO

enum DesktopBackdrop {
    private static let cache: NSCache<NSString,CGImage> = {
        let items = NSCache<NSString,CGImage>()
        items.countLimit = 12
        return items
    }()

    // Aerial wallpapers can report DefaultDesktop.heic through NSWorkspace.
    // Resolve the selected asset once per inventory, before loading any thumbnails.
    struct AerialSelection {
        private typealias Record = [String:Any]
        private let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper")
        private let store: [String:Any]
        init() {
            let data = try? Data(contentsOf:root.appendingPathComponent("Store/Index.plist"))
            store = data.flatMap { try? PropertyListSerialization.propertyList(from:$0,format:nil) as? Record } ?? [:]
        }
        func url(space:String, display:String) -> URL? {
            let scope = (store["Spaces"] as? [String:Record])?[space]
            let candidates = [(scope?["Displays"] as? [String:Record])?[display],
                              scope?["Default"] as? Record,scope,
                              (store["Displays"] as? [String:Record])?[display],
                              store["AllSpacesAndDisplays"] as? Record]
            for case let record? in candidates {
                guard let desktop = (record["Desktop"] ?? record["Linked"]) as? Record,
                      let content = desktop["Content"] as? Record else { continue }
                guard let choices = content["Choices"] as? [Record], choices.count == 1,
                      choices[0]["Provider"] as? String == "com.apple.wallpaper.choice.aerials",
                      let data = choices[0]["Configuration"] as? Data,
                      let config = try? PropertyListSerialization.propertyList(from:data,format:nil) as? Record,
                      let id = config["assetID"] as? String, let uuid = UUID(uuidString:id) else { return nil }
                let preview = root.appendingPathComponent("aerials/thumbnails")
                    .appendingPathComponent(uuid.uuidString).appendingPathExtension("png")
                return FileManager.default.isReadableFile(atPath:preview.path) ? preview : nil
            }
            return nil
        }
    }

    @MainActor static func sources() -> [(frame:CGRect,url:URL)] {
        var result: [(frame:CGRect,url:URL)] = []
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let url = NSWorkspace.shared.desktopImageURL(for:screen) else { continue }
            result.append((CGDisplayBounds(number.uint32Value),url))
        }
        return result
    }

    static func draw(in canvas: CGContext, size: CGSize, url: URL?) {
        let area = CGRect(origin:.zero,size:size)
        if let url, let image = thumbnail(url, limit:Int(max(size.width,size.height))) {
            let scale = max(size.width/CGFloat(image.width),size.height/CGFloat(image.height))
            let w = CGFloat(image.width)*scale, h = CGFloat(image.height)*scale
            canvas.draw(image,in:CGRect(x:(size.width-w)/2,y:(size.height-h)/2,width:w,height:h))
            return
        }
        let colors: [CGFloat] = [0.20,0.33,0.29,1, 0.64,0.72,0.56,1]
        if let gradient = CGGradient(colorSpace:CGColorSpaceCreateDeviceRGB(),colorComponents:colors,locations:[0,1],count:2) {
            canvas.drawLinearGradient(gradient,start:area.origin,end:CGPoint(x:area.maxX,y:area.maxY),options:[])
        }
    }

    private static func thumbnail(_ url:URL, limit:Int) -> CGImage? {
        let modified = (try? url.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate
        let key = "\(url.path)|\(modified?.timeIntervalSince1970 ?? 0)|\(limit)" as NSString
        if let image = cache.object(forKey:key) { return image }
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:limit,
                kCGImageSourceShouldCacheImmediately:true
              ] as CFDictionary) else { return nil }
        cache.setObject(image,forKey:key)
        return image
    }
}
