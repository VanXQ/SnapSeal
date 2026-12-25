import CaptureCore
import CoreGraphics
import Foundation

public enum SelectionHandle: CaseIterable, Sendable, Equatable {
    case topLeft
    case topCenter
    case topRight
    case middleLeft
    case middleRight
    case bottomLeft
    case bottomCenter
    case bottomRight
}

public enum SelectionPhase: Sendable, Equatable {
    case hovering
    case draggingFreeform
    case selected
    case movingSelection
    case resizingHandle(SelectionHandle)
}

/// Pure selection state machine for Snipaste-style display-local AppKit overlay interaction.
public struct OverlaySelectionState: Sendable, Equatable {
    private static let dragThreshold: CGFloat = 4.0
    private static let minimumSelectionSize: CGFloat = 4.0

    public let displayBounds: CGRect
    public private(set) var phase: SelectionPhase
    public private(set) var granularity: SnapGranularity
    public private(set) var cursorLocalPoint: CGPoint
    public private(set) var hoveredRect: CGRect
    public private(set) var selectionRect: CGRect?

    private var dragAnchorPoint: CGPoint = .zero
    private var initialRectBeforeDrag: CGRect = .zero
    private var didExceedDragThreshold: Bool = false

    public init(displayBounds: CGRect) {
        let standardized = displayBounds.standardized
        if Self.isFiniteRect(standardized) {
            self.displayBounds = standardized
        } else {
            self.displayBounds = .zero
        }
        self.phase = .hovering
        self.granularity = .window
        self.cursorLocalPoint = self.displayBounds.origin
        self.hoveredRect = .zero
        self.selectionRect = nil
    }

    public var activeHighlightRect: CGRect? {
        switch phase {
        case .hovering:
            return hoveredRect.isEmpty ? nil : hoveredRect
        case .draggingFreeform:
            if didExceedDragThreshold {
                guard let selectionRect, !selectionRect.isEmpty else { return nil }
                return selectionRect
            }
            return initialRectBeforeDrag.isEmpty ? nil : initialRectBeforeDrag
        case .selected, .movingSelection, .resizingHandle:
            return selectionRect
        }
    }

    public mutating func setSelectedRect(_ rect: CGRect) {
        guard let clamped = clampedNonEmptyRect(rect) else { return }
        selectionRect = clamped
        hoveredRect = .zero
        phase = .selected
        resetDragBookkeeping()
    }

    public mutating func updateHover(point: CGPoint, snappedRect: CGRect) {
        guard Self.isFinitePoint(point) else { return }
        cursorLocalPoint = clampPoint(point, to: displayBounds)
        guard phase == .hovering else { return }
        hoveredRect = clampedNonEmptyRect(snappedRect) ?? .zero
    }

    public mutating func cycleGranularity(accessibilityEnabled: Bool) {
        granularity = granularity.next(accessibilityEnabled: accessibilityEnabled)
    }

    public func hitTestHandle(at point: CGPoint, tolerance: CGFloat = 8.0) -> SelectionHandle? {
        guard phase == .selected,
              let rect = selectionRect,
              Self.isFinitePoint(point),
              tolerance.isFinite,
              tolerance >= 0 else {
            return nil
        }

        let maxDistanceSquared = tolerance * tolerance
        var bestHandle: SelectionHandle?
        var bestDistanceSquared = CGFloat.infinity

        for handle in SelectionHandle.allCases {
            let center = handleCenter(for: handle, in: rect)
            let dx = point.x - center.x
            let dy = point.y - center.y
            let distanceSquared = dx * dx + dy * dy
            if distanceSquared <= maxDistanceSquared && distanceSquared < bestDistanceSquared {
                bestDistanceSquared = distanceSquared
                bestHandle = handle
            }
        }
        return bestHandle
    }

