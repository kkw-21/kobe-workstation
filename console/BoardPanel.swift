import SwiftUI
import WebKit
import UniformTypeIdentifiers

enum BoardSection: String, CaseIterable, Identifiable {
    case overview, todos, layout, letterRooms, inputs, ink
    var id: Self { self }
    /// The two pages the workstation is for. They stay in the sidebar; everything else is a tool.
    static let home: [BoardSection] = [.layout, .letterRooms]
    static let tools: [BoardSection] = [.inputs, .ink]
    /// Pages that bring their own top bar, so the window adds no title above them.
    var ownsHeader: Bool { self == .layout || self == .letterRooms }
    var title: String {
        switch self {
        case .overview: return "总览"
        case .todos: return "每日待办"
        case .layout: return "桌面布局"
        case .letterRooms: return "Letter Rooms"
        case .inputs: return "输入设备"
        case .ink: return "TRMNL 墨水屏"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "rectangle.grid.2x2"
        case .todos: return "checklist"
        case .layout: return "rectangle.3.group"
        case .letterRooms: return "envelope.open"
        case .inputs: return "keyboard"
        case .ink: return "display"
        }
    }
    /// The sidebar page a board address belongs to. A link between these pages changes the sidebar instead of the
    /// page inside the current panel, so the sidebar always names what is shown.
    static func owning(_ url: URL) -> BoardSection? {
        if url.path == "" || url.path == "/" { return .layout }
        if url.path == "/letter-rooms" || url.path.hasPrefix("/letter-rooms/") { return .letterRooms }
        if url.path == "/todos" { return .todos }
        return nil
    }
}

struct BoardPanel: View {
    let panel: String
    var device: Device? = nil
    /// Set by the main window: opens another sidebar page when this one links to it.
    var navigate: ((BoardSection) -> Void)? = nil
    @State private var failure: String?
    @State private var reload = 0
    var body: some View {
        ZStack {
            EmbeddedBoard(panel:panel,device:device,failure:$failure,navigate:navigate).id(reload)
            if let failure {
                ContentUnavailableView {
                    Label("看板暂时不可用",systemImage:"network.slash")
                } description: { Text(failure) } actions: {
                    Button("重新连接") { self.failure=nil; reload += 1 }
                }.background(Color(nsColor:.windowBackgroundColor))
            }
        }
    }
}

