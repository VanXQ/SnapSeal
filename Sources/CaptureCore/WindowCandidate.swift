import CoreGraphics
import Foundation

public enum SnapGranularity: Sendable, Equatable {
    case window
    case element
    case fullDisplay

    public func next(accessibilityEnabled: Bool) -> SnapGranularity {
        switch self {
        case .window:
            return accessibilityEnabled ? .element : .fullDisplay
        case .element:
            return .fullDisplay
        case .fullDisplay:
            return .window
        }
    }
}

public struct WindowCandidate: Sendable, Equatable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let ownerName: String
    public let title: String
    /// CoreGraphics global coordinates (top-left of primary display, Y downward, logical pt).
    public let cgBounds: CGRect
    public let layer: Int
    public let alpha: Double

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        ownerName: String,
        title: String,
        cgBounds: CGRect,
        layer: Int,
        alpha: Double
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.title = title
        self.cgBounds = cgBounds.standardized
        self.layer = layer
        self.alpha = alpha
    }
}