    public func handleCenter(for handle: SelectionHandle, in rect: CGRect) -> CGPoint {
        let r = rect.standardized
        switch handle {
        case .topLeft:
            return CGPoint(x: r.minX, y: r.maxY)
        case .topCenter:
            return CGPoint(x: r.midX, y: r.maxY)
        case .topRight:
            return CGPoint(x: r.maxX, y: r.maxY)
        case .middleLeft:
            return CGPoint(x: r.minX, y: r.midY)
        case .middleRight:
            return CGPoint(x: r.maxX, y: r.midY)
        case .bottomLeft:
            return CGPoint(x: r.minX, y: r.minY)
        case .bottomCenter:
            return CGPoint(x: r.midX, y: r.minY)
        case .bottomRight:
            return CGPoint(x: r.maxX, y: r.minY)
        }
    }

    public mutating func beginPointerDown(at point: CGPoint) {
        guard Self.isFinitePoint(point) else { return }
        let clamped = clampPoint(point, to: displayBounds)
        cursorLocalPoint = clamped

        switch phase {
        case .hovering:
            dragAnchorPoint = clamped
            initialRectBeforeDrag = hoveredRect.isEmpty ? .zero : hoveredRect
            didExceedDragThreshold = false
            selectionRect = nil
            phase = .draggingFreeform

        case .selected:
            if let currentSelection = selectionRect {
                if let handle = hitTestHandle(at: clamped) {
                    dragAnchorPoint = clamped
                    initialRectBeforeDrag = currentSelection
                    didExceedDragThreshold = false
                    phase = .resizingHandle(handle)
                } else if currentSelection.contains(clamped) {
                    dragAnchorPoint = clamped
                    initialRectBeforeDrag = currentSelection
                    didExceedDragThreshold = false
                    phase = .movingSelection
                } else {
                    dragAnchorPoint = clamped
                    initialRectBeforeDrag = .zero
                    didExceedDragThreshold = false
                    selectionRect = nil
                    hoveredRect = .zero
                    phase = .draggingFreeform
                }
            } else {
                dragAnchorPoint = clamped
                initialRectBeforeDrag = .zero
                didExceedDragThreshold = false
                hoveredRect = .zero
                phase = .draggingFreeform
            }

        case .draggingFreeform, .movingSelection, .resizingHandle:
            break
        }
    }

    public mutating func continuePointerDrag(to point: CGPoint) {
        guard Self.isFinitePoint(point) else { return }
        let clamped = clampPoint(point, to: displayBounds)
        cursorLocalPoint = clamped

        switch phase {
        case .draggingFreeform:
            let distance = hypot(clamped.x - dragAnchorPoint.x, clamped.y - dragAnchorPoint.y)
            if !didExceedDragThreshold && distance >= Self.dragThreshold {
                didExceedDragThreshold = true
            }
            if didExceedDragThreshold {
                selectionRect = Self.standardizedRect(from: dragAnchorPoint, to: clamped)
            }

        case .movingSelection:
            let dx = clamped.x - dragAnchorPoint.x
            let dy = clamped.y - dragAnchorPoint.y
            selectionRect = clampedTranslatedRect(initialRectBeforeDrag, dx: dx, dy: dy)

        case .resizingHandle(let handle):
            selectionRect = resizedRect(from: initialRectBeforeDrag, handle: handle, to: clamped)

        case .hovering, .selected:
            break
        }
    }

    public mutating func endPointerUp(at point: CGPoint) {
        if Self.isFinitePoint(point) {
            continuePointerDrag(to: point)
        }

        switch phase {
        case .draggingFreeform:
            let minWidth = min(Self.minimumSelectionSize, displayBounds.width)
            let minHeight = min(Self.minimumSelectionSize, displayBounds.height)
            if didExceedDragThreshold {
                if let rect = selectionRect,
                   rect.width >= minWidth,
                   rect.height >= minHeight,
                   rect.width > 0,
                   rect.height > 0 {
                    hoveredRect = .zero
                    phase = .selected
                } else {
                    selectionRect = nil
                    phase = .hovering
                }
            } else if !initialRectBeforeDrag.isEmpty {
                selectionRect = initialRectBeforeDrag
                hoveredRect = .zero
                phase = .selected
            } else {
                selectionRect = nil
                phase = .hovering
            }
            resetDragBookkeeping()

        case .movingSelection, .resizingHandle:
            phase = selectionRect == nil ? .hovering : .selected
            resetDragBookkeeping()

        case .hovering, .selected:
            break
        }
    }

