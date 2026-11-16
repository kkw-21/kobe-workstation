// WorkstationPeer: check the cross-Mac link without touching a device.
//
//   WorkstationPeer probe                      once a second: who has the mouse
//   WorkstationPeer send <button> [phase] [ms] send one press to the other Mac
//
// Add --mouse before the command to use the mouse-button channel instead of
// the VN11 remote channel.

import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
var arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--mouse" {
    peerChannel = 1
    arguments.removeFirst()
}
switch arguments.first {
case "probe":
    peerProbeLoop()
case "send":
    peerSendOnce(Array(arguments.dropFirst()))
default:
    print("usage: WorkstationPeer [--mouse] probe | send <button> [tap|down|up] [idle_ms]")
    exit(64)
}
