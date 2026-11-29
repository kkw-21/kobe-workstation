import AppKit
import SwiftUI

struct AccessorySupport: View {
  @State private var message = ""
  @State private var busy = false
  private func install() async {
    guard !busy,
      let script = Bundle.main.url(
        forResource: "install-accessories", withExtension: "command", subdirectory: "Accessories")
    else { return }
    busy = true
    defer { busy = false }
    do {
      let result = try await Task.detached { () throws -> String in
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: bytes, as: UTF8.self).trimmingCharacters(
          in: .whitespacesAndNewlines)
        if process.terminationStatus != 0 { throw ConsoleError(output.isEmpty ? "安装失败" : output) }
        return output
      }.value
      message = result
    } catch { message = error.localizedDescription }
  }
  private func openPrivacy(_ pane: String) {
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)
    {
      NSWorkspace.shared.open(url)
    }
  }
  var body: some View {
    Section("本机外设服务") {
      Button("安装或更新本机外设服务") { Task { await install() } }.disabled(busy)
      Text("映射保存在这台 Mac。直接连接的设备由本机服务处理；首次使用时请按 macOS 提示授予输入监控和辅助功能权限。").font(.caption)
        .foregroundStyle(.secondary)
      HStack {
        Button("辅助功能…") { openPrivacy("Accessibility") }
        Button("输入监控…") { openPrivacy("ListenEvent") }
        Button("在 Finder 中显示服务") {
          let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support")
          let binaries = ["KobeWorkstation/MouseBridge", "VN11Bridge/VN11BridgeRuntime"].map {
            base.appendingPathComponent($0)
          }
          NSWorkspace.shared.activateFileViewerSelecting(
            binaries.filter { FileManager.default.fileExists(atPath: $0.path) })
        }
      }
      if !message.isEmpty { Text(message).font(.caption).textSelection(.enabled) }
    }
  }
}