    public mutating func nudgeSelection(dx: CGFloat, dy: CGFloat) {
        guard dx.isFinite, dy.isFinite,
              phase == .selected,
              let rect = selectionRect else {
            return
        }
        selectionRect = clampedTranslatedRect(rect, dx: dx, dy: dy)
    }

    // MARK: - Private Geometry Helpers

    private mutating func resetDragBookkeeping() {
        dragAnchorPoint = .zero
        initialRectBeforeDrag = .zero
        didExceedDragThreshold = false
    }

    private func clampPoint(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    private func clampedNonEmptyRect(_ rect: CGRect) -> CGRect? {
        let standardized = rect.standardized
        guard Self.isFiniteRect(standardized) else { return nil }
        let intersected = standardized.intersection(displayBounds)
        guard !intersected.isNull, !intersected.isEmpty else { return nil }
        return intersected
    }

    private func clampedTranslatedRect(_ rect: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        let maxOriginX = max(displayBounds.minX, displayBounds.maxX - rect.width)
        let maxOriginY = max(displayBounds.minY, displayBounds.maxY - rect.height)
        let newX = min(max(rect.origin.x + dx, displayBounds.minX), maxOriginX)
        let newY = min(max(rect.origin.y + dy, displayBounds.minY), maxOriginY)
        return CGRect(x: newX, y: newY, width: rect.width, height: rect.height)
    }

    private func resizedRect(
        from initialRect: CGRect,
        handle: SelectionHandle,
        to clampedPoint: CGPoint
    ) -> CGRect {
        var minX = initialRect.minX
        var maxX = initialRect.maxX
        var minY = initialRect.minY
        var maxY = initialRect.maxY

        let minWidth = min(Self.minimumSelectionSize, displayBounds.width)
        let minHeight = min(Self.minimumSelectionSize, displayBounds.height)

        switch handle {
        case .topLeft:
            minX = max(displayBounds.minX, min(clampedPoint.x, maxX - minWidth))
            maxY = min(displayBounds.maxY, max(clampedPoint.y, minY + minHeight))
        case .topCenter:
            maxY = min(displayBounds.maxY, max(clampedPoint.y, minY + minHeight))
        case .topRight:
            maxX = min(displayBounds.maxX, max(clampedPoint.x, minX + minWidth))
            maxY = min(displayBounds.maxY, max(clampedPoint.y, minY + minHeight))
        case .middleLeft:
            minX = max(displayBounds.minX, min(clampedPoint.x, maxX - minWidth))
        case .middleRight:
            maxX = min(displayBounds.maxX, max(clampedPoint.x, minX + minWidth))
        case .bottomLeft:
            minX = max(displayBounds.minX, min(clampedPoint.x, maxX - minWidth))
            minY = max(displayBounds.minY, min(clampedPoint.y, maxY - minHeight))
        case .bottomCenter:
            minY = max(displayBounds.minY, min(clampedPoint.y, maxY - minHeight))
        case .bottomRight:
            maxX = min(displayBounds.maxX, max(clampedPoint.x, minX + minWidth))
            minY = max(displayBounds.minY, min(clampedPoint.y, maxY - minHeight))
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func standardizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private static func isFinitePoint(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
    }

    private static func isFiniteRect(_ rect: CGRect) -> Bool {
        !rect.isNull &&
        !rect.isInfinite &&
        rect.origin.x.isFinite &&
        rect.origin.y.isFinite &&
        rect.size.width.isFinite &&
        rect.size.height.isFinite
    }
}
