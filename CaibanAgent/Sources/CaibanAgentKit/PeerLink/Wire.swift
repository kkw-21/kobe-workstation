// Peer link wire format ("ER1"). Moved from shared/peer_link.swift; byte-for-byte the same on
// the wire, so an agent talks to the old bridges and menus on other Macs and they to it.
//
//   ER1 <type> <unix_ms> <nonce> <body> <hmac_hex>
//
// Fields are space separated; body never contains a space. Every packet is authenticated with a
// shared secret (HMAC-SHA256) plus a timestamp and nonce. Only button names cross the network,
// never commands.
//
// The one change: the old file kept the config and the channel in two process-wide variables
// (one process per channel). The agent serves every channel from one process, so both are
// arguments here.

import CryptoKit
import Foundation

public struct PeerPacket: Equatable {
    public let type: String
    public let timestampMs: Int64
    public let nonce: String
    public let body: String
}

/// Largest packet read. A desk answer is a few kilobytes; everything else is far smaller.
public let peerMaxPacket = 16384

/// Idle time a sender puts in a hand-over: it has already decided, so the
/// receiver's own comparison must always agree.
public let peerForcedIdleMs = Int(Int32.max)

/// Each old bridge talked on its own UDP port: the configured port plus its channel.
public enum PeerChannel {
    public static let remote: UInt16 = 0    // VN11 buttons
    public static let mouse: UInt16 = 1     // mouse buttons
    public static let menu: UInt16 = 2      // status, desk readings, desktop actions, notch
}

public enum PeerWire {
    public static func key(_ config: PeerConfig, channel: UInt16) -> SymmetricKey {
        let base = SymmetricKey(data: Data(config.secret.utf8))
        guard config.accessoriesOnly else { return base }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: base, info: Data("workstation/accessory/v1/\(channel)".utf8), outputByteCount: 32)
    }

    public static func encode(type: String, nonce: String = UUID().uuidString, body: String, config: PeerConfig,
                              channel: UInt16, timestampMs: Int64? = nil) -> (text: String, nonce: String) {
        let timestamp = timestampMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        let signed = "ER1 \(type) \(timestamp) \(nonce) \(body)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(signed.utf8), using: key(config, channel: channel))
        let hex = mac.map { String(format: "%02x", $0) }.joined()
        return ("\(signed) \(hex)", nonce)
    }

    public static func decode(_ text: String, config: PeerConfig, channel: UInt16, nowMs: Int64? = nil) -> PeerPacket? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 6, parts[0] == "ER1", let timestamp = Int64(parts[2]) else { return nil }
        let signed = parts[0..<5].joined(separator: " ")
        var macBytes: [UInt8] = []
        var index = parts[5].startIndex
        while index < parts[5].endIndex {
            guard let next = parts[5].index(index, offsetBy: 2, limitedBy: parts[5].endIndex),
                  let byte = UInt8(parts[5][index..<next], radix: 16) else { return nil }
            macBytes.append(byte)
            index = next
        }
        guard HMAC<SHA256>.isValidAuthenticationCode(Data(macBytes), authenticating: Data(signed.utf8), using: key(config, channel: channel)) else {
            return nil
        }
        let now = nowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        guard abs(now - timestamp) < 30_000 else { return nil }
        return PeerPacket(type: parts[1], timestampMs: timestamp, nonce: parts[3], body: parts[4])
    }

    // Desk telemetry is authenticated. Notch requests and responses additionally need confidentiality.
    private static func notchKey(_ direction: String, _ config: PeerConfig, _ channel: UInt16) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key(config, channel: channel), info: Data(("TRMNL/notch/v1/" + direction).utf8), outputByteCount: 32)
    }
    public static func sealNotch(_ data: Data, direction: String, config: PeerConfig, channel: UInt16) -> String? {
        guard data.count <= 5500, let sealed = try? AES.GCM.seal(data, using: notchKey(direction, config, channel)) else { return nil }
        return sealed.combined?.base64EncodedString()
    }
    public static func openNotch(_ text: String, direction: String, config: PeerConfig, channel: UInt16) -> Data? {
        guard text.count < 8000, let data = Data(base64Encoded: text),
              let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(box, using: notchKey(direction, config, channel))
    }
}

/// Reads "idle=<ms>", optionally followed by ",display=<id>" and
/// ",builtin=<0|1>" (whether that display is the Mac's own screen), from a
/// ping reply. An older receiver leaves the later fields out.
public func peerParsePointer(_ reply: String) -> PointerAnswer? {
    var idleMs: Int?
    var display: UInt32?
    var builtin: Bool?
    for field in reply.split(separator: ",") {
        if field.hasPrefix("idle=") { idleMs = Int(field.dropFirst(5)) }
        if field.hasPrefix("display=") { display = UInt32(field.dropFirst(8)) }
        if field.hasPrefix("builtin=") { builtin = field.dropFirst(8) == "1" }
    }
    guard let idleMs else { return nil }
    return (idleMs, display, builtin)
}

// Keep the accessory-only listener confined to the physical controls we divert.
public func accessoryButtonAllowed(_ name: String, channel: UInt16) -> Bool {
    if channel == 0 {
        return ["ok", "center_tap", "left", "right", "right_double", "up", "up_double",
                "down", "down_double", "function", "function_double", "shutter", "zoom_in", "zoom_out"].contains(name)
    }
    guard channel == 1 else { return false }
    let buttons = ["back", "forward", "gesture", "middle", "mode_shift", "haptic"]
    if buttons.contains(name) { return true }
    return buttons.contains { button in ["tap", "left", "right", "up", "down"].contains { name == button + "_" + $0 } }
}

func peerLog(_ message: String) { agentLog("peer", message) }
