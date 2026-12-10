// Starbase shares its attached physical display.
import Foundation

enum LiveViewerPolicy: String {
    case physical = "standard"

    init?(mini: String) {
        guard mini == "Starbase" else { return nil }
        self = .physical
    }

    var connectionQuery: String { "quality=adaptive&numVirtualDisplays=0" }
}
