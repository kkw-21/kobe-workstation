import AppKit
import SwiftUI

private struct LiveLayout: Decodable {
    struct Screen: Decodable {
        struct Space: Decodable {
            let id,uuid:String
            let ordinaryDesktop:Bool?
            let pending:Bool?
        }
        let machine:String
        let physicalId:String?
        let builtin,live,stale:Bool
        let spaces:[Space]
    }
    struct Machine: Decodable { let local:Bool }
    let machines:[String:Machine]
    let displays:[Screen]
}

struct LiveSlot: Identifiable {
    let machine,display,space,title:String
    var id:String { display+"/"+space }
}

@MainActor final class LiveDesktop: ObservableObject {
    @Published var slots:[LiveSlot]=[]
    @Published var choice=""
    @Published var message=""
    @Published var busy=false
    @Published var automatic:Bool {
        didSet { UserDefaults.standard.set(automatic,forKey:"live.autoOpen") }
    }
    @Published var controlStarbaseInViewer:Bool {
        didSet {UserDefaults.standard.set(controlStarbaseInViewer,forKey:"live.starbase.viewerControl")}
    }
    var showsInputChoice:Bool {host == .starbase}
    private var ticket=UUID()
    private var task:Task<Void,Never>?
    private var host:Device?
    init() {
        automatic=UserDefaults.standard.object(forKey:"live.autoOpen") as? Bool ?? true
        controlStarbaseInViewer=UserDefaults.standard.bool(forKey:"live.starbase.viewerControl")
    }
    static func supports(_ device:Device)->Bool { Device.current == .max && [.starbase,.marina].contains(device) }
    private func key(_ d:Device)->String { "live.slot."+d.rawValue }
    private func stored(_ d:Device)->String? { UserDefaults.standard.string(forKey:key(d)) }

