import CoreGraphics
import Foundation

/// A sensitive-information candidate detected by offline Vision OCR and rule matching.
public struct RedactionCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let ruleID: String
    public let label: String
    public let matchedText: String
    public let pixelRect: CGRect
    public let severity: RedactionSeverity

    public init(
        id: UUID = UUID(),
        ruleID: String,
        label: String,
        matchedText: String,
        pixelRect: CGRect,
        severity: RedactionSeverity
    ) {
        self.id = id
        self.ruleID = ruleID
        self.label = label
        self.matchedText = matchedText
        self.pixelRect = pixelRect.standardized
        self.severity = severity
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

    public static let defaultRedactionCoverageThreshold: CGFloat = 0.60

    /// Exact 2D union coverage ratio (0...1) of `.redaction` items over `candidate.pixelRect`.
    public func coverageRatio(of candidate: RedactionCandidate) -> CGFloat {
        let target = candidate.pixelRect.standardized
        guard Self.isValidFinitePositiveRect(target) else { return 0 }
        let targetArea = (target.maxX - target.minX) * (target.maxY - target.minY)
        guard targetArea.isFinite, targetArea > 0 else { return 0 }

        struct Box {
            let minX: CGFloat
            let maxX: CGFloat
            let minY: CGFloat
            let maxY: CGFloat
        }

        var clipped: [Box] = []
        var xs: [CGFloat] = []

        for item in items {
            guard case .redaction(let rawRect, _, _, _) = item.payload else { continue }
            let rect = rawRect.standardized
            guard Self.isValidFinitePositiveRect(rect) else { continue }

            let minX = max(target.minX, rect.minX)
            let maxX = min(target.maxX, rect.maxX)
            let minY = max(target.minY, rect.minY)
            let maxY = min(target.maxY, rect.maxY)
            guard maxX > minX, maxY > minY else { continue }

            clipped.append(Box(minX: minX, maxX: maxX, minY: minY, maxY: maxY))
            xs.append(minX)
            xs.append(maxX)
        }

        guard !clipped.isEmpty else { return 0 }

        xs.sort()
        var uniqueX: [CGFloat] = []
        uniqueX.reserveCapacity(xs.count)
        for x in xs where uniqueX.last != x {
            uniqueX.append(x)
        }
        guard uniqueX.count >= 2 else { return 0 }

        clipped.sort { $0.minY < $1.minY }

        var coveredArea: CGFloat = 0
        for i in 0..<(uniqueX.count - 1) {
            let x0 = uniqueX[i]
            let x1 = uniqueX[i + 1]
            let dx = x1 - x0
            guard dx > 0 else { continue }

            var hasActiveInterval = false
            var currentStart: CGFloat = 0
            var currentEnd: CGFloat = 0
            var coveredY: CGFloat = 0

            for box in clipped where box.minX <= x0 && box.maxX >= x1 {
                if !hasActiveInterval {
                    hasActiveInterval = true
                    currentStart = box.minY
                    currentEnd = box.maxY
                } else if box.minY <= currentEnd {
                    if box.maxY > currentEnd {
                        currentEnd = box.maxY
                    }
                } else {
                    coveredY += currentEnd - currentStart
                    currentStart = box.minY
                    currentEnd = box.maxY
                }
            }

            if hasActiveInterval {
                coveredY += currentEnd - currentStart
                coveredArea += dx * coveredY
            }
        }

        let ratio = coveredArea / targetArea
        return min(1, max(0, ratio.isFinite ? ratio : 0))
    }

    public func isCandidateCovered(
        _ candidate: RedactionCandidate,
        threshold: CGFloat = defaultRedactionCoverageThreshold
    ) -> Bool {
        guard threshold.isFinite else { return false }
        let ratio = coverageRatio(of: candidate)
        if threshold <= 0 {
            return ratio >= 0
        }
        guard ratio > 0 else { return false }
        let tolerance = min(CGFloat(1e-9), threshold * 1e-9)
        return ratio + tolerance >= threshold
    }

    public func uncoveredCandidates(
        threshold: CGFloat = defaultRedactionCoverageThreshold
    ) -> [RedactionCandidate] {
        redactionCandidates.filter { !isCandidateCovered($0, threshold: threshold) }
    }

    public func uncoveredHighRiskCandidates(
        threshold: CGFloat = defaultRedactionCoverageThreshold
    ) -> [RedactionCandidate] {
        uncoveredCandidates(threshold: threshold).filter { $0.severity == .high }
    }

    @discardableResult
    public mutating func applyRedactionCandidates(
        style: RedactionStyle = .smartFill,
        threshold: CGFloat = defaultRedactionCoverageThreshold
    ) -> Int {
        var appendedCount = 0
        for candidate in redactionCandidates {
            let rect = candidate.pixelRect.standardized
            guard Self.isValidFinitePositiveRect(rect) else { continue }
            guard !isCandidateCovered(candidate, threshold: threshold) else { continue }
            items.append(
                AnnotationItem(
                    payload: .redaction(
                        rect: rect,
                        style: style,
                        source: .auto(ruleID: candidate.ruleID),
                        severity: candidate.severity
                    ),
                    style: .defaultAnnotation
                )
            )
            appendedCount += 1
        }
        if appendedCount > 0 {
            selectedItemID = nil
        }
        return appendedCount
    }

    private static func isValidFinitePositiveRect(_ rect: CGRect) -> Bool {
        !rect.isNull
            && !rect.isInfinite
            && rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.minX.isFinite
            && rect.maxX.isFinite
            && rect.minY.isFinite
            && rect.maxY.isFinite
            && rect.size.width > 0
            && rect.size.height > 0
            && rect.maxX > rect.minX
            && rect.maxY > rect.minY
    }
}
