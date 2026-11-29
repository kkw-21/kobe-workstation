// Physical-console sharing preserves Starbase's attached display. Marina uses its own virtual display.
import Foundation

enum LiveViewerPolicy: String {
    case physical = "standard"
    case virtual = "high-performance"

    init?(mini: String) {
        switch mini {
        case "Starbase": self = .physical
        case "Marina": self = .virtual
        default: return nil
        }
    }
    var connectionQuery: String {
        switch self {
        case .physical: return "quality=adaptive&numVirtualDisplays=0"
        case .virtual: return "quality=high&numVirtualDisplays=1"
        }
    }
}
