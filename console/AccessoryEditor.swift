import SwiftUI

struct AccessoryEditor: View {
  let profile: AccessoryProfile
  @State private var key: String
  @State private var action = ""
  @State private var custom = ""
  @State private var note = ""
  private let customID = "custom"
  init(_ profile: AccessoryProfile) {
    self.profile = profile
    _key = State(initialValue: profile == .mouse ? "back" : "ok")
  }
  private var defaultsText: String {
    guard profile == .mouse,
      let url = Bundle.main.url(
        forResource: "mouse.default", withExtension: "conf", subdirectory: "Accessories")
    else { return "" }
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
  }
  private func defaultValue() -> String? {
    guard profile == .mouse,
      let url = Bundle.main.url(
        forResource: "mouse.default", withExtension: "conf", subdirectory: "Accessories")
    else { return nil }
    return profile.value(for: key, at: url)
  }
  private func load() {
    note = ""
    custom = ""
    let value =
      profile.value(for: key)
      ?? (profile == .mouse && !FileManager.default.fileExists(atPath: profile.file.path)
        ? defaultValue() : nil)
    if let value, !AccessoryProfile.choices.contains(where: { $0.0 == value }) {
      action = customID
      custom = value
    } else {
      action = value ?? ""
    }
  }
  private func save() {
    let value =
      action == customID
      ? custom.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : action
    do {
      if action == customID && !AccessoryProfile.validAction(value) {
        throw ConsoleError("请输入有效快捷键，例如 key:cmd+shift+c。")
      }
      try profile.save(value.isEmpty ? defaultValue() : value, for: key, seed: defaultsText)
      load()
      note = "已保存到本机"
    } catch { note = error.localizedDescription }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      Picker("按键", selection: $key) { ForEach(profile.keys, id: \.0) { Text($0.1).tag($0.0) } }
      Picker("动作", selection: $action) {
        Text("使用默认行为").tag("")
        ForEach(AccessoryProfile.choices, id: \.0) { Text($0.1).tag($0.0) }
        Text("自定义快捷键").tag(customID)
      }
      if action == customID {
        TextField("例如 key:cmd+shift+c", text: $custom).textFieldStyle(.roundedBorder)
      }
      HStack {
        Button("保存映射", action: save)
        Text(note).font(.caption).foregroundStyle(.secondary)
      }
    }.onAppear(perform: load).onChange(of: key) { _, _ in load() }
  }
}
