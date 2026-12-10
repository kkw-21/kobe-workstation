// CaibanAgent: the one background process that owns this Mac's hardware side.
//
//   HID++ mouse · VN11 remote · the pointer sampler · display/Space inventory ·
//   Space actions and window opening · the peer link to other Macs
//
// It has no UI, keeps no business data and opens no internet connection: a Unix socket to the
// local hub, UDP to the configured peer Macs, and the devices. Mouse and remote work with no hub.

import AppKit
import ApplicationServices
import IOKit.hid

public final class Agent {
    public static let shared = Agent()
    private var settings = AgentSettings.shared
    private var hub: HubClient!
    private var peerLink: PeerLink!
    private var commands: CommandRouter!
    private let snapshotQueue = DispatchQueue(label: "caiban.snapshots")
    private var lastSent: [String: String] = [:]
    private var snapshotPending = false
    private var pollTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private let statusLock = NSLock()
    private var mouseStatus: [String: Any] = ["state": "off", "devices": [[String: Any]](), "standing_down": false]
    private var lastPress = ""
    private var peerReport: (text: String, at: Date)?
    private var lockFD: Int32 = -1

    // MARK: - Run

    public func run() -> Never {
        setbuf(stderr, nil)
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        acquireSingleInstanceLock()
        // An application object with no Dock icon and no menu: the focus window that switches
        // desktops is AppKit's, and so are the workspace notifications.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let machine = deskMachineName()
        agentLog("agent", "CaibanAgent \(AgentVersion.string) on \(machine), state in \(settings.stateDir.path)")

        DisplayNames.shared.refresh()
        ConfigStore.shared.load(settings: settings)
        let setup = PeerSetup.resolve(peerConf: settings.legacyPeerConf, directory: settings.legacyConfigDir)
        peerLink = PeerLink(setup: setup, settings: settings)
        SpacePeer.sender = peerLink.menuSender

        hub = HubClient(socketPath: settings.socketPath, machine: machine, version: AgentVersion.string)
        commands = CommandRouter(hub: hub) { [weak self] in self?.snapshotsChanged() }
        hub.onCommand = { [weak self] in self?.commands.handle($0) }

        // The one pointer sampler. Everything below reads it.
        PointerSampler.shared.start()

        let accessory = setup.accessory
        if settings.mouse {
            MouseBridge.shared.onStatus = { [weak self] status in
                self?.statusLock.lock(); self?.mouseStatus = status; self?.statusLock.unlock()
                self?.publishAccessory("mouse")
            }
            MouseBridge.shared.onPress = { [weak self] button, route, action in
                self?.pressed("mouse", button, route, action)
            }
            peerLink.mouseRouter.onRoute = { [weak self] button, target, outcome in
                self?.hub.publish(kind: "input.button", payload: ["machine": machine, "device_kind": "mouse", "button": button, "stage": "route", "target": target, "outcome": outcome])
            }
            MouseBridge.shared.start(config: ConfigStore.shared.mouse, router: peerLink.mouseRouter,
                                     readsDevices: !(accessory.accessoriesOnly && accessory.role == "receiver"),
                                     followPeer: peerLink.enabled && accessory.role == "sender" && !accessory.peerHost.isEmpty && !accessory.secret.isEmpty)
        }
        if settings.vn11 {
            VN11Bridge.bridgeDirectory = settings.resolvedVN11ScriptsDir
            VN11Bridge.onStatus = { [weak self] _, _, _ in self?.publishAccessory("vn11") }
            VN11Bridge.onPress = { [weak self] button, route in self?.pressed("vn11", button, route, "") }
            peerLink.remoteRouter.onRoute = { [weak self] button, target, outcome in
                self?.hub.publish(kind: "input.button", payload: ["machine": machine, "device_kind": "vn11", "button": button, "stage": "route", "target": target, "outcome": outcome])
            }
            VN11Bridge.start(router: peerLink.remoteRouter, readsDevice: accessory.role != "receiver")
        }
        ConfigStore.shared.onMouse = { [weak self] config in
            MouseBridge.shared.apply(config)
            self?.publishAccessory("mouse")
        }
        ConfigStore.shared.onVN11 = { [weak self] _ in self?.publishAccessory("vn11") }
        ConfigStore.shared.watchLegacy()

        startPeerLink(machine)
        startSnapshots()
        if settings.legacyBoardInbox { observers.append(LegacyBoardInbox.listen()) }
        publishAccessory("mouse")
        publishAccessory("vn11")
        hub.start()
        app.run()
        exit(0)
    }

