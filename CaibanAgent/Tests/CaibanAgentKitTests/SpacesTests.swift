import XCTest
@testable import CaibanAgentKit

/// The rules ported from main's menu/desk.swift and menu/space_control.swift, fed rows shaped like
/// WindowServer's (CGWindowListCopyWindowInfo, managed display spaces) instead of the live desktop.
final class SpacesTests: XCTestCase {
    private func window(_ id: Int, pid: Int32 = 100, layer: Int = 0, x: CGFloat = 10, y: CGFloat = 10, w: CGFloat = 800, h: CGFloat = 600,
                        owner: String = "App", alpha: Double = 1) -> [String: Any] {
        [kCGWindowNumber as String: NSNumber(value: id), kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: layer,
         kCGWindowOwnerName as String: owner, kCGWindowAlpha as String: alpha,
         kCGWindowBounds as String: ["X": x, "Y": y, "Width": w, "Height": h] as NSDictionary]
    }
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    func testOnlyOrdinaryWindowsOnThisDisplayCount() {
        let rows = [
            window(1),                              // an app window here
            window(2, layer: 25),                   // a menu-bar extra / overlay level
            window(3, w: 1, h: 1),                  // a 1-point helper
            window(4, x: 3000),                     // on another display
            window(5, pid: 42),                     // the agent's own focus window
            window(6, x: 1700, w: 400),             // straddles the edge: still overlaps
        ]
        XCTAssertEqual(ordinaryWindows(rows, on: screen, me: 42), [1, 6])
    }

    func testEmptyDesktopIsTheNearestWithNoWindowsAndStaysPut() {
        func space(_ uuid: String, _ id: Int, current: Bool = false, fullscreen: Bool = false) -> [String: Any] {
            ["uuid": uuid, "managedID": NSNumber(value: id), "current": current, "fullscreen": fullscreen]
        }
        let spaces = [space("A", 1), space("B", 2), space("C", 3, current: true), space("D", 4), space("F", 5, fullscreen: true)]
        XCTAssertEqual(nearestEmptyDesktop(spaces, occupied: [2, 3])?.uuid, "D", "the neighbour before one two steps away")
        XCTAssertEqual(nearestEmptyDesktop(spaces, occupied: [3, 4])?.uuid, "B")
        XCTAssertEqual(nearestEmptyDesktop(spaces, occupied: [1, 2, 4])?.uuid, "C", "already on an empty desktop: stay")
        XCTAssertEqual(nearestEmptyDesktop(spaces, occupied: [1, 2, 4])?.index, 2)
        XCTAssertNil(nearestEmptyDesktop(spaces, occupied: [1, 2, 3, 4]), "a full-screen Space is never the empty desktop")
        XCTAssertNil(nearestEmptyDesktop([space("A", 1)], occupied: []), "no current desktop known")
        XCTAssertNil(nearestEmptyDesktop([space("A", 0, current: true)], occupied: []), "a desktop with no managed ID cannot be checked")
    }

    func testOnlyARegularAppsWindowOnThatDesktopAloneIsNewWork() {
        let target = NSNumber(value: 7)
        let rows = [
            window(1, pid: 10, owner: "Safari"),            // regular app, on the target only
            window(2, pid: 11, owner: "Raycast"),           // accessory app (menu-bar helper)
            window(3, pid: 12, owner: "Notes"),             // shown on every desktop
            window(4, pid: 13, owner: "Ghost", alpha: 0),   // invisible
            window(5, pid: 10, owner: "Safari"),            // not among the new windows
            window(6, pid: 14, owner: "Codex"),
        ]
        let membership: [Int: [NSNumber]] = [1: [7], 2: [7], 3: [7, 8], 4: [7], 5: [7], 6: [7]]
        let owners = regularAppOwners(rows, of: [1, 2, 3, 4, 6], only: target,
                                      spacesOf: { membership[$0.intValue] }, isRegularApp: { $0 != 11 })
        XCTAssertEqual(owners, ["Codex", "Safari"], "named, sorted, each once")
        XCTAssertEqual(regularAppOwners(rows, of: [2, 3, 4], only: target, spacesOf: { membership[$0.intValue] }, isRegularApp: { $0 != 11 }), [])
    }