private final class FocusWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct EmbeddedBoard: NSViewRepresentable {
    let panel: String
    let device: Device?
    @Binding var failure: String?
    let navigate: ((BoardSection) -> Void)?
    func makeCoordinator() -> Coordinator { Coordinator(failure:$failure,panel:BoardSection(rawValue:panel),navigate:navigate) }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let isLayout = panel == "layout" || panel == "deskFull"
        if isLayout || panel == "focus" {
            configuration.userContentController.add(context.coordinator, name:"displayFocus")
        }
        if panel == "layout" || panel == "focus" { configuration.preferences.isElementFullscreenEnabled = true }
        if isLayout, let resource = Bundle.main.url(forResource:"LiveSpaceMap",withExtension:"js"),
           let script = try? String(contentsOf:resource,encoding:.utf8) {
            configuration.userContentController.addScriptMessageHandler(context.coordinator,contentWorld:.page,name:"spaceInventory")
            configuration.userContentController.addUserScript(WKUserScript(source:script,injectionTime:.atDocumentEnd,forMainFrameOnly:true))
            if CommandLine.arguments.contains("--layout-two"), !Coordinator.appliedLaunchMode {
                Coordinator.appliedLaunchMode = true
                configuration.userContentController.addUserScript(WKUserScript(source:"if(location.origin==='http://127.0.0.1:4317')localStorage.setItem('board.layoutMode','2')",injectionTime:.atDocumentStart,forMainFrameOnly:true))
            }
        }
        configuration.websiteDataStore = .default()
        let values = ["panel":isLayout ? "layout" : panel,"device":device?.rawValue ?? "",
                      "deskWindow":panel == "deskFull" ? "fullscreen" : "normal"]
        let json = String(decoding:(try? JSONEncoder().encode(values)) ?? Data("{}".utf8),as:UTF8.self)
        let script = "if(location.origin==='http://127.0.0.1:4317'){window.workstationConsole=" + json + ";}"
        configuration.userContentController.addUserScript(WKUserScript(source:script,injectionTime:.atDocumentStart,forMainFrameOnly:true))
        let web = WKWebView(frame:.zero,configuration:configuration)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsMagnification = true
        if isLayout { context.coordinator.observeSpaceChanges(web) }
        var url = panel == "todos" ? Services.dashboard.appendingPathComponent("todos")
            : panel == BoardSection.letterRooms.rawValue ? Services.dashboard.appendingPathComponent("letter-rooms") : Services.dashboard
        if panel == BoardSection.letterRooms.rawValue {
            // Opened from the live strip: straight to the room (or the public room) it named.
            if let hash = LiveStripRoute.pendingHash, var parts = URLComponents(url:url,resolvingAgainstBaseURL:false) {
                parts.fragment = hash; url = parts.url ?? url
            }
            LiveStripRoute.pendingHash = nil
            context.coordinator.observeStripRoute(web)
        }
        web.load(URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12))
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {}
    static func dismantleNSView(_ web: WKWebView,coordinator:Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName:"displayFocus")
        web.configuration.userContentController.removeScriptMessageHandler(forName:"spaceInventory",contentWorld:.page)
        coordinator.stopObserving()
        coordinator.focusWindow?.close()
        web.navigationDelegate=nil; web.uiDelegate=nil; web.stopLoading()
    }
    @MainActor final class Coordinator: NSObject,WKNavigationDelegate,WKUIDelegate,WKScriptMessageHandler,WKScriptMessageHandlerWithReply,NSWindowDelegate {
        static var appliedLaunchMode = false
        private var observer: NSObjectProtocol?
        private var readingSince: Date?
        // Picture version per desktop that this page already holds; unchanged pictures are not sent again.
        private var sentVersions: [String:Int] = [:]
        private static var askedForCapture = false
        func observeSpaceChanges(_ view: WKWebView) {
            observer = NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.activeSpaceDidChangeNotification,object:nil,queue:.main) { [weak view] _ in
                Task { @MainActor in
                    guard let view, view.window?.occlusionState.contains(.visible) == true, view.url?.absoluteString.hasPrefix("http://127.0.0.1:4317/") == true else { return }
                    view.evaluateJavaScript("window.dispatchEvent(new Event('native-space-change'));void 0")
                }
            }
        }
        func stopObserving() {
            if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            observer = nil
            if let stripObserver { NotificationCenter.default.removeObserver(stripObserver) }
            stripObserver = nil
        }
        private var stripObserver: NSObjectProtocol?
        /// The live strip names a room while this Letter Rooms page is already open: move the page there.
        func observeStripRoute(_ view: WKWebView) {
            stripObserver = NotificationCenter.default.addObserver(forName:LiveStripRoute.notification,object:nil,queue:.main) { [weak view] note in
                let hash = (note.object as? String) ?? ""
                guard let data = try? JSONEncoder().encode(hash), let literal = String(data:data,encoding:.utf8) else { return }
                Task { @MainActor in
                    guard let view, view.url?.absoluteString.hasPrefix("http://127.0.0.1:4317/letter-rooms") == true else { return }
                    view.evaluateJavaScript("location.hash=" + literal + ";void 0")
                }
            }
        }
        func userContentController(_ controller: WKUserContentController,didReceive message: WKScriptMessage,replyHandler:@escaping (Any?,String?) -> Void) {
            let origin = message.frameInfo.securityOrigin
            guard message.frameInfo.isMainFrame, origin.protocol == "http", origin.host == "127.0.0.1", origin.port == 4317 else {
                replyHandler(nil,"Invalid origin"); return
            }
            // A read that has not answered in 20 s is abandoned rather than allowed to block every later read.
            if let since = readingSince, Date().timeIntervalSince(since) > 20 { readingSince = nil }
            guard readingSince == nil, message.webView?.window?.occlusionState.contains(.visible) == true else { replyHandler(false,nil); return }
            if !CGPreflightScreenCaptureAccess(), !Self.askedForCapture {
                Self.askedForCapture = true
                _ = CGRequestScreenCaptureAccess()
            }
            // Body: the inspected desktop as a string (older pages), or {detail, full}. `full` asks for every
            // picture again, e.g. after the page reloaded and lost the ones it had.
            let options = message.body as? [String:Any]
            let detail = options.map { $0["detail"] as? String } ?? message.body as? String
            if options?["full"] as? Bool == true || options == nil { sentVersions = [:] }
            let sent = sentVersions
            let started = Date()
            readingSince = started
            Task {
                let (data,versions) = await Task.detached(priority:.utility) { () -> (Data?,[String:Int]) in
                    guard let inventory = SpaceInventory.read() else { return (nil,sent) }
                    let frames = await SpacePixels.attach(to:inventory,detail:detail,sent:sent)
                    var versions: [String:Int] = [:]
                    for (key,space) in frames { if let version = space.version { versions[key] = version } }
                    return (try? JSONEncoder().encode(frames),versions)
                }.value
                if readingSince == started { readingSince = nil; if data != nil { sentVersions = versions } }
                let object = data.flatMap { try? JSONSerialization.jsonObject(with:$0) }
                replyHandler(object ?? NSNull(),nil)
            }
        }
        var focusWindow: NSWindow?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            let origin = message.frameInfo.securityOrigin
            guard message.frameInfo.isMainFrame, origin.protocol == "http", origin.host == "127.0.0.1", origin.port == 4317,
                  let owner = message.webView?.window, let action = message.body as? String else { return }
            if action == "exit", owner is FocusWindow { owner.close(); return }
            guard ["enter","desk-full"].contains(action), !(owner is FocusWindow) else { return }
            if let focusWindow { focusWindow.makeKeyAndOrderFront(nil); return }
            let target = action == "desk-full" ? owner.screen : NSScreen.screens.first(where:{ screen in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
                return CGDisplayIsBuiltin(number.uint32Value) != 0
            })
            guard let screen = target ?? owner.screen else { return }
            let window = FocusWindow(contentRect:screen.frame,styleMask:.borderless,backing:.buffered,defer:false)
            window.title = "菜板 · 屏幕总览"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.level = .mainMenu + 1
            window.collectionBehavior.insert(.fullScreenAuxiliary)
            window.contentView = NSHostingView(rootView:BoardPanel(panel:action == "desk-full" ? "deskFull" : "focus").ignoresSafeArea())
            window.setFrame(screen.frame,display:true)
            focusWindow = window
            window.makeKeyAndOrderFront(nil)
        }
        func windowWillClose(_ notification: Notification) { focusWindow = nil }
        @Binding var failure: String?
        var loginFlow = false
        let panel: BoardSection?
        let navigate: ((BoardSection) -> Void)?
        init(failure:Binding<String?>,panel:BoardSection? = nil,navigate:((BoardSection) -> Void)? = nil) {
            _failure=failure; self.panel=panel; self.navigate=navigate
        }
        func webView(_ view:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void) {
            guard let url=action.request.url else { decisionHandler(.cancel); return }
            let local = ["127.0.0.1","localhost"].contains(url.host ?? "")
            let board = local && url.scheme == "http" && url.port == 4317
            // Letter Rooms' back arrow and the board's Letter Rooms tile lead to the other sidebar page. Opening it
            // inside this panel would leave the sidebar on the old page, so the sidebar moves instead.
            if board, let panel, let navigate, action.targetFrame?.isMainFrame != false,
               let owner = BoardSection.owning(url), owner != panel, BoardSection.home.contains(owner) {
                decisionHandler(.cancel)
                DispatchQueue.main.async { navigate(owner) }
                return
            }
            let echo = local && url.scheme == "http" && url.port == 3001
            if echo { loginFlow=true }
            if board && url.path == "/api/echo/callback" { loginFlow=false }
            if board || echo || (loginFlow && url.scheme == "https") {
                if action.targetFrame == nil {
                    decisionHandler(.cancel); view.load(action.request); return
                }
                decisionHandler(.allow); return
            }
            if action.navigationType == .linkActivated && ["http","https"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        }
        func webView(_ view: WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error) {
            if (error as NSError).code != NSURLErrorCancelled { failure = error.localizedDescription }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failure="看板页面已停止响应。" }
        func webView(_ webView: WKWebView,runJavaScriptConfirmPanelWithMessage message:String,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping(Bool)->Void) {
            let alert=NSAlert(); alert.messageText=message; alert.addButton(withTitle:"确定"); alert.addButton(withTitle:"取消")
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
        func webView(_ webView: WKWebView,runJavaScriptAlertPanelWithMessage message:String,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping()->Void) {
            let alert=NSAlert(); alert.messageText=message; alert.runModal(); completionHandler()
        }
        // Letter Rooms: Kobe turns his camera on himself to be shown as in. Only the board's own page may ask, and
        // only for the camera; macOS still asks him once before any picture is taken.
        func webView(_ webView: WKWebView,requestMediaCapturePermissionFor origin:WKSecurityOrigin,initiatedByFrame frame:WKFrameInfo,type:WKMediaCaptureType,decisionHandler:@escaping(WKPermissionDecision)->Void) {
            let board = frame.isMainFrame && origin.protocol == "http" && origin.host == "127.0.0.1" && origin.port == 4317
            decisionHandler(board && type == .camera ? .grant : .deny)
        }
        // Choosing a picture to send into a test room.
        func webView(_ webView: WKWebView,runOpenPanelWith parameters:WKOpenPanelParameters,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping([URL]?)->Void) {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.jpeg,.png,.webP,.heic]
            let done: (NSApplication.ModalResponse) -> Void = { completionHandler($0 == .OK ? panel.urls : nil) }
            if let window = webView.window { panel.beginSheetModal(for:window,completionHandler:done) } else { done(panel.runModal()) }
        }
    }
}
