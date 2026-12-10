import Foundation

/// Hub commands -> the modules that carry them out.
///
///   space.switch   {machine?, display_id, space_uuid}
///                  or {machine?, display_id, empty: true}: go to the nearest desktop with no window
///                  on it (the result names it in `selected`; errors: no-empty-desktop,
///                  empty-unconfirmed, desktop-became-busy:<App>,<App>)
///   space.create   {machine?, display_id}
///   space.close    {machine?, display_id, space_uuid}: removes that desktop and lands on its
///                  neighbour (`selected`). `return_to_neighbor` is still accepted and changes nothing.
///   window.open    {app: "codex"|"claude", machine?, display_id, space_uuid, ticket?: {id, title}}
///                  Claude always opens as a Code tab (a new session in the workspace window on that
///                  desktop, or a new session window when there is none). `mode` is accepted and ignored.
///   config.apply   {device_kind: "mouse"|"vn11", version, config: {…}}
///
/// `display_id` is the display's UUID as the snapshots give it (`uuid`), or its number (`id`).
/// `machine` left out, or this Mac's name, means here; another name goes over the peer link to
/// that Mac. Any Space or window command may carry `timeout_ms` (1 000 - 60 000).
/// A result's payload is small ({status, created?, selected?, ticket?}); the new state follows as
/// snapshot events.
public final class CommandRouter {
    private let hub: HubClient
    private let afterAction: () -> Void
    private let configQueue = DispatchQueue(label: "caiban.commands.config")

    public init(hub: HubClient, afterAction: @escaping () -> Void) {
        self.hub = hub
        self.afterAction = afterAction
    }

    static let defaultTimeouts: [String: TimeInterval] = ["space.switch": 12, "space.create": 12, "space.close": 15, "window.open": 35]

    /// Called on the hub client's queue. Returns at once.
    public func handle(_ command: HubMessage.Command) {
        switch command.kind {
        case "config.apply":
            configQueue.async { [self] in
                do {
                    guard let device = command.payload["device_kind"] as? String,
                          let config = command.payload["config"] as? [String: Any] else { throw ConfigError("device_kind and config are required") }
                    let applied = try ConfigStore.shared.apply(deviceKind: device, version: command.payload["version"], config: config)
                    hub.result(id: command.id, ok: true, payload: applied)
                } catch {
                    hub.result(id: command.id, ok: false, error: error.localizedDescription)
                }
            }
        case "space.switch", "space.create", "space.close", "window.open":
            let plan: Plan
            do { plan = try CommandRouter.plan(command) } catch {
                hub.result(id: command.id, ok: false, error: error.localizedDescription)
                return
            }
            var timeout = CommandRouter.defaultTimeouts[command.kind] ?? 15
            if plan.side == "peer" { timeout = max(timeout, 30) }     // the other Mac is polled for its outcome
            if let ms = command.payload["timeout_ms"] as? NSNumber { timeout = min(60, max(1, ms.doubleValue / 1000)) }
            ActionRunner.shared.run(id: command.id, timeout: timeout, work: { CommandRouter.perform(plan) }) { [self] answer in
                guard let answer else {
                    hub.result(id: command.id, ok: false, error: "timeout")
                    afterAction()
                    return
                }
                var payload = CommandRouter.summary(answer)
                if let ticket = command.payload["ticket"] as? [String: Any], let id = ticket["id"] { payload["ticket"] = ["id": id] }
                if let error = answer["error"] as? String {
                    hub.result(id: command.id, ok: false, payload: payload, error: error)
                } else {
                    hub.result(id: command.id, ok: true, payload: payload)
                }
                afterAction()
            }
        default:
            hub.result(id: command.id, ok: false, error: "unknown-kind")
        }
    }

    /// What a command comes down to in the terms the moved code already speaks:
    /// a side (local | peer), a machine, a display UUID and an action word.
    public struct Plan: Equatable {
        public var side: String
        public var machine: String
        public var display: String
        public var action: String
    }

