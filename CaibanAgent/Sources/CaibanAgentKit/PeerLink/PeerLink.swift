// The link to the other Macs, all three channels in one place. In the old layout the remote
// bridge owned channel 0, the mouse bridge channel 1 and the menu channel 2, each with its own
// copy of the config, its own listener thread and its own pointer sampler.

import Foundation

public final class PeerLink {
    public let setup: PeerSetup
    public let bind: PeerBind
    public let enabled: Bool
    public let remoteRouter: AccessoryRouter
    public let mouseRouter: AccessoryRouter
    /// Channel 2 to the other Mac of peer.conf, when this Mac is the sender there.
    public let menuSender: PeerSender?
    private var receivers: [PeerReceiver] = []
    private let retryQueue = DispatchQueue(label: "caiban.peer.bind")
    private var statusTimer: DispatchSourceTimer?
    private let statusQueue = DispatchQueue(label: "caiban.peer.status")

    public init(setup: PeerSetup, settings: AgentSettings) {
        self.setup = setup
        bind = PeerBind.parse(settings.peerBind)
        enabled = settings.peerLink
        var accessory = setup.accessory
        var peers = setup.accessoryPeers
        var menu = setup.menu
        if !settings.peerLink {
            accessory.role = "off"; menu.role = "off"; peers = []
        }
        remoteRouter = AccessoryRouter(channel: PeerChannel.remote, config: accessory, peers: peers)
        mouseRouter = AccessoryRouter(channel: PeerChannel.mouse, config: accessory, peers: peers)
        menuSender = menu.role == "sender" && !menu.secret.isEmpty && !menu.peerHost.isEmpty
            ? PeerSender(config: menu, channel: PeerChannel.menu) : nil
    }

    /// The channels this Mac listens on, with the config each uses. Empty unless a role says receiver.
    public var listening: [(channel: UInt16, config: PeerConfig)] {
        guard enabled else { return [] }
        var result: [(UInt16, PeerConfig)] = []
        if setup.accessory.role == "receiver", !setup.accessory.secret.isEmpty {
            result.append((PeerChannel.remote, setup.accessory))
            result.append((PeerChannel.mouse, setup.accessory))
        }
        if setup.menu.role == "receiver", !setup.menu.secret.isEmpty {
            result.append((PeerChannel.menu, setup.menu))
        }
        return result
    }

    /// Starts the routers' ask loops (sender) and the listeners (receiver).
    public func start(handlers: [UInt16: PeerHandlers]) {
        guard enabled else { peerLog("peer link off (peer_link = off)"); return }
        remoteRouter.start()
        mouseRouter.start()
        if setup.accessory.role == "sender" {
            peerLog("sender: \(([setup.accessory.peerHost] + remoteRouter.targetNames).filter { !$0.isEmpty }.joined(separator: ", ")), activity=\(setup.accessory.activity)")
        }
        for (channel, config) in listening {
            let receiver = PeerReceiver(config: config, channel: channel, bind: bind, handlers: handlers[channel] ?? PeerHandlers())
            receivers.append(receiver)
            listen(receiver, delay: 1)
        }
        if !listening.isEmpty, bind == .loopback {
            peerLog("receiver is bound to loopback only: other Macs cannot reach it until peer_bind is set in agent.conf (see MIGRATION.md)")
        }
    }

    // The address may not exist yet (a VPN interface still coming up), or the previous owner of
    // the port may still be shutting down. Keep trying, less and less often.
    private func listen(_ receiver: PeerReceiver, delay: Double) {
        if receiver.start() {
            peerLog("receiver listening on UDP \(receiver.port) at \(receiver.bind.description), activity=\(receiver.config.activity)")
            return
        }
        peerLog("cannot bind UDP \(receiver.port) at \(receiver.bind.description) (\(String(cString: strerror(errno)))); trying again in \(Int(delay)) s")
        retryQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.listen(receiver, delay: min(delay * 2, 30))
        }
    }

    /// Sender on the menus' channel: every `interval` seconds, exchange status with the other Mac
    /// and fetch its desk reading. There is no way to be told: the other Mac only answers. This is
    /// the one network poll the agent keeps, and it only runs when peer.conf names a peer.
    public func startStatusExchange(interval: Double, local: @escaping () -> MacState,
                                    onPeer: @escaping (_ state: MacState?, _ rttMs: Int?, _ reading: [String: Any]?) -> Void,
                                    notchRelay: Bool) {
        guard enabled, let sender = menuSender, statusTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: statusQueue)
        timer.schedule(deadline: .now() + 1, repeating: max(3, interval), leeway: .milliseconds(250))
        timer.setEventHandler {
            let started = Date()
            guard let reply = sender.request(type: "stat", body: local().encoded), let peer = MacState(encoded: reply) else {
                onPeer(nil, nil, nil)
                return
            }
            let rtt = Int(Date().timeIntervalSince(started) * 1000)
            // A peer that sends no version is an older menu that never answers "desk".
            var reading: [String: Any]?
            if !peer.version.isEmpty, let text = sender.request(type: "desk", body: "-"), let data = Data(base64Encoded: text) {
                reading = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
            onPeer(peer, rtt, reading)
            if notchRelay, reading?["notchRelay"] as? Int == 1 { NotchRelay.exchange(with: sender) }
        }
        timer.resume()
        statusTimer = timer
    }

    public var summary: [String: Any] {
        ["enabled": enabled, "role": setup.accessory.role, "menu_role": setup.menu.role,
         "accessories_only": setup.accessory.accessoriesOnly, "bind": bind.description,
         "listening_ports": listening.map { Int($0.config.port + $0.channel) },
         "routes_to": remoteRouter.targetNames, "legacy_peer": setup.menu.peerHost]
    }
}