    private func acquireSingleInstanceLock() {
        try? FileManager.default.createDirectory(at: settings.stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        lockFD = open(settings.stateDir.appendingPathComponent("agent.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            agentLog("agent", "another CaibanAgent already owns this Mac's devices; exiting")
            exit(3)
        }
    }

    // MARK: - Peer link

    private func localState() -> MacState {
        var state = MacState()
        state.name = Host.current().localizedName ?? "This Mac"
        state.role = peerLink.setup.menu.role
        (state.keyboard, state.mouse) = InputActivity.externalDevices()
        state.idleMs = PointerSampler.shared.idleMs
        state.version = "agent" + AgentVersion.string
        statusLock.lock()
        let mouse = mouseStatus
        state.lastPress = lastPress
        statusLock.unlock()
        if settings.mouse {
            state.mouseBridge = CGPreflightPostEventAccess() ? "ok" : "perm"
            if mouse["state"] as? String == "off", !MouseBridge.shared.isStarted { state.mouseBridge = "stopped" }
        }
        if !settings.vn11 {
            state.remote = "stopped"
        } else if state.role == "sender" {
            state.remote = VN11Bridge.status.mode == "seize" && VN11Bridge.status.device == "connected" ? "ok" : "nodevice"
        } else {
            state.remote = "ok"
        }
        return state
    }

    private func startPeerLink(_ machine: String) {
        var remote = PeerHandlers()
        remote.execute = { [weak self] name, _ in
            self?.notePress(name)
            VN11Bridge.performFromPeer(name)
        }
        var mouse = PeerHandlers()
        mouse.execute = { [weak self] name, _ in
            self?.notePress(name)
            MouseBridge.shared.performFromPeer(name)
        }
        var menu = PeerHandlers()
        let isReceiver = peerLink.setup.menu.role == "receiver"
        menu.statusProvider = { [weak self] in self?.localState().encoded ?? "-" }
        menu.statusReceived = { [weak self] text in
            if text.hasPrefix("select-space:") {
                let parts = text.split(separator: ":").map(String.init)
                guard isReceiver, parts.count == 3, UUID(uuidString: parts[1]) != nil else { return }
                // As before, a request that cannot start within a second is dropped.
                let startBy = ProcessInfo.processInfo.systemUptime + 1
                ActionRunner.shared.run(id: "select-space", timeout: 10, work: { () -> String in
                    guard ProcessInfo.processInfo.systemUptime <= startBy else { return "stale" }
                    return selectDesktop(parts[1], parts[2])
                }) { _ in self?.snapshotsChanged() }
                return
            }
            self?.statusLock.lock(); self?.peerReport = (text, Date()); self?.statusLock.unlock()
            if let state = MacState(encoded: text) { self?.publishPeer(state, rttMs: nil) }
        }
        menu.desktopAction = { isReceiver ? handlePeerDesktopAction($0) : "invalid" }
        if settings.notchRelay { menu.notch = NotchRelay.receive }
        menu.desk = { deskEncoded() }
        peerLink.start(handlers: [PeerChannel.remote: remote, PeerChannel.mouse: mouse, PeerChannel.menu: menu])
        peerLink.startStatusExchange(interval: settings.pollSeconds, local: { [weak self] in self?.localState() ?? MacState() },
                                     onPeer: { [weak self] state, rtt, reading in
            guard let self else { return }
            if let state { self.publishPeer(state, rttMs: rtt) }
            guard let reading, let name = reading["machine"] as? String else { return }
            // The other Mac's displays and desktops, relayed as its own snapshots.
            self.snapshotQueue.async {
                self.send("displays.snapshot", Snapshots.displays(reading), slot: name, extra: ["via": "peer"])
                self.send("spaces.snapshot", Snapshots.spaces(reading, windows: false), slot: name, extra: ["via": "peer"])
            }
        }, notchRelay: settings.notchRelay)
    }

    private func notePress(_ name: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        statusLock.lock(); lastPress = "\(name) at \(formatter.string(from: Date()))"; statusLock.unlock()
    }

    private func publishPeer(_ state: MacState, rttMs: Int?) {
        var payload = state.dictionary
        payload["machine"] = state.name.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
        payload["device_kind"] = "peer"
        payload["idle_ms"] = nil       // changes every time; the hub does not need a heartbeat from it
        if let rttMs { payload["rtt_ms"] = rttMs / 25 * 25 }
        snapshotQueue.async { self.send("accessory.status", payload, slot: "peer/" + state.name) }
    }

    // MARK: - Events to the hub

    private func pressed(_ device: String, _ button: String, _ route: String, _ action: String) {
        var payload: [String: Any] = ["machine": deskMachineName(), "device_kind": device, "button": button, "stage": "done", "route": route]
        if !action.isEmpty { payload["action"] = action }
        hub.publish(kind: "input.button", payload: payload)
    }

    private func permissions() -> [String: Any] {
        ["accessibility": AXIsProcessTrusted(), "post_events": CGPreflightPostEventAccess(),
         "input_monitoring": IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted,
         "screen_recording": CGPreflightScreenCaptureAccess()]
    }

    private func publishAccessory(_ device: String) {
        var payload: [String: Any] = ["machine": deskMachineName(), "device_kind": device,
                                      "config_version": ConfigStore.shared.version(device), "permissions": permissions()]
        if device == "mouse" {
            statusLock.lock(); let status = mouseStatus; statusLock.unlock()
            payload.merge(status) { _, new in new }
            payload["enabled"] = settings.mouse
            payload["keyboard_tap"] = MouseBridge.shared.keyboardTapInstalled
        } else {
            let status = VN11Bridge.status
            payload["enabled"] = settings.vn11
            payload["state"] = !settings.vn11 ? "off" : status.mode == "seize" && status.device == "connected" ? "connected"
                : status.mode == "peer-receiver" ? "receiver" : status.mode == "failed" ? "failed" : "disconnected"
            payload["detail"] = status.detail
            payload["ok_mode"] = ConfigStore.shared.vn11.okMode
        }
        snapshotQueue.async { self.send("accessory.status", payload, slot: device) }
    }

    /// Sends a snapshot only when it differs from the last one sent for that slot. On `snapshotQueue`.
    private func send(_ kind: String, _ payload: [String: Any], slot: String = "", extra: [String: Any] = [:]) {
        var payload = payload
        payload.merge(extra) { current, _ in current }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        let text = String(decoding: data, as: UTF8.self)
        guard lastSent[kind + "/" + slot] != text else { return }
        lastSent[kind + "/" + slot] = text
        hub.publish(kind: kind, payload: payload, slot: slot)
    }

    // MARK: - Snapshots: sent when something changed, not on a clock

    /// Something may have changed. Coalesces a burst of notifications into one reading.
    public func snapshotsChanged() {
        snapshotQueue.async { [self] in
            guard !snapshotPending else { return }
            snapshotPending = true
            snapshotQueue.asyncAfter(deadline: .now() + .milliseconds(150)) { [self] in
                snapshotPending = false
                readAndSend()
            }
        }
    }

    private func readAndSend() {
        let reading = deskRead(verifyWindows: true, includeWindows: true)
        send("displays.snapshot", Snapshots.displays(reading))
        send("spaces.snapshot", Snapshots.spaces(reading, windows: settings.spacesWindows))
        send("sessions.snapshot", Snapshots.sessions(reading))
    }

    private func startSnapshots() {
        let workspace = NSWorkspace.shared.notificationCenter
        // What macOS tells us about.
        let changes: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.activeSpaceDidChangeNotification),
            (workspace, NSWorkspace.didLaunchApplicationNotification),
            (workspace, NSWorkspace.didTerminateApplicationNotification),
            (workspace, NSWorkspace.didActivateApplicationNotification),
            (workspace, NSWorkspace.didWakeNotification),
            (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
        ]
        for (center, name) in changes {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if note.name == NSApplication.didChangeScreenParametersNotification { DisplayNames.shared.refresh() }
                self?.snapshotsChanged()
                // A desktop switch is reported at its start; read once more when the animation is over.
                if note.name == NSWorkspace.activeSpaceDidChangeNotification {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self?.snapshotsChanged() }
                }
            })
        }
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            DispatchQueue.main.async {
                DisplayNames.shared.refresh()
                Agent.shared.snapshotsChanged()
            }
        }, nil)
        // What it does not: a desktop added, removed or reordered without a switch, a window
        // moved to another desktop, full screen entered, Mission Control opened, a privacy
        // grant given. One slow check covers them all, and sends only what changed.
        let timer = DispatchSource.makeTimerSource(queue: snapshotQueue)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: settings.pollSeconds, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.readAndSend()
            self.publishAccessory("mouse")
            self.publishAccessory("vn11")
            DispatchQueue.main.async { MouseBridge.shared.syncEventTap() }
        }
        timer.resume()
        pollTimer = timer
    }

    // MARK: - Self-test

    /// Initialises every module read-only and prints one JSON line. Safe beside the old bridges:
    /// it opens no HID device (so it seizes nothing), posts no input event, performs no
    /// Accessibility action, binds no UDP port, sends no UDP packet and writes no file.
    public func selfTest(socket: String?) -> Int32 {
        var modules: [String: Any] = [:]
        _ = NSApplication.shared
        DisplayNames.shared.refresh()

        // Config: the old files, read only.
        ConfigStore.shared.load(settings: settings)
        let mouseConfig = ConfigStore.shared.mouse
        let setupWanted = mouseConfig.hidppSetup
        modules["Config"] = [
            "mouse_version": ConfigStore.shared.version("mouse"), "mouse_buttons": mouseConfig.buttons.count,
            "mouse_warnings": mouseConfig.warnings.count, "mouse_placeholders": mouseConfig.usesPlaceholders,
            "vn11_version": ConfigStore.shared.version("vn11"), "vn11_ok_mode": ConfigStore.shared.vn11.okMode,
            "vn11_overrides": ConfigStore.shared.vn11.buttons.count, "state_dir": settings.stateDir.path,
        ] as [String: Any]

        // Sampler: one reading of the pointer, no timer.
        PointerSampler.shared.sampleOnce()
        let devices = InputActivity.externalDevices()
        modules["Sampler"] = ["pointer_display": PointerSampler.shared.display, "samplers_started": PointerSampler.started,
                              "session_idle_ms": InputActivity.idleMs(.combinedSessionState),
                              "keyboard": devices.keyboard, "mouse": devices.mouse] as [String: Any]

        // MouseHID / VN11: what is there, listed without opening anything.
        modules["MouseHID"] = ["opened": HIDPPManager.shared.isStarted, "present": InputActivity.present([kIOHIDVendorIDKey: 0x046D, kIOHIDDeviceUsagePageKey: 0xFF43]),
                               "would_divert": (setupWanted.plain.union(setupWanted.gesture)).sorted(),
                               "options_plus_running": optionsPlusIsRunning()] as [String: Any]
        modules["VN11"] = ["opened": VN11Bridge.isStarted, "present": InputActivity.present([kIOHIDVendorIDKey: 1452, kIOHIDProductIDKey: 544]),
                           "scripts_dir": settings.resolvedVN11ScriptsDir,
                           "scripts_found": FileManager.default.fileExists(atPath: settings.resolvedVN11ScriptsDir + "/focus_codex.sh")] as [String: Any]

        // Spaces: the single inventory.
        let reading = deskRead(verifyWindows: true, includeWindows: true)
        let displays = Snapshots.displays(reading)
        let spaces = Snapshots.spaces(reading, windows: false)
        let sessions = Snapshots.sessions(reading)
        modules["Spaces"] = ["private_api": PrivateAPI.availability, "accessibility": AXIsProcessTrusted(),
                             "displays": (displays["displays"] as? [Any])?.count ?? 0,
                             "spaces": (reading["displays"] as? [[String: Any]] ?? []).reduce(0) { $0 + (($1["spaces"] as? [Any])?.count ?? 0) }] as [String: Any]
        modules["Windows"] = ["apps": sessions["apps"] ?? [], "session_windows": (sessions["windows"] as? [Any])?.count ?? 0,
                              "screen_recording": CGPreflightScreenCaptureAccess()] as [String: Any]

        // PeerLink: config and codec only; no socket.
        let setup = PeerSetup.resolve(peerConf: settings.legacyPeerConf, directory: settings.legacyConfigDir)
        let link = PeerLink(setup: setup, settings: settings)
        var probe = PeerConfig()
        probe.secret = UUID().uuidString
        let frame = PeerWire.encode(type: "ping", body: "motion", config: probe, channel: 1).text
        var peer = link.summary
        peer["codec_roundtrip"] = PeerWire.decode(frame, config: probe, channel: 1)?.body == "motion"
        peer["sockets_opened"] = 0
        modules["PeerLink"] = peer

        // The action queue runs a no-op.
        let ran = DispatchSemaphore(value: 0)
        var queueOK = false
        ActionRunner.shared.run(id: "self-test", timeout: 2, work: { !Thread.isMainThread }) { queueOK = $0 ?? false; ran.signal() }
        _ = ran.wait(timeout: .now() + 3)
        modules["CommandQueue"] = ["ran_off_main_thread": queueOK]

        // HubClient: only when a socket path was given.
        var hubReport: [String: Any] = ["socket": socket ?? "", "attempted": socket != nil, "connected": false]
        if let socket {
            let client = HubClient(socketPath: socket, machine: deskMachineName(), version: AgentVersion.string)
            client.publish(kind: "displays.snapshot", payload: displays)
            client.publish(kind: "spaces.snapshot", payload: spaces)
            client.start()
            let deadline = Date().addingTimeInterval(1.5)
            while !client.isConnected, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            hubReport["connected"] = client.isConnected
            if client.isConnected { Thread.sleep(forTimeInterval: 0.3) }   // let hello and the two snapshots leave
            client.stop()
        }
        modules["HubClient"] = hubReport

        let line: [String: Any] = ["self_test": "ok", "machine": deskMachineName(), "version": AgentVersion.string,
                                   "modules": modules, "displays": displays["displays"] ?? [], "spaces": spaces["displays"] ?? [],
                                   "overview": spaces["overview"] ?? false]
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return 1 }
        FileHandle.standardOutput.write(data + Data([0x0A]))
        return 0
    }
}
