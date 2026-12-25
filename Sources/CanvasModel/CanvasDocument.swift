import CoreGraphics
import Foundation

/// Placeholder vector item for M1; M2 populates all 9 annotation cases without breaking PinItem or CanvasDocument.
public struct AnnotationItem: Sendable, Equatable, Identifiable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Placeholder redaction candidate for M1; M3 populates Vision OCR candidates.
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
}
