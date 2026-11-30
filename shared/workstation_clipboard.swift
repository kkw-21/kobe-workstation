import AppKit

/// Explicit copies participate in Universal Clipboard. Text staged for a
/// synthetic paste belongs only to the Mac inserting it.
enum WorkstationClipboard {
    enum Purpose {
        case userCopy
        case localInsertion
    }

    @discardableResult
    static func write(_ text: String, for purpose: Purpose, to board: NSPasteboard = .general) -> Bool {
        let options: NSPasteboard.ContentsOptions = purpose == .localInsertion ? [.currentHostOnly] : []
        board.prepareForNewContents(with: options)
        return board.setString(text, forType: .string)
    }
}
