import CoreGraphics
import Foundation

/// Placeholder redaction candidate for M1/M2; M3 populates Vision OCR candidates.
public struct RedactionCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Single source of truth shared between capture editing and desktop pinning.
public struct CanvasDocument: Sendable, Equatable, Identifiable {
    public let id: UUID
    /// Physical pixel dimensions of the underlying base image.
    public let baseImageSize: CGSize
    public let baseScaleFactor: CGFloat
    public var items: [AnnotationItem]
    public var selectedItemID: UUID?
    public var redactionCandidates: [RedactionCandidate]

    public init(
        id: UUID = UUID(),
        baseImageSize: CGSize,
        baseScaleFactor: CGFloat,
        items: [AnnotationItem] = [],
        selectedItemID: UUID? = nil,
        redactionCandidates: [RedactionCandidate] = []
    ) {
        self.id = id
        self.baseImageSize = baseImageSize
        self.baseScaleFactor = max(1.0, baseScaleFactor)
        self.items = items
        self.selectedItemID = selectedItemID
        self.redactionCandidates = redactionCandidates
    }

    public var logicalSize: CGSize {
        CGSize(
            width: baseImageSize.width / baseScaleFactor,
            height: baseImageSize.height / baseScaleFactor
        )
    }

    public func nextStepBadgeNumber() -> Int {
        stepBadgeNumbers().count + 1
    }

    public func stepBadgeNumbers() -> [Int] {
        items.compactMap { item in
            if case .stepBadge(_, _, let number) = item.payload {
                return number
            }
            return nil
        }
    }

    @discardableResult
    public mutating func appendStepBadge(
        center: CGPoint,
        tail: CGPoint? = nil,
        style: AnnotationStyle
    ) -> AnnotationItem {
        let item = AnnotationItem(
            payload: .stepBadge(center: center, tail: tail, number: nextStepBadgeNumber()),
            style: style
        )
        items.append(item)
        selectedItemID = item.id
        return item
    }

    public mutating func removeItem(id: UUID) {
        let countBefore = items.count
        items.removeAll { $0.id == id }
        if selectedItemID == id {
            selectedItemID = nil
        }
        if items.count != countBefore {
            renumberStepBadges()
        }
    }

    public mutating func renumberStepBadges() {
        var nextNumber = 1
        for idx in items.indices {
            if case .stepBadge(let center, let tail, _) = items[idx].payload {
                items[idx].payload = .stepBadge(center: center, tail: tail, number: nextNumber)
                nextNumber += 1
            }
        }
    }
}
