// Loopback check of the "desk" exchange: test/desk_link.sh runs one copy as the
// receiver and one as the sender, each with its own peer.conf.
import AppKit

let installDir = NSTemporaryDirectory()
peerChannel = 2
_ = NSApplication.shared
deskRefresh()

if CommandLine.arguments.contains("serve") {
    peerDeskProvider = { deskEncoded() }
    peerLinkStart { _, _ in }
    RunLoop.main.run()
}

func fail(_ message: String) -> Never {
    print("FAIL: \(message)")
    exit(1)
}

// "report": what the sender's menu does each round, against the board address
// in peer.conf (the test points it at a recorder).
if CommandLine.arguments.contains("report") {
    deskReport(askPeer: true)
    deskReport(askPeer: true)   // unchanged readings are not posted again
    exit(0)
}

guard let reply = PeerSender.shared.request(type: "desk", body: "-", attempts: 3) else { fail("no answer to desk") }
guard let data = Data(base64Encoded: reply),
      let desk = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let machine = desk["machine"] as? String, !machine.isEmpty,
      let displays = desk["displays"] as? [[String: Any]], !displays.isEmpty else { fail("answer is not a desk reading") }
let spaces = displays.reduce(0) { $0 + (($1["spaces"] as? [[String: Any]])?.count ?? 0) }
guard spaces > 0 else { fail("no desktops in the reading") }
// The reading must match what this process reads itself (same Mac).
guard reply == deskEncoded() else { fail("answer differs from a local reading") }
// A request type nobody answers must come back empty, not hang or crash.
guard PeerSender.shared.request(type: "nope", body: "-") == nil else { fail("unknown request was answered") }
// And the link still works after that miss.
guard PeerSender.shared.request(type: "ping", body: "-") != nil else { fail("ping failed after an unanswered request") }
print("PASS: \(machine), \(displays.count) displays, \(spaces) desktops, \(reply.count) bytes on the wire")
