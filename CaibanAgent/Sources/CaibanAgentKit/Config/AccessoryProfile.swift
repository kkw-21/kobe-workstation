// Moved unchanged from shared/accessory_profile.swift, plus `value(for:in:)`.
import Darwin
import Foundation

enum AccessoryProfile: String, CaseIterable {
  case mouse, vn11
  var keys: [(String, String)] {
    switch self {
    case .vn11:
      return [
        ("ok", "OK"), ("center_tap", "中心轻点"), ("left", "左键"), ("right", "右键"),
        ("right_double", "右键双击"), ("up", "上键"), ("up_double", "上键双击"), ("down", "下键"),
        ("down_double", "下键双击"), ("function", "Function"), ("function_double", "Function 双击"),
        ("shutter", "快门"), ("zoom_in", "放大"), ("zoom_out", "缩小"),
      ]
    case .mouse:
      let buttons = [
        ("back", "后侧键"), ("forward", "前侧键"), ("mode_shift", "滚轮模式键"), ("gesture", "拇指键"),
        ("middle", "中键"), ("haptic", "触感面板"),
      ]
      let phases = [("left", "左滑"), ("right", "右滑"), ("up", "上滑"), ("down", "下滑")]
      return buttons.map { ($0.0, $0.1 + " · 点按") }
        + buttons.flatMap { button in
          phases.map { (button.0 + "_" + $0.0, button.1 + " · " + $0.1) }
        }
    }
  }
  var file: URL {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return home.appendingPathComponent(
      self == .mouse ? ".config/kobe-workstation/mouse.conf" : ".config/vn11-bridge/buttons.conf")
  }
  static let choices = [
    ("none", "无动作"), ("key:cmd+c", "复制"), ("key:cmd+v", "粘贴"), ("key:cmd+z", "撤销"),
    ("key:cmd+n", "新建"), ("key:cmd+w", "关闭窗口"), ("key:return", "回车"), ("key:escape", "Escape"),
    ("key:delete", "退格"), ("key:left", "左方向键"), ("key:right", "右方向键"), ("oskey:ctrl+left", "上一个桌面"),
    ("oskey:ctrl+right", "下一个桌面"), ("view:desktops", "调度中心"), ("view:windows", "应用窗口"),
  ]
  static func validAction(_ action: String) -> Bool {
    if choices.contains(where: { $0.0 == action }) { return true }
    guard action.hasPrefix("key:") || action.hasPrefix("oskey:") else { return false }
    let combo = String(action.dropFirst(action.hasPrefix("oskey:") ? 6 : 4))
    guard combo.rangeOfCharacter(from: .newlines) == nil else { return false }
    let parts = combo.lowercased().components(separatedBy: "+")
    let modifiers = ["ctrl", "control", "cmd", "command", "opt", "option", "alt", "shift"]
    return parts.dropLast().allSatisfy { modifiers.contains($0) }
      && keyCodeTable[parts.last ?? ""] != nil
  }
  private static func pair(_ line: String) -> (key: String, value: String)? {
    let text = line.trimmingCharacters(in: .whitespaces)
    guard !text.hasPrefix("#"), let eq = text.firstIndex(of: "=") else { return nil }
    return (
      text[..<eq].trimmingCharacters(in: .whitespaces).lowercased(),
      text[text.index(after: eq)...].trimmingCharacters(in: .whitespaces)
    )
  }
  // The editor presents one tap per physical button. Older files can name that
  // tap either "back" or "back_tap"; keep the spelling the bridge already uses.
  private func storedKey(_ key: String, in text: String) -> String {
    guard self == .mouse,
      ["back", "forward", "mode_shift", "gesture", "middle", "haptic"].contains(key)
    else { return key }
    let tap = key + "_tap"
    return text.components(separatedBy: .newlines).contains { Self.pair($0)?.key == tap }
      ? tap : key
  }
  func value(for key: String, at url: URL? = nil) -> String? {
    guard let text = try? String(contentsOf: url ?? file, encoding: .utf8) else { return nil }
    return value(for: key, in: text)
  }
  /// The same lookup on text already in memory (the agent does not read the file per press).
  func value(for key: String, in text: String) -> String? {
    let stored = storedKey(key, in: text)
    guard
      let pair = text.components(separatedBy: .newlines).compactMap(Self.pair).first(where: {
        $0.key == stored
      })
    else { return nil }
    return pair.value.components(separatedBy: "->").last?.trimmingCharacters(in: .whitespaces)
  }
  func save(_ action: String?, for key: String, at url: URL? = nil, seed: String = "") throws {
    guard keys.contains(where: { $0.0 == key }), action.map(Self.validAction) ?? true else {
      throw POSIXError(.EINVAL)
    }
    let dest = url ?? file
    try FileManager.default.createDirectory(
      at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(dest.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(.EACCES) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EBUSY) }
    let text: String
    do { text = try String(contentsOf: dest, encoding: .utf8) } catch let e as NSError
      where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError
    { text = seed }
    let stored = storedKey(key, in: text)
    var found = false
    var lines = text.components(separatedBy: "\n").compactMap { line -> String? in
      guard let pair = Self.pair(line), pair.key == stored else { return line }
      guard !found, let action else { return nil }
      found = true
      let prefix =
        pair.value.range(of: "->").map { String(pair.value[..<$0.upperBound]) + " " } ?? ""
      return stored + " = " + prefix + action
    }
    if !found, let action {
      if lines.last == "" { lines.removeLast() }
      lines.append(stored + " = " + action)
    }
    if lines.last != "" { lines.append("") }
    try lines.joined(separator: "\n").write(to: dest, atomically: true, encoding: .utf8)
  }
}
