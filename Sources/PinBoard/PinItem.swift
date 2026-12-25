import CanvasModel
import CoreGraphics
import Foundation

/// Immutable-backing desktop pin model sharing `CanvasDocument` as the single source of truth.
public struct PinItem: Sendable, Identifiable {
    public static let minZoom: CGFloat = 0.05
    public static let maxZoom: CGFloat = 5.0
    public static let minOpacity: CGFloat = 0.15
    public static let maxOpacity: CGFloat = 1.0
    public static let collapsedDimension: CGFloat = 48.0
    public static let minVisibleDimension: CGFloat = 16.0

    public let id: UUID
    public let backingStore: ImageBackingStore
    public var document: CanvasDocument
    public var zoom: CGFloat
    public var opacity: CGFloat
    public var isClickThrough: Bool
    public var isCollapsed: Bool
    public var isEditing: Bool
    public var lastFrameOnScreen: CGRect
    public var expandedFrameBeforeCollapse: CGRect?

    public var baseLogicalSize: CGSize {
        let docSize = document.logicalSize
        if docSize.width.isFinite, docSize.height.isFinite, docSize.width > 0, docSize.height > 0 {
            return docSize
        }
        return backingStore.logicalSize
    }

    public init(
        id: UUID = UUID(),
        backingStore: ImageBackingStore,
        document: CanvasDocument? = nil,
        zoom: CGFloat = 1.0,
        opacity: CGFloat = 1.0,
        isClickThrough: Bool = false,
        isCollapsed: Bool = false,
        isEditing: Bool = false,
        lastFrameOnScreen: CGRect,
        expandedFrameBeforeCollapse: CGRect? = nil
    ) {
        self.id = id
        self.backingStore = backingStore
        self.document = document ?? CanvasDocument(
            baseImageSize: backingStore.pixelSize,
            baseScaleFactor: backingStore.scaleFactor
        )
        let safeZoom = zoom.isFinite ? zoom : 1.0
        self.zoom = min(Self.maxZoom, max(Self.minZoom, safeZoom))
        let safeOpacity = opacity.isFinite ? opacity : 1.0
        self.opacity = min(Self.maxOpacity, max(Self.minOpacity, safeOpacity))
        self.isEditing = isEditing
        self.isClickThrough = isEditing ? false : isClickThrough
        self.isCollapsed = isEditing ? false : isCollapsed
        self.lastFrameOnScreen = lastFrameOnScreen.standardized
        self.expandedFrameBeforeCollapse = isEditing ? nil : expandedFrameBeforeCollapse?.standardized
    }
}
