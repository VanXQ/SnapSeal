import CoreGraphics
import Foundation

/// A sensitive-information candidate detected by offline Vision OCR and rule matching.
public struct RedactionCandidate: Sendable, Equatable, Identifiable, Codable {
    public let id: UUID
    public let ruleID: String
    public let label: String
    public let matchedText: String
    public let pixelRect: CGRect
    public let severity: RedactionSeverity
    /// Original per-tile bounding boxes merged into `pixelRect` during cross-band deduplication.
    /// Empty for unmerged candidates; when non-empty, export coverage checks validate each original
    /// member rect independently so slight cross-band horizontal offsets cannot dilute coverage.
    public let memberRects: [CGRect]

    public var requiredCoverageRects: [CGRect] {
        memberRects.isEmpty ? [pixelRect] : memberRects
    }

    public init(
        id: UUID = UUID(),
        ruleID: String,
        label: String,
        matchedText: String,
        pixelRect: CGRect,
        severity: RedactionSeverity,
        memberRects: [CGRect] = []
    ) {
        self.id = id
        self.ruleID = ruleID
        self.label = label
        self.matchedText = matchedText
        self.pixelRect = pixelRect.standardized
        self.severity = severity
        self.memberRects = memberRects.map(\.standardized)
    }

    private enum CodingKeys: String, CodingKey {
        case id, ruleID, label, matchedText, pixelRect, severity, memberRects
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            ruleID: try container.decode(String.self, forKey: .ruleID),
            label: try container.decode(String.self, forKey: .label),
            matchedText: try container.decode(String.self, forKey: .matchedText),
            pixelRect: try container.decode(CGRect.self, forKey: .pixelRect),
            severity: try container.decode(RedactionSeverity.self, forKey: .severity),
            memberRects: try container.decodeIfPresent([CGRect].self, forKey: .memberRects) ?? []
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(ruleID, forKey: .ruleID)
        try container.encode(label, forKey: .label)
        try container.encode(matchedText, forKey: .matchedText)
        try container.encode(pixelRect, forKey: .pixelRect)
        try container.encode(severity, forKey: .severity)
        if !memberRects.isEmpty {
            try container.encode(memberRects, forKey: .memberRects)
        }
    }
}

/// Explicit fail-closed redaction scan state bound to a `CanvasDocument` base image identity
/// (`documentID`) and monotonic scan generation.
public enum RedactionScanState: Sendable, Equatable, Codable {
    case unverified
    case pending(documentID: UUID, generation: UInt64)
    case succeeded(documentID: UUID, generation: UInt64)
    case failed(documentID: UUID, generation: UInt64, reason: String)
    case cancelled(documentID: UUID, generation: UInt64)

    public func isVerifiedSucceeded(
        forDocumentID documentID: UUID,
        generation: UInt64? = nil
    ) -> Bool {
        guard case .succeeded(let boundID, let gen) = self, boundID == documentID else {
            return false
        }
        if let generation {
            return gen == generation
        }
        return true
    }

    public var isPending: Bool {
        if case .pending = self { return true }
        return false
    }

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    public var isCancelled: Bool {
        if case .cancelled = self { return true }
        return false
    }

    public var generation: UInt64 {
        switch self {
        case .unverified:
            return 0
        case .pending(_, let gen),
             .succeeded(_, let gen),
             .failed(_, let gen, _),
             .cancelled(_, let gen):
            return gen
        }
    }
}

/// Specific reason an export (copy/save) is blocked by the fail-closed redaction guard.
public enum RedactionExportBlockReason: Sendable, Equatable {
    case uncoveredHighRisk(count: Int)
    case scanPending
    case scanFailed
    case scanCancelled
    case scanUnverified
}

/// Unified fail-closed export gate decision shared across editors and desktop pins.
public enum RedactionExportGuardDecision: Sendable, Equatable {
    case allow
    case block(RedactionExportBlockReason)
}

/// Single source of truth shared between capture editing and desktop pinning.
public struct CanvasDocument: Sendable, Equatable, Identifiable, Codable {
    public let id: UUID
    /// Physical pixel dimensions of the underlying base image.
    public let baseImageSize: CGSize
    public let baseScaleFactor: CGFloat
    public var items: [AnnotationItem]
    public var selectedItemID: UUID?
    public var redactionCandidates: [RedactionCandidate]
    public var redactionScanState: RedactionScanState

