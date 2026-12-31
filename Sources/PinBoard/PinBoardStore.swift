import CanvasModel
import CoreGraphics
import Foundation

/// Pure, testable state machine managing active desktop pins and a bounded compressed LIFO reopen history.
public struct PinBoardStore: Sendable {
    public private(set) var activePins: [PinItem] = []
    private var closedHistory: [ClosedPinRecord] = []
    public let maxClosedHistory: Int
    public let maxClosedHistoryBytes: Int

    public var closedHistoryCount: Int {
        closedHistory.count
    }

    public var closedHistoryBytes: Int {
        closedHistory.reduce(0) { $0 + $1.pngData.count }
    }

    public init(
        maxClosedHistory: Int = 10,
        maxClosedHistoryBytes: Int = 32 * 1024 * 1024
    ) {
        self.maxClosedHistory = max(0, maxClosedHistory)
        self.maxClosedHistoryBytes = max(0, maxClosedHistoryBytes)
    }

    public func pin(for id: UUID) -> PinItem? {
        activePins.first { $0.id == id }
    }

    @discardableResult
    public mutating func addPin(
        backingStore: ImageBackingStore,
        document: CanvasDocument? = nil,
        initialOrigin: CGPoint,
        initialZoom: CGFloat = 1.0
    ) -> PinItem {
        let safeOrigin = CGPoint(
            x: initialOrigin.x.isFinite ? initialOrigin.x : 0,
            y: initialOrigin.y.isFinite ? initialOrigin.y : 0
        )
        let resolvedDocument = document ?? CanvasDocument(
            baseImageSize: backingStore.pixelSize,
            baseScaleFactor: backingStore.scaleFactor
        )
        let docSize = resolvedDocument.logicalSize
        let baseLogicalSize: CGSize
        if docSize.width.isFinite, docSize.height.isFinite, docSize.width > 0, docSize.height > 0 {
            baseLogicalSize = docSize
        } else {
            baseLogicalSize = backingStore.logicalSize
        }
        let clampedZoom = min(
            PinItem.maxZoom,
            max(PinItem.minZoom, initialZoom.isFinite ? initialZoom : 1.0)
        )
        let initialSize = CGSize(
            width: max(16.0, baseLogicalSize.width * clampedZoom),
            height: max(16.0, baseLogicalSize.height * clampedZoom)
        )
        let frame = CGRect(origin: safeOrigin, size: initialSize).standardized
        let item = PinItem(
            backingStore: backingStore,
            document: resolvedDocument,
            zoom: clampedZoom,
            lastFrameOnScreen: frame
        )
        activePins.append(item)
        return item
    }

    @discardableResult
    public mutating func addRestoredPin(_ item: PinItem) -> PinItem {
        var restored = item
        restored.isClickThrough = false
        restored.isEditing = false
        activePins.append(restored)
        return restored
    }

    @discardableResult
    public mutating func updateDocument(id: UUID, document: CanvasDocument) -> PinItem? {
        guard let index = indexOfPin(id: id) else {
            return nil
        }
        activePins[index].document = document
        return activePins[index]
    }

    @discardableResult
    public mutating func setEditing(id: UUID, isEditing: Bool) -> PinItem? {
        guard let index = indexOfPin(id: id) else {
            return nil
        }
        if isEditing {
            if activePins[index].isCollapsed {
                expandCollapsedPin(at: index)
            }
            activePins[index].isClickThrough = false
            activePins[index].isEditing = true
        } else {
            activePins[index].isEditing = false
        }
        return activePins[index]
    }

    @discardableResult
    public mutating func toggleEditing(id: UUID) -> PinItem? {
        guard let current = pin(for: id) else {
            return nil
        }
        return setEditing(id: id, isEditing: !current.isEditing)
    }

