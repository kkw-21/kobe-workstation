import AppKit
import Foundation

/// The notch relay between the two boards, carried over the menus' channel. Moved as it was from
/// menu/desk.swift so that retiring the menu does not break it. It is the one place the agent
/// touches another app's files (TRMNL Workstation's request/response pair): it relays them and
/// keeps nothing. `notch_relay = off` in agent.conf turns it off; it belongs in the hub.
enum NotchRelay {
    private static let directory = URL.applicationSupportDirectory.appendingPathComponent("TRMNL Workstation")

    private static func validLease(_ data: Data) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let until = object["until"] as? Double,
              (0...65000).contains(until - Date().timeIntervalSince1970 * 1000),
              object["nonce"] is String else { return nil }
        return object
    }

    private static let wakeLock = NSLock()
    nonisolated(unsafe) private static var lastEchoWake: String?

    /// A verified request from the paired board may start Echo once per login.
    /// Echo itself checks its local account and owns the login window and Keychain.
    private static func wakeEchoForLogin(_ nonce: String) {
        wakeLock.lock()
        let repeated = lastEchoWake == nonce
        lastEchoWake = nonce
        wakeLock.unlock()
        guard !repeated else { return }
        let id = "com.echomem.desktop.local"
        guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return }
        let installed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/Echo Local.app")
        guard let url = Bundle(url: installed)?.bundleIdentifier == id ? installed
            : NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    }

    /// Receiver: a request arrived from the other Mac's board.
    static func receive(_ request: Data) -> Data? {
        guard let lease = validLease(request), lease["machine"] as? String == deskMachineName() else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try request.write(to: directory.appendingPathComponent("notch-request.json"), options: .atomic)
            if lease["promptLogin"] as? Bool == true, let nonce = lease["nonce"] as? String {
                DispatchQueue.main.async { wakeEchoForLogin(nonce) }
            }
            let response = try Data(contentsOf: directory.appendingPathComponent("notch-response.json"))
            guard let report = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                  report["nonce"] as? String == lease["nonce"] as? String else { return nil }
            return response
        } catch { return nil }
    }

    /// Sender: pass this Mac's board's request on and bring the answer back.
    static func exchange(with sender: PeerSender) {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("peer-request.json")),
              validLease(data) != nil,
              let query = PeerWire.sealNotch(data, direction: "request", config: sender.config, channel: sender.channel),
              let reply = sender.request(type: "notch", body: query, attempts: 1),
              let reading = PeerWire.openNotch(reply, direction: "response", config: sender.config, channel: sender.channel) else { return }
        try? reading.write(to: directory.appendingPathComponent("peer-response.json"), options: .atomic)
    }
}
