import CoreGraphics
import Foundation

/// Maps cleanly between:
/// 1. CoreGraphics Global Space (origin top-left of primary display, Y downward, logical pt)
/// 2. AppKit Global Space (origin bottom-left of primary display, Y upward, logical pt)
/// 3. Display-Local AppKit Space (origin bottom-left of this display, Y upward, logical pt)
/// 4. Image Pixel Space (origin top-left of captured CGImage, Y downward, physical px)
public struct DisplayGeometry: Sendable, Equatable, Hashable {
    public let displayID: CGDirectDisplayID
    public let appKitFrame: CGRect
    public let scaleFactor: CGFloat
    public let primaryDisplayHeight: CGFloat

    public init(
        displayID: CGDirectDisplayID,
        appKitFrame: CGRect,
        scaleFactor: CGFloat,
        primaryDisplayHeight: CGFloat
    ) {
        self.displayID = displayID
        self.appKitFrame = appKitFrame.standardized
        self.scaleFactor = max(1.0, scaleFactor)
        self.primaryDisplayHeight = primaryDisplayHeight
    }

    public var pixelSize: CGSize {
        CGSize(
            width: round(appKitFrame.width * scaleFactor),
            height: round(appKitFrame.height * scaleFactor)
        )
    }

    public var cgGlobalFrame: CGRect {
        globalAppKitRectToCGGlobalRect(appKitFrame)
    }

    public func cgGlobalRectToGlobalAppKitRect(_ cgRect: CGRect) -> CGRect {
        let r = cgRect.standardized
        return CGRect(
            x: r.origin.x,
            y: primaryDisplayHeight - (r.origin.y + r.height),
            width: r.width,
            height: r.height
        )
    }

    public func globalAppKitRectToCGGlobalRect(_ akRect: CGRect) -> CGRect {
        let r = akRect.standardized
        return CGRect(
            x: r.origin.x,
            y: primaryDisplayHeight - (r.origin.y + r.height),
            width: r.width,
            height: r.height
        )
    }

    public func cgGlobalPointToGlobalAppKitPoint(_ cgPoint: CGPoint) -> CGPoint {
        CGPoint(x: cgPoint.x, y: primaryDisplayHeight - cgPoint.y)
    }

    public func globalAppKitPointToCGGlobalPoint(_ akPoint: CGPoint) -> CGPoint {
        CGPoint(x: akPoint.x, y: primaryDisplayHeight - akPoint.y)
    }

    public func globalAppKitRectToLocalAppKitRect(_ globalRect: CGRect) -> CGRect {
        let r = globalRect.standardized
        return CGRect(
            x: r.origin.x - appKitFrame.origin.x,
            y: r.origin.y - appKitFrame.origin.y,
            width: r.width,
            height: r.height
        )
    }

    public func localAppKitRectToGlobalAppKitRect(_ localRect: CGRect) -> CGRect {
        let r = localRect.standardized
        return CGRect(
            x: r.origin.x + appKitFrame.origin.x,
            y: r.origin.y + appKitFrame.origin.y,
            width: r.width,
            height: r.height
        )
    }

    public func localAppKitPointToPixelPoint(_ localPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: localPoint.x * scaleFactor,
            y: (appKitFrame.height - localPoint.y) * scaleFactor
        )
    }

    public func localAppKitRectToPixelRect(_ localRect: CGRect) -> PixelRect {
        let r = localRect.standardized
        return PixelRect(
            x: r.origin.x * scaleFactor,
            y: (appKitFrame.height - (r.origin.y + r.height)) * scaleFactor,
            width: r.width * scaleFactor,
            height: r.height * scaleFactor
        )
    }

    public func pixelRectToLocalAppKitRect(_ pixelRect: PixelRect) -> CGRect {
        CGRect(
            x: pixelRect.x / scaleFactor,
            y: appKitFrame.height - (pixelRect.y + pixelRect.height) / scaleFactor,
            width: pixelRect.width / scaleFactor,
            height: pixelRect.height / scaleFactor
        )
    }
}