    func testReturnDesktopIsTheNeighbourInDisplayOrder() {
        func space(_ uuid: String, fullscreen: Bool = false) -> [String: Any] { ["uuid": uuid, "fullscreen": fullscreen] }
        let spaces = [space("A"), space("F", fullscreen: true), space("B"), space("C")]
        XCTAssertEqual(returnDesktop(spaces, leaving: "A"), "B", "leaving the first lands on the next ordinary one")
        XCTAssertEqual(returnDesktop(spaces, leaving: "C"), "B")
        XCTAssertEqual(returnDesktop(spaces, leaving: "B"), "A", "full-screen Spaces are skipped")
        XCTAssertNil(returnDesktop(spaces, leaving: "F"), "a full-screen Space is not closed this way")
        XCTAssertNil(returnDesktop([space("A")], leaving: "A"), "the last desktop stays")
    }

    func testFullScreenSpacesAreNamedFromWindowServersTiles() {
        let info: [CGWindowID: [String: Any]] = [
            500: [kCGWindowOwnerPID as String: NSNumber(value: 10), kCGWindowOwnerName as String: "Safari"],
            501: [kCGWindowOwnerPID as String: NSNumber(value: 11), kCGWindowOwnerName as String: "Xcode"],
            502: [kCGWindowOwnerPID as String: NSNumber(value: 99), kCGWindowOwnerName as String: "Other"],
        ]
        func apps(_ space: [String: Any]) -> [String] {
            fullscreenApps(space, windowInfo: { info[$0] }, appName: { $0 == 10 ? "Safari Browser" : nil })
        }
        // One app full screen: the Space itself carries pid and window.
        XCTAssertEqual(apps(["type": 4, "pid": 10, "fs_wid": 500]), ["Safari Browser"])
        // Split View: one tile each, the second named by WindowServer when the app is not known.
        let split: [String: Any] = ["type": 4, "TileLayoutManager": ["TileSpaces": [["pid": 10, "TileWindowID": 500], ["pid": 11, "TileWindowID": 501]]]]
        XCTAssertEqual(apps(split), ["Safari Browser", "Xcode"])
        // A tile's own name wins; a long one is cut.
        XCTAssertEqual(apps(["type": 4, "pid": 11, "fs_wid": 501, "appName": String(repeating: "x", count: 60)]), [String(repeating: "x", count: 40)])
        // Not this window's owner, no window, an ordinary desktop: nothing.
        XCTAssertEqual(apps(["type": 4, "pid": 10, "fs_wid": 502]), [])
        XCTAssertEqual(apps(["type": 4, "pid": 10, "fs_wid": 777]), [])
        XCTAssertEqual(apps(["type": 0, "pid": 10, "fs_wid": 500]), [])
    }

    func testSpacesSnapshotCarriesTheAppName() throws {
        let reading: [String: Any] = ["machine": "Desk", "overview": false, "spaceControl": true, "displays": [[
            "id": 1, "uuid": "D", "spaces": [
                ["uuid": "S1", "managedID": 3, "fullscreen": false, "current": true],
                ["uuid": "S2", "managedID": 4, "fullscreen": true, "current": false, "appFullscreen": true, "app": "Safari"],
                ["uuid": "S3", "managedID": 5, "fullscreen": true, "current": false, "appFullscreen": false, "app": "Safari + Xcode"],
            ]]]]
        let displays = try XCTUnwrap(Snapshots.spaces(reading)["displays"] as? [[String: Any]])
        let spaces = try XCTUnwrap(displays.first?["spaces"] as? [[String: Any]])
        XCTAssertNil(spaces[0]["app"])
        XCTAssertNil(spaces[0]["app_fullscreen"])
        XCTAssertEqual(spaces[1]["app"] as? String, "Safari")
        XCTAssertEqual(spaces[1]["app_fullscreen"] as? Bool, true)
        XCTAssertEqual(spaces[2]["app"] as? String, "Safari + Xcode")
        XCTAssertEqual(spaces[2]["app_fullscreen"] as? Bool, false, "two names are a Split View")
        XCTAssertEqual(spaces[2]["kind"] as? String, "fullscreen")
    }
}
