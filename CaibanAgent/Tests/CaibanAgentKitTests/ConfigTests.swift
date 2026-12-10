import XCTest
@testable import CaibanAgentKit

final class ConfigTests: XCTestCase {
    private func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func sandbox() throws -> (settings: AgentSettings, home: URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("caiban-config-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/kobe-workstation"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/vn11-bridge"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return (AgentSettings.parse("", stateDir: home.appendingPathComponent("state"), home: home), home)
    }

    // MARK: mouse.conf

    func testMouseConfInTodaysFormat() throws {
        let config = MouseConfig.parse(try fixture("mouse.direct.conf"))
        XCTAssertEqual(config.warnings, [])
        XCTAssertEqual(config.buttons.map(\.name), ["back", "forward", "mode_shift", "gesture", "middle_tap", "middle_left", "middle_right",
                                                    "haptic_tap", "haptic_left", "haptic_right"])
        XCTAssertEqual(mappedAction("back", in: config.buttons), "key:cmd+c")
        XCTAssertEqual(mappedAction("mode_shift", in: config.buttons), "oskey:cmd+ctrl+shift+4")
        XCTAssertEqual(mappedAction("haptic_tap", in: config.buttons), "view:desktops")
        XCTAssertEqual(mappedAction("gesture_tap", in: config.buttons), "key:cmd+w", "a tap falls back to the plain name")
        XCTAssertNil(mappedAction("haptic_up", in: config.buttons))
        XCTAssertEqual(config.swipeMM, 8)
        XCTAssertEqual(config.dpi, ["b042": 1900])
        XCTAssertEqual(config.pulses, ["switch_screen": 4, "switch_mac": 2, "here.builtin": 11, "here.external": 14, "there.builtin": 3, "there.external": 0])
        XCTAssertFalse(config.usesPlaceholders)
        // What the mice are asked for.
        let setup = config.hidppSetup
        XCTAssertEqual(setup.plain, ["back", "forward", "mode_shift", "gesture"])
        XCTAssertEqual(setup.gesture, ["middle", "haptic"])
        XCTAssertEqual(setup.swipes, ["middle": ["left", "right"], "haptic": ["left", "right"]])
        XCTAssertEqual(setup.swipeMM, 8)
        XCTAssertTrue(config.buttons.allSatisfy { actionSyntaxValid($0.action) })
    }

    func testMouseConfWithOptionsPlusPlaceholders() throws {
        let config = MouseConfig.parse(try fixture("mouse.placeholders.conf"))
        XCTAssertEqual(config.warnings, [])
        XCTAssertEqual(config.buttons.count, 8)
        XCTAssertTrue(config.usesPlaceholders)
        let back = try XCTUnwrap(config.buttons.first { $0.name == "back" })
        XCTAssertEqual(back.action, "key:cmd+c")
        XCTAssertEqual(back.placeholder?.keyCode, 18)      // "1"
        XCTAssertEqual(back.placeholder?.flags, [.maskControl, .maskAlternate, .maskShift, .maskCommand])
        XCTAssertEqual(config.hidppSetup.gesture, ["gesture"])
        XCTAssertEqual(config.hidppSetup.swipes["gesture"], ["up", "down", "left", "right"])
    }

    func testMouseConfProblemsAreReportedAndSkipped() throws {
        let config = MouseConfig.parse(try fixture("mouse.invalid.conf"))
        XCTAssertEqual(config.buttons.map(\.name), ["back"])
        XCTAssertEqual(config.warnings.count, 4)
        XCTAssertEqual(config.dpi, [:])
        XCTAssertEqual(config.swipeMM, 10)
    }

    func testMouseJSONBecomesTheSameConfig() throws {
        let text = try MouseConfig.confText(fromJSON: ["buttons": ["back": "key:cmd+c", "haptic_left": "oskey:ctrl+right"],
                                                      "dpi": ["*": 1600, "b042": 1900], "pulses": ["switch_mac": 2], "swipe_mm": 8])
        let config = MouseConfig.parse(text)
        XCTAssertEqual(config.warnings, [])
        XCTAssertEqual(mappedAction("back", in: config.buttons), "key:cmd+c")
        XCTAssertEqual(config.dpi, ["*": 1600, "b042": 1900])
        XCTAssertEqual(config.pulses, ["switch_mac": 2])
        XCTAssertEqual(config.swipeMM, 8)
        XCTAssertEqual(try MouseConfig.confText(fromJSON: ["text": "back = none\n"]), "back = none\n")
        XCTAssertThrowsError(try MouseConfig.confText(fromJSON: [:]))
        XCTAssertThrowsError(try MouseConfig.confText(fromJSON: ["buttons": ["back": "key:cmd+c\nforward = run:x"]]), "no line may be smuggled in")
    }

    func testActionSyntax() {
        for action in ["none", "key:cmd+c", "oskey:ctrl+left", "view:desktops", "app:Safari", "url:https://example.com", "run:true", ""] {
            XCTAssertTrue(actionSyntaxValid(action), action)
        }
        for action in ["key:cmd+bogus", "view:everything", "copy", "press:a", "app:"] {
            XCTAssertFalse(actionSyntaxValid(action), action)
        }
    }

    // MARK: buttons.conf / ok_mode

    func testVN11ButtonsAndOkMode() throws {
        let config = VN11Config.parse(buttons: try fixture("buttons.conf"), okMode: try fixture("ok_mode"))
        XCTAssertEqual(config.okMode, "codex")
        XCTAssertEqual(config.buttons, ["right": "key:return", "left": "key:cmd+w", "up_double": "view:desktops", "down": "key:delete", "ok": "none"])
        XCTAssertEqual(VN11Config.parse(buttons: nil, okMode: nil), VN11Config())
        XCTAssertEqual(VN11Config.parse(buttons: nil, okMode: "Typeless\n").okMode, "typeless")
        XCTAssertEqual(VN11Config.parse(buttons: nil, okMode: "garbage").okMode, "typeless")
        // The in-memory lookup is the file lookup the old bridge did on every press.
        XCTAssertEqual(AccessoryProfile.vn11.value(for: "down", in: try fixture("buttons.conf")), "key:delete")
    }

    func testVN11JSON() throws {
        let config = try VN11Config(json: ["buttons": ["right": "key:return"], "ok_mode": "codex"])
        XCTAssertEqual(config.buttons, ["right": "key:return"])
        XCTAssertEqual(config.okMode, "codex")
        XCTAssertThrowsError(try VN11Config(json: ["buttons": ["sideways": "key:return"]]))
        XCTAssertThrowsError(try VN11Config(json: ["buttons": ["right": "run:anything"]]))
        XCTAssertThrowsError(try VN11Config(json: ["ok_mode": "loud"]))
        XCTAssertThrowsError(try VN11Config(json: [:]))
    }

    // MARK: ConfigStore

    func testStoreStartsFromTheOldFilesWithoutWriting() throws {
        let (settings, home) = try sandbox()
        try fixture("mouse.direct.conf").write(to: settings.legacyMouseConf, atomically: true, encoding: .utf8)
        try fixture("buttons.conf").write(to: settings.legacyButtonsConf, atomically: true, encoding: .utf8)
        try "codex\n".write(to: settings.legacyOkMode, atomically: true, encoding: .utf8)
        let store = ConfigStore()
        store.load(settings: settings)
        XCTAssertEqual(store.version("mouse"), "legacy")
        XCTAssertEqual(store.mouse.buttons.count, 10)
        XCTAssertEqual(store.vn11.okMode, "codex")
        XCTAssertEqual(store.vn11.buttons["right"], "key:return")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("state").path), "loading must not create the state directory")
    }

    func testApplyWritesStateAtomicallyAndTakesEffectAtOnce() throws {
        let (settings, _) = try sandbox()
        try "back = key:cmd+c\n".write(to: settings.legacyMouseConf, atomically: true, encoding: .utf8)
        let legacyBefore = try Data(contentsOf: settings.legacyMouseConf)
        let store = ConfigStore()
        store.load(settings: settings)
        var delivered: [MouseConfig] = []
        store.onMouse = { delivered.append($0) }

        let applied = try store.apply(deviceKind: "mouse", version: 7, config: ["buttons": ["back": "key:cmd+z", "forward": "none"], "swipe_mm": 12])
        XCTAssertEqual(applied["version"] as? String, "7")
        XCTAssertEqual(delivered.count, 1, "the bridge is told in the same call, not at a later poll")
        XCTAssertEqual(mappedAction("back", in: store.mouse.buttons), "key:cmd+z")
        XCTAssertEqual(store.mouse.swipeMM, 12)
        XCTAssertEqual(store.version("mouse"), "7")

        let file = settings.stateFile("mouse")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(saved["version"] as? String, "7")
        XCTAssertEqual((saved["config"] as? [String: Any])?["swipe_mm"] as? Int, 12)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["mouse.json"], "no temporary file is left beside the state file")
        XCTAssertEqual(try Data(contentsOf: settings.legacyMouseConf), legacyBefore, "the old file under ~/.config is never written")

        // A fresh agent starts from the state file, not the old file.
        let restarted = ConfigStore()
        restarted.load(settings: settings)
        XCTAssertEqual(restarted.version("mouse"), "7")
        XCTAssertEqual(mappedAction("back", in: restarted.mouse.buttons), "key:cmd+z")
    }

    func testARefusedConfigChangesNothing() throws {
        let (settings, _) = try sandbox()
        let store = ConfigStore()
        store.load(settings: settings)
        _ = try store.apply(deviceKind: "vn11", version: "a", config: ["ok_mode": "codex", "buttons": ["right": "key:return"]])
        var calls = 0
        store.onVN11 = { _ in calls += 1 }
        XCTAssertThrowsError(try store.apply(deviceKind: "vn11", version: "b", config: ["buttons": ["right": "run:anything"]]))
        XCTAssertThrowsError(try store.apply(deviceKind: "mouse", version: "b", config: ["buttons": ["back": "key:cmd+bogus"]]))
        XCTAssertThrowsError(try store.apply(deviceKind: "mouse", version: "b", config: ["dpi": 99999]))
        XCTAssertThrowsError(try store.apply(deviceKind: "mouse", version: nil, config: ["buttons": ["back": "none"]]))
        XCTAssertThrowsError(try store.apply(deviceKind: "keyboard", version: "b", config: ["text": ""]))
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(store.version("vn11"), "a")
        XCTAssertEqual(store.vn11.okMode, "codex")
        XCTAssertFalse(FileManager.default.fileExists(atPath: settings.stateFile("mouse").path))
    }

    /// The old editors keep working until the hub applies a config: an edit to the old file
    /// arrives as a kernel event (no polling), in place or by rename.
    func testOldFileEditsArriveByEventUntilTheHubTakesOver() throws {
        let (settings, _) = try sandbox()
        try "back = key:cmd+c\n".write(to: settings.legacyMouseConf, atomically: true, encoding: .utf8)
        try "typeless\n".write(to: settings.legacyOkMode, atomically: false, encoding: .utf8)
        let store = ConfigStore()
        store.load(settings: settings)
        store.watchLegacy()
        let mouseChanged = expectation(description: "mouse.conf replaced by rename")
        mouseChanged.assertForOverFulfill = false
        store.onMouse = { if mappedAction("back", in: $0.buttons) == "key:cmd+v" { mouseChanged.fulfill() } }
        let modeChanged = expectation(description: "ok_mode rewritten in place")
        modeChanged.assertForOverFulfill = false
        store.onVN11 = { if $0.okMode == "codex" { modeChanged.fulfill() } }
        Thread.sleep(forTimeInterval: 0.2)      // watchers armed
        try "back = key:cmd+v\n".write(to: settings.legacyMouseConf, atomically: true, encoding: .utf8)
        let handle = try FileHandle(forWritingTo: settings.legacyOkMode)
        try handle.truncate(atOffset: 0)
        handle.write(Data("codex\n".utf8))
        try handle.close()
        wait(for: [mouseChanged, modeChanged], timeout: 3)

        // After config.apply the old mouse.conf is no longer followed.
        _ = try store.apply(deviceKind: "mouse", version: 1, config: ["buttons": ["back": "key:cmd+z"]])
        try "back = key:cmd+x\n".write(to: settings.legacyMouseConf, atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(mappedAction("back", in: store.mouse.buttons), "key:cmd+z")
    }

    // MARK: peer.conf / agent.conf

    func testPeerConfAndRoles() throws {
        let config = PeerConfig.parse(try fixture("peer.sender.conf"))
        XCTAssertEqual(config.role, "sender")
        XCTAssertEqual(config.peerHost, "Other-Mac.local")
        XCTAssertEqual(config.port, 47811)
        XCTAssertEqual(config.timeoutMs, 250)
        XCTAssertEqual(config.activity, "cursor")
        XCTAssertFalse(config.accessoriesOnly)

        let (settings, _) = try sandbox()
        let directory = settings.legacyConfigDir
        // No files at all: off, listens nowhere.
        var setup = PeerSetup.resolve(peerConf: settings.legacyPeerConf, directory: directory)
        XCTAssertEqual(setup.accessory.role, "off")
        XCTAssertTrue(PeerLink(setup: setup, settings: settings).listening.isEmpty)
        // Sender with a per-host accessory peer: both are routed to, nothing listens.
        try fixture("peer.sender.conf").write(to: settings.legacyPeerConf, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("accessory-peers"), withIntermediateDirectories: true)
        try fixture("accessory-peer.conf").write(to: directory.appendingPathComponent("accessory-peers/Mini.conf"), atomically: true, encoding: .utf8)
        setup = PeerSetup.resolve(peerConf: settings.legacyPeerConf, directory: directory)
        XCTAssertEqual(setup.accessoryPeers.map(\.peerHost), ["Mini.local", "Other-Mac.local"])
        XCTAssertEqual(setup.accessoryPeers.map(\.accessoriesOnly), [true, false])
        let link = PeerLink(setup: setup, settings: settings)
        XCTAssertTrue(link.listening.isEmpty)
        XCTAssertEqual(link.mouseRouter.targetNames, ["Mini.local", "Other-Mac.local"])
        XCTAssertNotNil(link.menuSender)
        // A Mac that only takes accessory presses listens on the two accessory channels.
        try "role = receiver\nport = 47931\nsecret = s\n".write(to: directory.appendingPathComponent("accessory-receiver.conf"), atomically: true, encoding: .utf8)
        setup = PeerSetup.resolve(peerConf: settings.legacyPeerConf, directory: directory)
        XCTAssertTrue(setup.accessory.accessoriesOnly)
        XCTAssertEqual(PeerLink(setup: setup, settings: settings).listening.map { $0.config.port + $0.channel }, [47931, 47932])
        var off = settings
        off.peerLink = false
        XCTAssertTrue(PeerLink(setup: setup, settings: off).listening.isEmpty)
    }

    func testAgentSettingsAndBindAddress() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let state = home.appendingPathComponent("Library/Application Support/Caiban")
        let defaults = AgentSettings.parse("", stateDir: state, home: home)
        XCTAssertEqual(defaults.socketPath, "/Users/someone/Library/Application Support/Caiban/agent.sock")
        XCTAssertNil(defaults.peerBind)
        XCTAssertEqual(PeerBind.parse(defaults.peerBind), .loopback, "with nothing configured the receiver is loopback only")
        XCTAssertEqual(defaults.pollSeconds, 5)
        XCTAssertFalse(defaults.legacyBoardInbox)
        let custom = AgentSettings.parse("# comment\npeer_bind = 100.64.0.7\nmouse = off\npoll_seconds = 1\nmachine = Desk\n", stateDir: state, home: home,
                                         environment: ["CAIBAN_AGENT_SOCK": "/tmp/x.sock"])
        XCTAssertEqual(custom.socketPath, "/tmp/x.sock")
        XCTAssertEqual(PeerBind.parse(custom.peerBind), .address("100.64.0.7"))
        XCTAssertFalse(custom.mouse)
        XCTAssertTrue(custom.vn11)
        XCTAssertEqual(custom.pollSeconds, 3, "the slow poll is never faster than 3 s")
        XCTAssertEqual(custom.machineName, "Desk")
        XCTAssertEqual(PeerBind.parse("any"), .any)
        XCTAssertEqual(PeerBind.parse("::1"), .loopback)
        XCTAssertEqual(AgentSettings.parse("", stateDir: state, home: home, environment: ["CAIBAN_PEER_BIND": "fd7a::1"]).peerBind, "fd7a::1")
    }
}
