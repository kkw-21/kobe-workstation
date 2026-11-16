// WorkstationPeer: check the cross-Mac link without touching the remote.
//
//   WorkstationPeer probe                      once a second: who has the mouse
//   WorkstationPeer send <button> [phase] [ms] send one press to the other Mac

import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "probe":
    peerProbeLoop()
case "send":
    peerSendOnce(Array(arguments.dropFirst()))
default:
    print("usage: WorkstationPeer probe | send <button> [tap|down|up] [idle_ms]")
    exit(64)
}
