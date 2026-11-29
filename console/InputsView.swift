import SwiftUI
import AppKit

struct InputsView: View {
    @State private var local: [String:String] = [:]
    @State private var peer: [String:String] = [:]
    @State private var updated: Date?
    @State private var okMode = "typeless"
    @State private var feedback = ""
    @State private var pattern = 0
    private var modeFile: URL { home.appendingPathComponent(".config/vn11-bridge/ok_mode") }
    @State private var mapping = ""
    @State private var remoteState = "等待服务上报"
    @State private var hasAccessoryPeers = false
    @State private var mouseRoute = ""
    @State private var vn11Route = ""
    @State private var pointerHost = "等待上报"
    @State private var now = Date()
    private let home=FileManager.default.homeDirectoryForCurrentUser
    private var config:URL { home.appendingPathComponent(".config/kobe-workstation/mouse.conf") }
    private var fresh:Bool { updated.map{ now.timeIntervalSince($0) < 30 } ?? false }
    private func reload() {
        now = Date()
        let directory = config.deletingLastPathComponent()
        let peers = (try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("accessory-peers").path)) ?? []
        hasAccessoryPeers = peers.contains { $0.hasSuffix(".conf") }
        func lastRoute(_ file: String) -> String {
            (try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "等待按键"
        }
        mouseRoute = lastRoute("last-mouse-route")
        vn11Route = lastRoute("last-vn11-route")
        let status = home.appendingPathComponent("Library/Application Support/VN11Bridge/vn11_bridge.status")
        let lines = ((try? String(contentsOf:status,encoding:.utf8)) ?? "").components(separatedBy:.newlines)
        let device = lines.first { $0.hasPrefix("device=") }.map { String($0.dropFirst(7)) }
        let pid = lines.first { $0.hasPrefix("pid=") }.flatMap { Int32($0.dropFirst(4)) }
        if let pid, pid > 0, kill(pid, 0) == 0 {
            switch device {
            case "connected": remoteState = "已连接"
            case "missing", "disconnected": remoteState = "等待连接本机 VN11"
            case "none": remoteState = "对端接收模式"
            default: remoteState = "服务已启动，等待设备状态"
            }
        } else { remoteState = "等待服务上报" }
        let saved=(try? String(contentsOf:modeFile,encoding:.utf8))?.trimmingCharacters(in:.whitespacesAndNewlines)
        okMode = saved == "codex" ? "codex" : "typeless"
        let file=home.appendingPathComponent("Library/Application Support/KobeWorkstation/menu.status")
        let report=(try? String(contentsOf:file,encoding:.utf8)) ?? ""
        func fields(_ prefix:String) -> [String:String] {
            guard let line=report.components(separatedBy:.newlines).first(where:{$0.hasPrefix(prefix)}) else { return [:] }
            var components=URLComponents()
            components.percentEncodedQuery=String(line.dropFirst(prefix.count)).components(separatedBy:" ").first
            return (components.queryItems ?? []).reduce(into:[:]) { $0[$1.name]=$1.value }
        }
        local=fields("local "); peer=fields("peer ")
        let peerLine=report.components(separatedBy:.newlines).first(where:{$0.hasPrefix("peer ")})
        let age=peerLine?.components(separatedBy:" age_ms=").last.flatMap(Int.init)
        if let a=age,a>=0,a<30000,let here=Int(local["i"] ?? ""),let there=Int(peer["i"] ?? "") {
            pointerHost=(there+a < here ? peer["n"] : local["n"]) ?? "等待上报"
        } else { pointerHost="等待上报" }
        updated=(try? file.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate
        let contents=(try? String(contentsOf:config,encoding:.utf8)) ?? ""
        mapping=contents.components(separatedBy:.newlines).filter { line in
            let trimmed=line.trimmingCharacters(in:.whitespaces)
            return !trimmed.hasPrefix("#") && trimmed.contains("=")
        }.joined(separator:"\n")
    }
    private func value(_ key:String) -> String {
        guard fresh, let name=local[key],!name.isEmpty else { return "等待桥上报" }
        return name
    }
    private func saveMode(_ mode:String) {
        do {
            try FileManager.default.createDirectory(at:modeFile.deletingLastPathComponent(),withIntermediateDirectories:true)
            try (mode+"\n").write(to:modeFile,atomically:true,encoding:.utf8)
            okMode=mode; feedback=""
        } catch { feedback=error.localizedDescription }
    }
    private func testHaptic() {
        let proc=Process()
        proc.executableURL=home.appendingPathComponent("Library/Application Support/KobeWorkstation/MouseBridge")
        proc.arguments=["--pulse",String(pattern)]
        proc.standardOutput=FileHandle.nullDevice
        proc.standardError=FileHandle.nullDevice
        proc.terminationHandler = { finished in
            let code=finished.terminationStatus
            Task { @MainActor in feedback=code == 0 ? "触感测试已发送" : "触感测试未完成（退出码 \(code)）" }
        }
        do { try proc.run() } catch { feedback=error.localizedDescription }
    }
    private func editMapping() {
        guard let editor=NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.apple.TextEdit") else { return }
        NSWorkspace.shared.open([config],withApplicationAt:editor,configuration:NSWorkspace.OpenConfiguration(),completionHandler:nil)
    }
    var body: some View {
        Form {
            AccessorySupport()
            Section("外设连接") {
                LabeledContent("本机 VN11", value: remoteState)
                if hasAccessoryPeers {
                    LabeledContent("最近一次罗技按键", value: mouseRoute)
                    LabeledContent("最近一次 VN11 按键", value: vn11Route)
                }
                if fresh {
                LabeledContent("物理连接主机",value:value("n"))
                LabeledContent("键盘",value:value("k"))
                LabeledContent("鼠标",value:value("m"))
                LabeledContent("VN11 桥",value:value("v"))
                LabeledContent("鼠标桥",value:value("b"))
                if !hasAccessoryPeers { LabeledContent("跟随指针的输入目标（最近上报）",value:fresh ? pointerHost : "等待上报") }
                if fresh,let name=peer["n"],!name.isEmpty { LabeledContent("已配置的对端",value:name) }
                if let updated { LabeledContent("最近上报",value:updated.formatted(date:.abbreviated,time:.standard)) }
            }
            }
            Section("VN11") {
                AccessoryEditor(.vn11)
                Picker("OK 键的默认行为",selection:Binding(get:{okMode},set:saveMode)) {
                    Text("Typeless · Right Control").tag("typeless")
                    Text("Codex · Control + Q").tag("codex")
                }
            }
            Section("Logitech MX Master 4 SE") {
                AccessoryEditor(.mouse)
                HStack {
                    Picker("触感模式",selection:$pattern) {
                        ForEach(Array(0...14)+[27],id:\.self) { n in Text(String(n)).tag(n) }
                    }
                    Button("测试触感",action:testHaptic).disabled(!FileManager.default.isExecutableFile(atPath:home.appendingPathComponent("Library/Application Support/KobeWorkstation/MouseBridge").path))
                }
                if !mapping.isEmpty { Text(mapping).font(.system(.caption,design:.monospaced)).textSelection(.enabled) }
                Button("编辑现有映射…",action:editMapping).disabled(!FileManager.default.fileExists(atPath:config.path))
            }
            if !feedback.isEmpty { Text(feedback).foregroundStyle(.secondary) }
            Button("蓝牙设置…") { NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.BluetoothSettings")!) }
        }.formStyle(.grouped).task {
            while !Task.isCancelled { reload(); try? await Task.sleep(for:.seconds(3)) }
        }
    }
}
