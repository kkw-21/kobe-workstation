import SwiftUI
import WebKit

enum BoardSection: String, CaseIterable, Identifiable {
    case overview, todos, layout, inputs, ink
    var id: Self { self }
    var title: String {
        switch self {
        case .overview: return "总览"
        case .todos: return "每日待办"
        case .layout: return "桌面布局"
        case .inputs: return "输入设备"
        case .ink: return "TRMNL 墨水屏"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "rectangle.grid.2x2"
        case .todos: return "checklist"
        case .layout: return "rectangle.3.group"
        case .inputs: return "keyboard"
        case .ink: return "display"
        }
    }
}

struct BoardPanel: View {
    let panel: String
    var device: Device? = nil
    @State private var failure: String?
    @State private var reload = 0
    var body: some View {
        ZStack {
            EmbeddedBoard(panel:panel,device:device,failure:$failure).id(reload)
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

private struct EmbeddedBoard: NSViewRepresentable {
    let panel: String
    let device: Device?
    @Binding var failure: String?
    func makeCoordinator() -> Coordinator { Coordinator(failure:$failure) }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let values = ["panel":panel,"device":device?.rawValue ?? ""]
        let json = String(decoding:(try? JSONEncoder().encode(values)) ?? Data("{}".utf8),as:UTF8.self)
        let script = "if(location.origin==='http://127.0.0.1:4317'){window.workstationConsole=" + json + ";}"
        configuration.userContentController.addUserScript(WKUserScript(source:script,injectionTime:.atDocumentStart,forMainFrameOnly:true))
        let web = WKWebView(frame:.zero,configuration:configuration)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsMagnification = true
        let url = panel == "todos" ? Services.dashboard.appendingPathComponent("todos") : Services.dashboard
        web.load(URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12))
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {}
    static func dismantleNSView(_ web: WKWebView,coordinator:Coordinator) {
        web.navigationDelegate=nil; web.uiDelegate=nil; web.stopLoading()
    }
    @MainActor final class Coordinator: NSObject,WKNavigationDelegate,WKUIDelegate {
        @Binding var failure: String?
        var loginFlow = false
        init(failure:Binding<String?>) { _failure=failure }
        func webView(_ view:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void) {
            guard let url=action.request.url else { decisionHandler(.cancel); return }
            let local = ["127.0.0.1","localhost"].contains(url.host ?? "")
            let board = local && url.scheme == "http" && url.port == 4317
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
    }
}
