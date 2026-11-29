// Compile alongside shared/actions.swift and shared/accessory_profile.swift.
// The two bridge executables can then read the generated profiles without posting input.
import Foundation

@main
struct AccessoryProfileCheck {
  static func main() throws {
    guard CommandLine.arguments.count == 4 else { exit(64) }
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let mouseFile = directory.appendingPathComponent("mouse.conf")
    let remoteFile = directory.appendingPathComponent("buttons.conf")
    let mouseAction = CommandLine.arguments[2]
    let remoteAction = CommandLine.arguments[3]
    let mouse = AccessoryProfile.mouse
    let remote = AccessoryProfile.vn11
    let seed =
      "# existing device\ndpi.b042 = 1900\nback = cmd+f18 -> key:cmd+c\nhaptic_tap = view:desktops\n"
    try mouse.save(mouseAction, for: "back", at: mouseFile, seed: seed)
    try mouse.save("none", for: "haptic", at: mouseFile)
    try mouse.save("key:left", for: "back_left", at: mouseFile)
    var text = try String(contentsOf: mouseFile, encoding: .utf8)
    precondition(text.contains("# existing device\ndpi.b042 = 1900"))
    precondition(text.contains("back = cmd+f18 -> " + mouseAction))
    precondition(text.contains("haptic_tap = none"))
    precondition(mouse.value(for: "haptic", at: mouseFile) == "none")
    try remote.save("none", for: "ok", at: remoteFile)
    try remote.save(nil, for: "ok", at: remoteFile)
    precondition(remote.value(for: "ok", at: remoteFile) == nil)
    try remote.save(remoteAction, for: "right", at: remoteFile)
    precondition(remote.value(for: "right", at: remoteFile) == remoteAction)
    do {
      try mouse.save("key:cmd+bogus", for: "back", at: mouseFile)
      fatalError("Invalid shortcut accepted")
    } catch let error as POSIXError where error.code == .EINVAL {}
    text = try String(contentsOf: mouseFile, encoding: .utf8)
    precondition(text.contains("back = cmd+f18 -> " + mouseAction))
  }
}