    @discardableResult
    public mutating func updateFrame(id: UUID, frame: CGRect) -> PinItem? {
        guard let index = indexOfPin(id: id),
              frame.origin.x.isFinite,
              frame.origin.y.isFinite,
              frame.size.width.isFinite,
              frame.size.height.isFinite else {
            return nil
        }
        let standardized = frame.standardized
        guard standardized.width > 0, standardized.height > 0 else {
            return nil
        }
        activePins[index].lastFrameOnScreen = standardized
        return activePins[index]
    }

    @discardableResult
    public mutating func adjustZoom(
        id: UUID,
        factor: CGFloat,
        anchorGlobalPoint: CGPoint
    ) -> PinItem? {
        guard let index = indexOfPin(id: id),
              factor.isFinite,
              factor > 0 else {
            return nil
        }

        let rawZoom = activePins[index].zoom * factor
        guard rawZoom.isFinite, rawZoom > 0 else {
            return nil
        }
        return setZoom(id: id, zoom: rawZoom, anchorGlobalPoint: anchorGlobalPoint)
    }

    @discardableResult
    public mutating func setZoom(
        id: UUID,
        zoom targetZoom: CGFloat,
        anchorGlobalPoint: CGPoint
    ) -> PinItem? {
        guard let index = indexOfPin(id: id),
              !activePins[index].isCollapsed,
              targetZoom.isFinite,
              targetZoom > 0,
              anchorGlobalPoint.x.isFinite,
              anchorGlobalPoint.y.isFinite else {
            return nil
        }

        let current = activePins[index]
        let oldFrame = current.lastFrameOnScreen.standardized
        let baseSize = current.baseLogicalSize
        guard oldFrame.width > 0,
              oldFrame.height > 0,
              baseSize.width > 0,
              baseSize.height > 0 else {
            return nil
        }

        let clampedZoom = min(PinItem.maxZoom, max(PinItem.minZoom, targetZoom))
        let minW = min(PinItem.minVisibleDimension, baseSize.width)
        let minH = min(PinItem.minVisibleDimension, baseSize.height)
        let minZoomForWidth = minW / baseSize.width
        let minZoomForHeight = minH / baseSize.height
        let effectiveMinZoom = min(1.0, max(PinItem.minZoom, max(minZoomForWidth, minZoomForHeight)))
        let effectiveZoom = min(PinItem.maxZoom, max(effectiveMinZoom, clampedZoom))
        let newWidth = baseSize.width * effectiveZoom
        let newHeight = baseSize.height * effectiveZoom
        guard newWidth.isFinite, newHeight.isFinite, newWidth > 0, newHeight > 0 else {
            return nil
        }

        let scaleX = newWidth / oldFrame.width
        let scaleY = newHeight / oldFrame.height
        let newOriginX = anchorGlobalPoint.x - (anchorGlobalPoint.x - oldFrame.origin.x) * scaleX
        let newOriginY = anchorGlobalPoint.y - (anchorGlobalPoint.y - oldFrame.origin.y) * scaleY
        guard newOriginX.isFinite, newOriginY.isFinite else {
            return nil
        }

        activePins[index].zoom = effectiveZoom
        activePins[index].lastFrameOnScreen = CGRect(
            x: newOriginX,
            y: newOriginY,
            width: newWidth,
            height: newHeight
        ).standardized
        return activePins[index]
    }

    @discardableResult
    public mutating func adjustOpacity(id: UUID, delta: CGFloat) -> PinItem? {
        guard let index = indexOfPin(id: id), delta.isFinite else {
            return nil
        }
        let nextOpacity = activePins[index].opacity + delta
        activePins[index].opacity = min(PinItem.maxOpacity, max(PinItem.minOpacity, nextOpacity))
        return activePins[index]
    }

