// Local-only viewer placement. The native Screen Sharing client owns the video stream.
import AppKit
import ApplicationServices

@_silgen_name("boardMoveWindow") private func liveMoveWindow(_ id: UInt32,_ space: UInt64)
@_silgen_name("_AXUIElementGetWindow") private func liveWindowNumber(_ element: AXUIElement,_ id: UnsafeMutablePointer<CGWindowID>) -> AXError
@_silgen_name("CGSMainConnectionID") private func liveConnection() -> Int32
@_silgen_name("CGSCopySpacesForWindows") private func liveWindowSpaces(_ c:Int32,_ mask:Int32,_ windows:CFArray) -> CFArray

enum LiveDesktopPlacement {
    private static var closingAt: [String:Date] = [:]
    private static func attr(_ e:AXUIElement,_ name:String) -> CFTypeRef? {
        var v:CFTypeRef?
        return AXUIElementCopyAttributeValue(e,name as CFString,&v) == .success ? v : nil
    }
    private static func children(_ e:AXUIElement)->[AXUIElement] { attr(e,"AXChildren") as? [AXUIElement] ?? [] }
    private static func window(_ host:String,_ app:AXUIElement)->AXUIElement? {
        let windows=attr(app,"AXWindows") as? [AXUIElement] ?? []
        return windows.first { w in
            let names=[host.lowercased(),host.lowercased()+".local"]
            let shared=children(w).first { attr($0,"AXRole") as? String == "AXSharedScreen" }
            guard let shared else { return false }
            let title=(attr(w,"AXTitle") as? String ?? "").lowercased()
            let target=(attr(shared,"AXTitle") as? String ?? "").lowercased()
            let document=(attr(w,"AXDocument") as? String).flatMap(URL.init(string:))
            let fileName=document?.deletingPathExtension().lastPathComponent.lowercased()
            return names.contains(title) || names.contains(target) ||
                (document?.isFileURL==true && document?.pathExtension=="vncloc" && names.contains(fileName ?? ""))
        }
    }
    private static func mode(_ window:AXUIElement)->String {
        func search(_ node:AXUIElement,_ depth:Int)->String? {
            let role=attr(node,"AXRole") as? String
            guard role != "AXSharedScreen",depth < 6 else { return nil }
            if attr(node,"AXHelp") as? String == "Dynamic Resolution" || attr(node,"AXDescription") as? String == "Dynamic Resolution" {
                if (attr(node,"AXEnabled") as? Bool)==true {return "high-performance"}
                if (attr(node,"AXDescription") as? String)?.localizedCaseInsensitiveContains("standard connection") == true {return "standard"}
            }
            for child in children(node) { if let result=search(child,depth+1){return result} }
            return nil
        }
        return search(window,0) ?? "unknown"
    }
    // Only inspect the local viewer chrome. The shared screen's contents belong to the remote user.
    private static func applyInputMode(_ view:AXUIElement,control:Bool)->String? {
        func state(_ el:AXUIElement)->Bool? {
            if let n=attr(el,"AXValue") as? NSNumber { return n.boolValue }
            if let s=attr(el,"AXValue") as? String,["0","1"].contains(s) {return s=="1"}
            return nil
        }
        func controlButton(_ el:AXUIElement,_ depth:Int)->AXUIElement? {
            guard depth<7,attr(el,"AXRole") as? String != "AXSharedScreen" else {return nil}
            let labels=[attr(el,"AXHelp") as? String,attr(el,"AXDescription") as? String,attr(el,"AXTitle") as? String]
            if labels.compactMap({$0}).contains(where:{["Control Screen","控制屏幕","控制螢幕"].contains($0)}) {return el}
            for child in children(el) { if let button=controlButton(child,depth+1) {return button} }
            return nil
        }
        let shared=children(view).first { attr($0,"AXRole") as? String == "AXSharedScreen" }
        let button=controlButton(view,0)
        func current()->Bool? { button.flatMap(state) ?? shared.flatMap(state) }
        if current()==control {return nil}
        guard current() != nil,let button,(attr(button,"AXEnabled") as? Bool) != false,
              AXUIElementPerformAction(button,kAXPressAction as CFString) == .success else {return "viewer-input-unavailable"}
        for _ in 0..<10 {
            if current()==control {return nil}
            Thread.sleep(forTimeInterval:0.06)
        }
        return "viewer-input-unconfirmed"
    }
    private static func target(_ display:String,_ uuid:String)->(NSScreen,UInt64)? {
        guard let screen=NSScreen.screens.first(where:{
            guard let num=$0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  CGDisplayIsBuiltin(num.uint32Value)==0,let cf=CGDisplayCreateUUIDFromDisplayID(num.uint32Value)?.takeRetainedValue() else {return false}
            return CFUUIDCreateString(nil,cf) as String == display
        }) else {return nil}
        let displays=deskRead()["displays"] as? [[String:Any]]
        guard let spaces=displays?.first(where:{ $0["uuid"] as? String == display })?["spaces"] as? [[String:Any]],
              let space=spaces.first(where:{ $0["uuid"] as? String == uuid && $0["fullscreen"] as? Bool == false }),
              let id=space["managedID"] as? NSNumber,id.uint64Value > 0 else {return nil}
        return (screen,id.uint64Value)
    }
    private static func select(_ display:String,_ space:String)->String {
        let answer=switchFromBoard("local",deskMachineName(),display,space)
        return answer["reading"] != nil ? "ok" : (answer["error"] as? String ?? "unconfirmed")
    }
    static func handle(_ display:String,_ command:String)->[String:Any]? {
        let parts=command.split(separator:"/").map(String.init)
        guard let verb=parts.first,["live-prepare","live-place","live-place-control"].contains(verb) else {return nil}
        guard parts.count==3,let desired=LiveViewerPolicy(mini:parts[1]),
              let (screen,managed)=target(display,parts[2]) else {return ["error":"binding-missing"]}
        guard AXIsProcessTrusted() else {return ["error":"accessibility"]}
        let host=parts[1]
        let app=NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.ScreenSharing").first
        let ax=app.map{AXUIElementCreateApplication($0.processIdentifier)}
        if let ax { AXUIElementSetMessagingTimeout(ax,1) }
        if verb=="live-prepare" {
            let switched=select(display,parts[2])
            guard switched=="ok" else {return ["error":switched]}
            if let ax {
                let existing = window(host,ax)
                if let old=existing {
                    let actual=mode(old)
                    if actual==desired.rawValue || actual=="unknown" { return ["status":"existing"] }
                    if closingAt[host].map({ Date().timeIntervalSince($0) > 8 }) ?? true {
                        guard let close=attr(old,"AXCloseButton"),
                              AXUIElementPerformAction(close as! AXUIElement,kAXPressAction as CFString) == .success
                        else {return ["error":"close-viewer"]}
                        closingAt[host]=Date()
                    }
                    return ["status":"closing"]
                }
            }
            closingAt[host]=nil
            return ["status":"open"]
        }
        guard let app,let ax,let view=window(host,ax) else {return ["status":"waiting"]}
        if desired == .physical, let error=applyInputMode(view,control:verb=="live-place-control") {
            return ["error":error]
        }
        var number:CGWindowID=0
        guard liveWindowNumber(view,&number) == .success,number>0 else {return ["error":"window-id"]}
        if (attr(view,"AXFullScreen") as? Bool)==true {
            AXUIElementSetAttributeValue(view,"AXFullScreen" as CFString,kCFBooleanFalse)
            return ["status":"placing"]
        }
        if (attr(view,"AXMinimized") as? Bool)==true {AXUIElementSetAttributeValue(view,"AXMinimized" as CFString,kCFBooleanFalse)}
        let original=screen.visibleFrame
        let mainHeight=CGDisplayBounds(CGMainDisplayID()).height
        let bounds=CGRect(x:original.minX,y:mainHeight-original.maxY,width:original.width,height:original.height)
        var pos=bounds.origin, size=bounds.size
        if let p=AXValueCreate(.cgPoint,&pos) {AXUIElementSetAttributeValue(view,kAXPositionAttribute as CFString,p)}
        if let s=AXValueCreate(.cgSize,&size) {AXUIElementSetAttributeValue(view,kAXSizeAttribute as CFString,s)}
        func belongs()->Bool { (liveWindowSpaces(liveConnection(),7,[NSNumber(value:number)] as CFArray) as? [NSNumber]) == [NSNumber(value:managed)] }
        if !belongs() {liveMoveWindow(number,managed)}
        guard belongs() else {return ["status":"placing"]}
        let current=select(display,parts[2])
        guard current=="ok" else {return ["error":current]}
        app.activate(options:[])
        AXUIElementSetAttributeValue(view,kAXMainAttribute as CFString,kCFBooleanTrue)
        AXUIElementPerformAction(view,kAXRaiseAction as CFString)
        guard let info=(CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]])?.first(where:{($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value==number}),
              let dict=info[kCGWindowBounds as String] as? NSDictionary,let rect=CGRect(dictionaryRepresentation:dict),
              bounds.contains(CGPoint(x:rect.midX,y:rect.midY)),belongs() else {return ["status":"placing"]}
        guard let focused=attr(ax,kAXFocusedWindowAttribute as String),CFEqual(focused,view) else {return ["status":"placing"]}
        closingAt[host]=nil
        return ["status":"placed","host":host,"window":number,"display":display,"space":parts[2],"mode":mode(view),"input":desired == .physical ? (verb=="live-place-control" ? "control" : "observe") : "system"]
    }
}
