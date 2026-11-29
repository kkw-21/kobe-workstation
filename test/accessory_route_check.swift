import Foundation

@main
struct AccessoryRouteCheck {
    static func main() {
        var starbase = PeerConfig()
        starbase.accessoriesOnly = true
        starbase.secret = UUID().uuidString
        var marina = starbase
        marina.secret = UUID().uuidString
        peerChannel = 1
        let message = peerEncode(type: "evt", body: "back:tap:1000", config: starbase).text
        precondition(peerDecode(message, config: starbase)?.body == "back:tap:1000")
        precondition(peerDecode(message, config: marina) == nil)
        precondition(accessoryButtonAllowed("back", channel: 1))
        precondition(accessoryButtonAllowed("mode_shift_tap", channel: 1))
        precondition(!accessoryButtonAllowed("left", channel: 1))
        precondition(!accessoryButtonAllowed("right", channel: 1))
        peerChannel = 0
        precondition(peerDecode(message, config: starbase) == nil)
        precondition(accessoryButtonAllowed("right", channel: 0))
        precondition(!accessoryButtonAllowed("back", channel: 0))
        print("Per-device buttons and per-host, per-channel authentication passed")
    }
}