    @discardableResult
    public mutating func toggleCollapse(id: UUID) -> PinItem? {
        guard let index = indexOfPin(id: id) else {
            return nil
        }

        if activePins[index].isCollapsed {
            expandCollapsedPin(at: index)
        } else {
            let expandedFrame = activePins[index].lastFrameOnScreen.standardized
            let badgeSize = PinItem.collapsedDimension
            activePins[index].expandedFrameBeforeCollapse = expandedFrame
            activePins[index].isCollapsed = true
            activePins[index].isEditing = false
            activePins[index].lastFrameOnScreen = CGRect(
                x: expandedFrame.minX,
                y: expandedFrame.maxY - badgeSize,
                width: badgeSize,
                height: badgeSize
            ).standardized
        }

        return activePins[index]
    }

    @discardableResult
    public mutating func toggleClickThrough(id: UUID) -> PinItem? {
        guard let index = indexOfPin(id: id) else {
            return nil
        }
        activePins[index].isClickThrough.toggle()
        if activePins[index].isClickThrough {
            activePins[index].isEditing = false
        }
        return activePins[index]
    }

    @discardableResult
    public mutating func restoreAllClickThrough() -> [UUID] {
        var restoredIDs: [UUID] = []
        for index in activePins.indices where activePins[index].isClickThrough {
            activePins[index].isClickThrough = false
            restoredIDs.append(activePins[index].id)
        }
        return restoredIDs
    }

    @discardableResult
    public mutating func closePin(id: UUID) -> PinItem? {
        guard let removed = removeActivePin(id: id) else {
            return nil
        }

        if maxClosedHistory > 0,
           maxClosedHistoryBytes > 0,
           let record = ClosedPinRecord.compress(from: removed) {
            appendClosedRecord(record)
        }
        return removed
    }

    /// Removes an active pin without synchronously encoding its PNG history record,
    /// allowing callers to compress `ClosedPinRecord` off `@MainActor` and append it later.
    @discardableResult
    public mutating func removeActivePin(id: UUID) -> PinItem? {
        guard let index = indexOfPin(id: id) else {
            return nil
        }
        var removed = activePins.remove(at: index)
        removed.isClickThrough = false
        removed.isEditing = false
        return removed
    }

    /// Appends a pre-compressed closed-pin record to the bounded LIFO memory history.
    public mutating func appendClosedRecord(_ record: ClosedPinRecord) {
        guard maxClosedHistory > 0,
              maxClosedHistoryBytes > 0,
              record.pngData.count <= maxClosedHistoryBytes else {
            return
        }
        closedHistory.append(record)
        enforceClosedHistoryBounds()
    }

    @discardableResult
    public mutating func reopenLastClosed() -> PinItem? {
        while let record = closedHistory.popLast() {
            if let materialized = record.materializePinItem() {
                return addRestoredPin(materialized)
            }
        }
        return nil
    }

    private mutating func enforceClosedHistoryBounds() {
        if closedHistory.count > maxClosedHistory {
            closedHistory.removeFirst(closedHistory.count - maxClosedHistory)
        }
        var totalBytes = closedHistory.reduce(0) { $0 + $1.pngData.count }
        while totalBytes > maxClosedHistoryBytes, !closedHistory.isEmpty {
            let evicted = closedHistory.removeFirst()
            totalBytes -= evicted.pngData.count
        }
    }

    private mutating func expandCollapsedPin(at index: Int) {
        let current = activePins[index].lastFrameOnScreen.standardized
        let expandedSize: CGSize
        if let previous = activePins[index].expandedFrameBeforeCollapse {
            expandedSize = previous.standardized.size
        } else {
            expandedSize = CGSize(
                width: max(1, activePins[index].baseLogicalSize.width * activePins[index].zoom),
                height: max(1, activePins[index].baseLogicalSize.height * activePins[index].zoom)
            )
        }
        activePins[index].isCollapsed = false
        activePins[index].lastFrameOnScreen = CGRect(
            x: current.minX,
            y: current.maxY - expandedSize.height,
            width: expandedSize.width,
            height: expandedSize.height
        ).standardized
        activePins[index].expandedFrameBeforeCollapse = nil
    }

    private func indexOfPin(id: UUID) -> Int? {
        activePins.firstIndex { $0.id == id }
    }
}
