import Foundation

/// Hard ceilings and matching parameters governing scrolling capture memory safety and stitch quality.
public struct ScrollCaptureLimits: Sendable, Equatable {
    /// Strict Metal 2D texture ceiling on Apple Silicon (16,384 px) ensuring single-image compatibility
    /// across CoreAnimation, PinPanel, CanvasCompositor, and ImageIO PNG export.
    public static let defaultMaxHeightPx: Int = 16_384

    /// Strict 25 MP hard pixel budget (25,000,000 px, <= 100,000,000 bytes RGBA8888).
    public static let defaultMaxTotalPixels: Int = 25_000_000

    public static let `default` = ScrollCaptureLimits()

    public let maxHeightPx: Int
    public let maxTotalPixels: Int
    public let minOverlapFraction: Double
    public let minOverlapPx: Int
    public let minCommitDeltaPx: Int
    public let maxStaticBandFraction: Double
    public let maxSingleSideStaticFraction: Double
    public let warningFraction: Double

    public init(
        maxHeightPx: Int = ScrollCaptureLimits.defaultMaxHeightPx,
        maxTotalPixels: Int = ScrollCaptureLimits.defaultMaxTotalPixels,
        minOverlapFraction: Double = 0.15,
        minOverlapPx: Int = 48,
        minCommitDeltaPx: Int = 4,
        maxStaticBandFraction: Double = 0.65,
        maxSingleSideStaticFraction: Double = 0.35,
        warningFraction: Double = 0.85
    ) {
        self.maxHeightPx = max(64, maxHeightPx)
        self.maxTotalPixels = max(64 * 64, maxTotalPixels)
        self.minOverlapFraction = min(0.5, max(0.05, minOverlapFraction))
        self.minOverlapPx = max(8, minOverlapPx)
        self.minCommitDeltaPx = max(1, minCommitDeltaPx)
        self.maxStaticBandFraction = min(0.8, max(0.1, maxStaticBandFraction))
        self.maxSingleSideStaticFraction = min(0.45, max(0.05, maxSingleSideStaticFraction))
        self.warningFraction = min(0.99, max(0.5, warningFraction))
    }

    /// Computes the effective height limit in physical pixels for a capture of `width` physical pixels.
    /// Returns `0` when `width` alone exceeds `maxTotalPixels`.
    public func effectiveMaxHeightPx(forWidth width: Int) -> Int {
        guard width > 0 else { return 0 }
        let byPixels = maxTotalPixels / width
        return min(maxHeightPx, byPixels)
    }

    /// Overflow-safe check determining whether `(width, height)` exceeds either `maxHeightPx`
    /// or `maxTotalPixels` (or has non-positive dimensions).
    public func exceedsLimits(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return true }
        if height > maxHeightPx {
            return true
        }
        let (totalPixels, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow || totalPixels > maxTotalPixels
    }
}

/// Outcome of feeding a single viewport frame into `ScrollStitchEngine`.
public enum ScrollFrameOutcome: Sendable, Equatable {
    case initial(heightPx: Int)
    case appended(deltaY: Int, totalHeightPx: Int, reachedLimit: Bool)
    case unchanged
    case reversed(deltaY: Int)
    case tooFast
    case rejectedExceedsLimit(widthPx: Int, heightPx: Int, maxHeightPx: Int)
    case ignoredInvalid
}

/// Immutable progress snapshot emitted for HUD rendering and testing.
public struct ScrollStitchProgress: Sendable, Equatable {
    public let widthPx: Int
    public let totalHeightPx: Int
    public let maxHeightPx: Int
    public let framesAccepted: Int
    public let topStickyPx: Int
    public let bottomStickyPx: Int
    public let reachedLimit: Bool
    public let isNearLimit: Bool

    public init(
        widthPx: Int,
        totalHeightPx: Int,
        maxHeightPx: Int,
        framesAccepted: Int,
        topStickyPx: Int,
        bottomStickyPx: Int,
        reachedLimit: Bool,
        isNearLimit: Bool
    ) {
        self.widthPx = widthPx
        self.totalHeightPx = totalHeightPx
        self.maxHeightPx = maxHeightPx
        self.framesAccepted = framesAccepted
        self.topStickyPx = topStickyPx
        self.bottomStickyPx = bottomStickyPx
        self.reachedLimit = reachedLimit
        self.isNearLimit = isNearLimit
    }

    public var progressFraction: Double {
        guard maxHeightPx > 0 else { return 0 }
        return min(1.0, max(0.0, Double(totalHeightPx) / Double(maxHeightPx)))
    }
}
