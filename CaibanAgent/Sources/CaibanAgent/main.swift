// CaibanAgent
//   CaibanAgent                         run (launchd starts it this way)
//   CaibanAgent --self-test [socket]    initialise every module read-only, print one JSON line, exit
//   CaibanAgent --dry-run [socket]      the same
//   CaibanAgent --check-binding mouse|vn11 <button>
//   CaibanAgent --pulse <n>             play one haptic pattern on the mouse, to feel it
//   CaibanAgent --version
import CaibanAgentKit
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case nil:
    Agent.shared.run()
case "--self-test", "--dry-run":
    var socket = arguments.dropFirst().first
    if socket == "--socket" { socket = arguments.dropFirst(2).first }
    exit(Agent.shared.selfTest(socket: socket))
case "--version":
    print(AgentVersion.string)
case "--check-binding":
    guard arguments.count == 3, let binding = AgentTools.binding(device: arguments[1], button: arguments[2]) else { exit(64) }
    print(binding)
case "--pulse":
    exit(AgentTools.pulse(arguments.dropFirst().first))
default:
    print("usage: CaibanAgent [--self-test [socket] | --dry-run [socket] | --check-binding mouse|vn11 <button> | --pulse <n> | --version]")
    exit(64)
}