    public init(
        id: UUID = UUID(),
        baseImageSize: CGSize,
        baseScaleFactor: CGFloat,
        items: [AnnotationItem] = [],
        selectedItemID: UUID? = nil,
        redactionCandidates: [RedactionCandidate] = [],
        redactionScanState: RedactionScanState? = nil
    ) {
        self.id = id
        self.baseImageSize = baseImageSize
        self.baseScaleFactor = max(1.0, baseScaleFactor)
        self.items = items
        self.selectedItemID = selectedItemID
        self.redactionCandidates = redactionCandidates
        if let redactionScanState {
            self.redactionScanState = redactionScanState
        } else if !redactionCandidates.isEmpty {
            self.redactionScanState = .succeeded(documentID: id, generation: 0)
        } else {
            self.redactionScanState = .unverified
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, baseImageSize, baseScaleFactor, items, selectedItemID, redactionCandidates, redactionScanState
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let candidates = try container.decode([RedactionCandidate].self, forKey: .redactionCandidates)
        // Legacy archives predating `redactionScanState` cannot prove scan completeness even when
        // prior `redactionCandidates` are present, so decode missing scan state fail-closed as `.unverified`.
        let decodedScanState = try container.decodeIfPresent(RedactionScanState.self, forKey: .redactionScanState) ?? .unverified
        self.init(
            id: id,
            baseImageSize: try container.decode(CGSize.self, forKey: .baseImageSize),
            baseScaleFactor: try container.decode(CGFloat.self, forKey: .baseScaleFactor),
            items: try container.decode([AnnotationItem].self, forKey: .items),
            selectedItemID: try container.decodeIfPresent(UUID.self, forKey: .selectedItemID),
            redactionCandidates: candidates,
            redactionScanState: decodedScanState
        )
    }

    /// Evaluates whether exporting (copying/saving) this document is allowed under fail-closed
    /// redaction guard rules. Scan-state checks strictly precede uncovered-candidate checks so
    /// stale candidates from a prior generation never downgrade a pending/failed/cancelled scan.
    public func evaluateRedactionExportGuard(
        guardEnabled: Bool,
        expectedGeneration: UInt64? = nil
    ) -> RedactionExportGuardDecision {
        guard guardEnabled else {
            return .allow
        }

        switch redactionScanState {
        case .pending:
            return .block(.scanPending)
        case .failed:
            return .block(.scanFailed)
        case .cancelled:
            return .block(.scanCancelled)
        case .unverified:
            return .block(.scanUnverified)
        case .succeeded(let boundDocumentID, let generation):
            guard boundDocumentID == id else {
                return .block(.scanUnverified)
            }
            if let expectedGeneration, generation != expectedGeneration {
                return .block(.scanPending)
            }
            let uncoveredHighCount = uncoveredHighRiskCandidates().count
            if uncoveredHighCount > 0 {
                return .block(.uncoveredHighRisk(count: uncoveredHighCount))
            }
            return .allow
        }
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

    /// Conservative 2D union coverage ratio (0...1) of `.redaction` items over `candidate`.
    /// For cross-band merged candidates retaining `memberRects`, returns the minimum coverage
    /// across all original member rects so partial masking cannot dilute per-member protection.
    public func coverageRatio(of candidate: RedactionCandidate) -> CGFloat {
        let targets = candidate.requiredCoverageRects
        var minimumRatio: CGFloat = 1
        for targetRect in targets {
            let ratio = coverageRatio(ofRect: targetRect)
            if ratio < minimumRatio {
                minimumRatio = ratio
            }
        }
        return minimumRatio
    }

    /// Exact 2D union coverage ratio (0...1) of `.redaction` items over a single pixel rect.
    public func coverageRatio(ofRect rawTarget: CGRect) -> CGFloat {
        let target = rawTarget.standardized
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
        let tolerance = threshold > 0 ? min(CGFloat(1e-9), threshold * 1e-9) : 0
        return candidate.requiredCoverageRects.allSatisfy { targetRect in
            let ratio = coverageRatio(ofRect: targetRect)
            if threshold <= 0 {
                return ratio >= 0
            }
            guard ratio > 0 else { return false }
            return ratio + tolerance >= threshold
        }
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