    public static func plan(_ command: HubMessage.Command, localMachine: String = deskMachineName(),
                            hasPeer: Bool = peerIsConfigured(),
                            resolveDisplay: (String) -> String? = displayUUIDOrNil) throws -> Plan {
        let payload = command.payload
        func text(_ key: String) -> String? {
            if let value = payload[key] as? String, !value.isEmpty { return value }
            if let value = payload[key] as? NSNumber { return value.stringValue }
            return nil
        }
        let machine = text("machine") ?? localMachine
        let local = machine == localMachine
        guard local || hasPeer else { throw ConfigError("unknown-machine") }
        guard let given = text("display_id") ?? text("display_uuid") else { throw ConfigError("display_id is required") }
        // Another Mac's displays are not known here: its UUID is passed through as given.
        guard let display = local ? resolveDisplay(given) : given else { throw ConfigError("unknown-display") }
        func space() throws -> String {
            guard let space = text("space_uuid"), !space.contains("/"), !space.contains(":"), !space.contains(" ") else {
                throw ConfigError("space_uuid is required")
            }
            return space
        }
        let action: String
        switch command.kind {
        case "space.switch": action = payload["empty"] as? Bool == true ? "empty-desktop" : try space()
        case "space.create": action = "create"
        case "space.close": action = (payload["return_to_neighbor"] as? Bool == false ? "close/" : "close-and-return/") + (try space())
        case "window.open":
            switch text("app") {
            case "codex": action = "codex/" + (try space())
            case "claude": action = "claude-code-tab/" + (try space())
            default: throw ConfigError("app is codex or claude")
            }
        default: throw ConfigError("unknown-kind")
        }
        return Plan(side: local ? "local" : "peer", machine: machine, display: display, action: action)
    }

    /// On the action queue.
    static func perform(_ plan: Plan) -> [String: Any] {
        switchFromBoard(plan.side, plan.machine, plan.display, plan.action)
    }

    static func summary(_ answer: [String: Any]) -> [String: Any] {
        var payload: [String: Any] = [:]
        if answer["reading"] != nil { payload["status"] = "ok" }
        for key in ["created", "selected", "status"] { if let value = answer[key] { payload[key] = value } }
        return payload
    }
}

public func displayUUIDOrNil(_ display: String) -> String? { displayUUID(display) }
public func peerIsConfigured() -> Bool { SpacePeer.sender != nil }

// The old board path, for the time between retiring the menu and the console speaking to the hub:
// `KobeWorkstationMenu --board-space local …` writes a request file and posts a distributed
// notification, and whoever listens answers in a reply file. Moved from BoardSpaceInbox in
// menu/space_control.swift. Off unless `legacy_board_inbox = on`: with the old menu still running,
// both would act on the same request.
enum LegacyBoardInbox {
    static let folder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/KobeWorkstation").appendingPathComponent("BoardSpaceRequests")
    static let signal = Notification.Name("com.kobe.workstation.board.select-space")
    struct Request: Codable {
        let side, machine, display, space: String
        let created: Date
    }
    static func listen() -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(forName: signal, object: nil, queue: nil) { note in
            guard let id = note.object as? String, UUID(uuidString: id) != nil else { return }
            let path = folder.appendingPathComponent(id)
            guard let data = try? Data(contentsOf: path),
                  let request = try? JSONDecoder().decode(Request.self, from: data),
                  request.side == "local", request.machine == deskMachineName(),
                  abs(request.created.timeIntervalSinceNow) < 4 else { return }
            try? FileManager.default.removeItem(at: path)
            ActionRunner.shared.run(id: id, timeout: 28, work: { () -> [String: Any] in
                LiveDesktopPlacement.handle(request.display, request.space)
                    ?? switchFromBoard(request.side, request.machine, request.display, request.space)
            }) { answer in
                if let bytes = try? JSONSerialization.data(withJSONObject: answer ?? ["error": "timeout"]) {
                    try? bytes.write(to: path.appendingPathExtension("reply"), options: .atomic)
                }
            }
        }
    }
}