    func leave() {
        task?.cancel(); ticket=UUID(); busy=false; host=nil; message=""; choice=""; slots=[]
    }
    func select(_ d:Device) {
        leave()
        guard Self.supports(d) else {return}
        host=d
        let token=ticket
        task=Task {
            do {
                let list=try await available()
                guard ticket==token else {return}
                slots=list
                if let saved=stored(d) {
                    if list.contains(where:{$0.id==saved}) {choice=saved}
                    else {message="绑定的屏幕或桌面已离线。请重新选择。"; return}
                } else if Set(list.map(\.display)).count==1 {
                    let index=d == .starbase ? 1 : 2
                    if list.indices.contains(index) { bind(list[index].id) }
                }
                if choice.isEmpty {message="请选择 M3 外接显示器上的普通桌面。";return}
                if automatic {open()}
            } catch {if ticket==token {message=error.localizedDescription}}
        }
    }
    func bind(_ id:String) {
        guard let d=host,slots.contains(where:{$0.id==id}) else {return}
        let other:Device=d == .starbase ? .marina : .starbase
        guard id != stored(other) else {message="这个桌面已绑定到 "+other.rawValue;return}
        choice=id; UserDefaults.standard.set(id,forKey:key(d));message=""
    }
    private func available() async throws -> [LiveSlot] {
        let (data,_)=try await URLSession.shared.data(from:Services.dashboard.appendingPathComponent("api/board"))
        let layout=try JSONDecoder().decode(LiveLayout.self,from:data)
        var names=[String:String]()
        for s in NSScreen.screens {
            if let n=s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,CGDisplayIsBuiltin(n.uint32Value)==0,
               let uuid=CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() {
                names[CFUUIDCreateString(nil,uuid) as String]="\(s.localizedName) · \(s.maximumFramesPerSecond) Hz"
            }
        }
        var list=[LiveSlot]()
        for display in layout.displays where layout.machines[display.machine]?.local==true && display.live && !display.stale && !display.builtin {
            guard let uuid=display.physicalId,let name=names[uuid] else {continue}
            for space in display.spaces where space.pending != true && space.ordinaryDesktop == true {
                list.append(LiveSlot(machine:display.machine,display:uuid,space:space.uuid,title:name+" · "+space.id))
            }
        }
        return list
    }
    private struct Reply:Decodable { let status:String?;let error:String?;let mode:String?;let host:String?;let display:String?;let space:String?;let input:String? }
    private func bridge(_ verb:String,_ d:Device,_ slot:LiveSlot) async throws -> Reply {
        let result=try await Task.detached(priority:.userInitiated) {
            let p=Process(),out=Pipe()
            p.executableURL=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Kobe Workstation.app/Contents/MacOS/KobeWorkstationMenu")
            p.arguments=["--board-space","local",slot.machine,slot.display,verb+"/"+d.rawValue+"/"+slot.space]
            p.standardInput=FileHandle.nullDevice; p.standardOutput=out;p.standardError=FileHandle.nullDevice
            try p.run()
            let data=out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus==0 else {throw ConsoleError("窗口桥未能完成请求。")}
            return try JSONDecoder().decode(Reply.self,from:data)
        }.value
        if let e=result.error, ["viewer-input-unavailable","viewer-input-unconfirmed"].contains(e) {
            throw ConsoleError("系统未确认键鼠模式。请显示屏幕共享工具栏，检查「控制屏幕」后重试。")
        }
        if let e=result.error { throw ConsoleError("桌面定位未完成（"+e+"）。请检查显示器、绑定和 Workstation 菜单桥。") }
        return result
    }
    func open() {
        guard let d=host,let slot=slots.first(where:{$0.id==choice}),!busy else {return}
        let token=UUID();ticket=token;busy=true;message="正在切换到 "+slot.title+"…"
        task=Task {
            defer { if ticket==token {busy=false} }
            do {
                var prep=try await bridge("live-prepare",d,slot)
                let handoff=ContinuousClock.now.advanced(by:.seconds(8))
                while prep.status=="closing" && ContinuousClock.now < handoff {
                    guard ticket==token else {return}
                    try await Task.sleep(for:.milliseconds(350))
                    guard ticket==token else {return}
                    prep=try await bridge("live-prepare",d,slot)
                }
                guard ticket==token else {return}
                if prep.status=="closing" {throw ConsoleError("请在系统屏幕共享中确认结束上一台的观看会话，再次打开实时桌面。")}
                if prep.status=="open" {
                    guard let host=d.hostname,let policy=LiveViewerPolicy(mini:d.rawValue),let url=URL(string:"vnc://"+(d == .starbase ? "dev-m5@" : "save-m5@")+host+"?"+policy.connectionQuery),NSWorkspace.shared.open(url) else {
                        throw ConsoleError("无法打开系统屏幕共享。")
                    }
                } else if prep.status != "existing" {throw ConsoleError("请更新本机 Workstation 窗口桥。")}
                message="正在等待 "+d.rawValue+" 的实时窗口；如有提示，请在屏幕共享中登录。"
                let end=ContinuousClock.now.advanced(by:.seconds(120))
                while ContinuousClock.now < end {
                    try Task.checkCancellation()
                    guard ticket==token else {return}
                    let control=d == .starbase && controlStarbaseInViewer
                    let r=try await bridge(control ? "live-place-control" : "live-place",d,slot)
                    guard ticket==token else {return}
                    if r.status=="placed" {
                        guard r.host==d.rawValue,r.display==slot.display,r.space==slot.space else { throw ConsoleError("收到的窗口位置与所选主机或桌面不符。") }
                        let mode = r.mode=="high-performance" ? "高性能连接" : r.mode=="standard" ? "标准连接 · 共享实体桌面" : "连接模式未确认"
                        if d == .starbase, r.input != (control ? "control" : "observe") {
                            throw ConsoleError("窗口桥尚未确认 Starbase 的键鼠模式，请更新窗口桥。")
                        }
                        let input=d == .starbase ? (control ? " · 共享窗口控制" : " · 仅观看，通用控制接管键鼠") : ""
                        message=d.rawValue+" · "+slot.title+" · "+mode+input; return
                    }
                    guard r.status=="placing" || r.status=="waiting" else {throw ConsoleError("窗口桥未确认实时会话。")}
                    try await Task.sleep(for:.milliseconds(500))
                }
                message="尚未确认窗口就位。请完成系统连接后点「打开实时桌面」重试。"
            } catch {if ticket==token {message=error.localizedDescription}}
        }
    }
}

struct LiveDesktopBar:View {
    @ObservedObject var live:LiveDesktop
    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Picker("外接屏桌面",selection:Binding(get:{live.choice},set:live.bind)) {
                    if live.choice.isEmpty {Text("请选择").tag("")}
                    ForEach(live.slots) {slot in Text(slot.title).tag(slot.id)}
                }.disabled(live.busy).frame(maxWidth:350)
                Button("打开实时桌面") {live.open()}.disabled(live.busy || live.choice.isEmpty)
            }
            if live.showsInputChoice {
                Picker("打开时的键鼠入口",selection:$live.controlStarbaseInViewer) {
                    Text("实体 Dell · 通用控制").tag(false)
                    Text("M3 共享窗口").tag(true)
                }.disabled(live.busy).frame(maxWidth:380,alignment:.leading)
            }
            Toggle("选择 mini 时自动打开实时桌面",isOn:$live.automatic).toggleStyle(.checkbox)
            if !live.message.isEmpty {Text(live.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)}
        }.padding(.horizontal,23).padding(.bottom,12)
    }
}
