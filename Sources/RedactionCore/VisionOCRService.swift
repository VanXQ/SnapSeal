import CanvasModel
import CoreGraphics
import Foundation
import os

public struct OCRRecognizedLine: Sendable, Equatable, Codable {
    public let text: String
    public let pixelRect: CGRect

    public init(text: String, pixelRect: CGRect) {
        self.text = text
        self.pixelRect = pixelRect.standardized
    }
}

public struct OCRResult: Sendable, Equatable, Codable {
    public let fullText: String
    public let lines: [OCRRecognizedLine]

    public init(fullText: String, lines: [OCRRecognizedLine]) {
        self.fullText = fullText
        self.lines = lines
    }
}

public protocol VisionOCRBackend: Sendable {
    func recognizeText(in backingStore: ImageBackingStore) async throws -> OCRResult
    func scanRedactionCandidates(
        in backingStore: ImageBackingStore,
        config: RedactionConfig,
        targetImageSize: CGSize?
    ) async throws -> [RedactionCandidate]
}

public enum VisionOCRService {
    public static let defaultScanMaxEdge: CGFloat = 2560
    public static let verticalTileOverlapPx: Int = 160
    public static let verticalTileMaxPayloadBytes: Int = 64 * 1024 * 1024

    private static let inProcessBackendLock = OSAllocatedUnfairLock<(any VisionOCRBackend)?>(initialState: nil)

    // MARK: - Backend & Out-of-Process Worker Lifecycle

    /// Registers an optional in-process Vision backend (used by `VisionEngine` tests or explicit fallback).
    public static func registerInProcessBackend(_ backend: (any VisionOCRBackend)?) {
        inProcessBackendLock.withLock { $0 = backend }
    }

    private static var inProcessBackend: (any VisionOCRBackend)? {
        inProcessBackendLock.withLock { $0 }
    }

    /// Configures the standalone `SnapSealVisionWorker` executable URL for auto-reaping Vision execution.
    /// Pass `nil` to disable out-of-process worker spawning.
    public static func configureWorkerExecutableURL(_ url: URL?, idleTimeoutSeconds: TimeInterval = 45) {
        VisionWorkerClient.shared.configure(executableURL: url, idleTimeoutSeconds: idleTimeoutSeconds)
    }

    /// Terminates any currently running Vision worker process immediately (for example on app quit).
    public static func shutdownWorker() {
        VisionWorkerClient.shared.shutdown()
    }

    // MARK: - Scan Image Downscaling

    /// Downscales oversized images proportionally so the longest edge is at most `maxEdge` pixels.
    /// Images already within `maxEdge` are returned unchanged (zero copy).
    public static func downscaledForScanning(
        _ backingStore: ImageBackingStore,
        maxEdge: CGFloat = defaultScanMaxEdge
    ) -> CGImage {
        let source = backingStore.cgImage
        let width = source.width
        let height = source.height
        let longest = max(width, height)
        guard maxEdge.isFinite, maxEdge > 0, width > 0, height > 0, CGFloat(longest) > maxEdge else {
            return source
        }

        let scale = maxEdge / CGFloat(longest)
        let targetWidth = max(1, Int((CGFloat(width) * scale).rounded()))
        let targetHeight = max(1, Int((CGFloat(height) * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return source
        }

        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? source
    }

    // MARK: - Coordinate Conversion

    /// Converts a Vision bottom-left normalized `[0, 1] x [0, 1]` bounding box into
    /// top-left Image Pixel Space `[0, W] x [0, H]`, optionally expanding by
    /// `max(2.0, 0.08 * rawHeight)` pixels on all four sides before clamping.
    public static func visionNormalizedRectToImagePixelRect(
        _ normalizedRect: CGRect,
        imageSize: CGSize,
        applyPadding: Bool = true
    ) -> CGRect {
        let width = imageSize.width
        let height = imageSize.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            return .zero
        }

        guard !normalizedRect.isNull,
              !normalizedRect.isInfinite,
              normalizedRect.origin.x.isFinite,
              normalizedRect.origin.y.isFinite,
              normalizedRect.size.width.isFinite,
              normalizedRect.size.height.isFinite else {
            return .zero
        }

        let rect = normalizedRect.standardized
        guard rect.minX.isFinite,
              rect.maxX.isFinite,
              rect.minY.isFinite,
              rect.maxY.isFinite,
              rect.size.width > 0,
              rect.size.height > 0 else {
            return .zero
        }

        let rawX = rect.origin.x * width
        let rawY = (1.0 - rect.origin.y - rect.size.height) * height
        let rawW = rect.size.width * width
        let rawH = rect.size.height * height

        guard rawX.isFinite, rawY.isFinite, rawW.isFinite, rawH.isFinite, rawW > 0, rawH > 0 else {
            return .zero
        }

        let pad: CGFloat = applyPadding ? max(2.0, 0.08 * rawH) : 0.0
        let minX = rawX - pad
        let minY = rawY - pad
        let maxX = rawX + rawW + pad
        let maxY = rawY + rawH + pad

        let clampedMinX = min(width, max(0, minX))
        let clampedMinY = min(height, max(0, minY))
        let clampedMaxX = min(width, max(0, maxX))
        let clampedMaxY = min(height, max(0, maxY))

        guard clampedMaxX > clampedMinX, clampedMaxY > clampedMinY else {
            return .zero
        }

        return CGRect(
            x: clampedMinX,
            y: clampedMinY,
            width: clampedMaxX - clampedMinX,
            height: clampedMaxY - clampedMinY
        )
    }

    // MARK: - Reading Order Sorting & Text Joining

    public static func sortLinesInReadingOrder(_ lines: [OCRRecognizedLine]) -> [OCRRecognizedLine] {
        let rows = groupIntoVisualRows(lines, rect: \.pixelRect) { lhs, rhs in
            lhs.text < rhs.text
        }
        return rows.flatMap { $0 }
    }

    public static func formatReadingOrderText(from lines: [OCRRecognizedLine]) -> String {
        sortAndFormatReadingOrderLines(lines).fullText
    }

    /// Groups, sorts, and joins OCR lines in visual reading order in a single pass.
    public static func sortAndFormatReadingOrderLines(
        _ lines: [OCRRecognizedLine]
    ) -> (lines: [OCRRecognizedLine], fullText: String) {
        let cleaned: [OCRRecognizedLine] = lines.compactMap { line in
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return OCRRecognizedLine(text: trimmed, pixelRect: line.pixelRect)
        }
        guard !cleaned.isEmpty else { return ([], "") }
        let rows = groupIntoVisualRows(cleaned, rect: \.pixelRect) { lhs, rhs in
            lhs.text < rhs.text
        }
        let sortedLines = rows.flatMap { $0 }
        let fullText = rows
            .map { row in row.map(\.text).joined(separator: " ") }
            .joined(separator: "\n")
        return (sortedLines, fullText)
    }

    public static func sortCandidatesInReadingOrder(
        _ candidates: [RedactionCandidate]
    ) -> [RedactionCandidate] {
        let rows = groupIntoVisualRows(candidates, rect: \.pixelRect) { lhs, rhs in
            if lhs.ruleID != rhs.ruleID { return lhs.ruleID < rhs.ruleID }
            return lhs.matchedText < rhs.matchedText
        }
        return rows.flatMap { $0 }
    }

    // MARK: - Vertical Tiling for Tall Scrolling Captures

    /// Computes overlapping vertical bands for tall scrolling captures so `defaultScanMaxEdge`
    /// downscaling never crushes text legibility and single-frame RGBA payloads stay well inside
    /// `VisionWorkerCodec.maxPayloadBytes`. Normal-aspect images return a single full-frame rect.
    public static func verticalTileRects(
        forPixelSize size: CGSize,
        maxEdge: CGFloat = defaultScanMaxEdge,
        overlapPx: Int = verticalTileOverlapPx,
        maxPayloadBytes: Int = verticalTileMaxPayloadBytes
    ) -> [CGRect] {
        let width = Int(size.width.rounded(.down))
        let height = Int(size.height.rounded(.down))
        guard width > 0, height > 0 else { return [] }

        let maxEdgeInt = max(256, Int(maxEdge.rounded(.down)))
        let safePayloadBudget = max(1 * 1024 * 1024, maxPayloadBytes)

        let rowBytesOverflow = width.multipliedReportingOverflow(by: 4)
        let totalBytesOverflow = rowBytesOverflow.overflow
            ? (partialValue: Int.max, overflow: true)
            : rowBytesOverflow.partialValue.multipliedReportingOverflow(by: height)

        let isTallScrollImage = (height > maxEdgeInt) && (Double(height) > Double(width) * 1.5)
        let exceedsPayloadBudget = totalBytesOverflow.overflow || totalBytesOverflow.partialValue > safePayloadBudget

        guard isTallScrollImage || exceedsPayloadBudget else {
            return [CGRect(x: 0, y: 0, width: width, height: height)]
        }

        let safeRowBytes = max(4, rowBytesOverflow.overflow ? Int.max : rowBytesOverflow.partialValue)
        let maxTileByBytes = max(512, safePayloadBudget / safeRowBytes)
        let idealTileHeight = min(maxEdgeInt, max(1600, Int((Double(width) * 1.5).rounded())))
        let tileHeight = max(512, min(height, min(idealTileHeight, maxTileByBytes)))
        let effectiveOverlap = min(max(32, overlapPx), max(0, tileHeight / 4))
        let step = max(1, tileHeight - effectiveOverlap)

        var tiles: [CGRect] = []
        var y = 0
        while y < height {
            let endY = min(height, y + tileHeight)
            let startY = (endY == height && height > tileHeight) ? max(0, height - tileHeight) : y
            if let last = tiles.last,
               Int(last.minY) == startY,
               Int(last.maxY) == endY {
                break
            }
            tiles.append(CGRect(x: 0, y: startY, width: width, height: endY - startY))
            if endY >= height {
                break
            }
            y += step
        }
        return tiles
    }

    // MARK: - Public Offline Vision Execution (Worker-Routed)

    public static func recognizeText(
        in backingStore: ImageBackingStore
    ) async throws -> OCRResult {
        try await recognizeText(
            in: backingStore,
            workerClient: VisionWorkerClient.shared,
            backend: inProcessBackend
        )
    }

    public static func scanRedactionCandidates(
        in backingStore: ImageBackingStore,
        config: RedactionConfig = .default
    ) async throws -> [RedactionCandidate] {
        try await scanRedactionCandidates(
            in: backingStore,
            config: config,
            workerClient: VisionWorkerClient.shared,
            backend: inProcessBackend
        )
    }

    internal static func recognizeText(
        in backingStore: ImageBackingStore,
        workerClient: VisionWorkerClient,
        backend: (any VisionOCRBackend)?
    ) async throws -> OCRResult {
        try Task.checkCancellation()

        let imageSize = backingStore.pixelSize
        guard imageSize.width > 0, imageSize.height > 0 else {
            return OCRResult(fullText: "", lines: [])
        }

        let tiles = verticalTileRects(forPixelSize: imageSize)
        if tiles.count <= 1 {
            return try await recognizeTextSingleTile(
                in: backingStore,
                workerClient: workerClient,
                backend: backend
            )
        }

        let fullBounds = CGRect(origin: .zero, size: imageSize)
        var aggregatedLines: [OCRRecognizedLine] = []

        for tileRect in tiles {
            try Task.checkCancellation()
            guard let tileImage = backingStore.cgImage.cropping(to: tileRect) else {
                throw VisionWorkerError.invalidImageData
            }
            let tileBacking = ImageBackingStore(cgImage: tileImage, scaleFactor: backingStore.scaleFactor)
            let tileResult = try await recognizeTextSingleTile(
                in: tileBacking,
                workerClient: workerClient,
                backend: backend
            )
            let offsetY = tileRect.origin.y
            for line in tileResult.lines {
                let shifted = line.pixelRect
                    .offsetBy(dx: 0, dy: offsetY)
                    .intersection(fullBounds)
                guard !shifted.isNull, shifted.width > 0, shifted.height > 0 else { continue }
                aggregatedLines.append(OCRRecognizedLine(text: line.text, pixelRect: shifted))
            }
        }

        let deduped = deduplicateTiledOCRLines(aggregatedLines)
        let formatted = sortAndFormatReadingOrderLines(deduped)
        return OCRResult(fullText: formatted.fullText, lines: formatted.lines)
    }

    private static func recognizeTextSingleTile(
        in backingStore: ImageBackingStore,
        workerClient: VisionWorkerClient,
        backend: (any VisionOCRBackend)?
    ) async throws -> OCRResult {
        if workerClient.isConfigured {
            do {
                return try await workerClient.recognizeText(in: backingStore)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if let backend {
                    return try await backend.recognizeText(in: backingStore)
                }
                throw error
            }
        }

        if let backend {
            return try await backend.recognizeText(in: backingStore)
        }

        throw VisionWorkerError.spawnFailed(
            "Neither SnapSealVisionWorker nor an in-process Vision backend is configured."
        )
    }

    internal static func scanRedactionCandidates(
        in backingStore: ImageBackingStore,
        config: RedactionConfig = .default,
        workerClient: VisionWorkerClient,
        backend: (any VisionOCRBackend)?
    ) async throws -> [RedactionCandidate] {
        try Task.checkCancellation()

        let imageSize = backingStore.pixelSize
        guard imageSize.width > 0, imageSize.height > 0 else {
            return []
        }

        let tiles = verticalTileRects(forPixelSize: imageSize)
        if tiles.count <= 1 {
            return try await scanRedactionCandidatesSingleTile(
                in: backingStore,
                config: config,
                workerClient: workerClient,
                backend: backend
            )
        }

        let fullBounds = CGRect(origin: .zero, size: imageSize)
        var aggregated: [RedactionCandidate] = []

        for tileRect in tiles {
            try Task.checkCancellation()
            guard let tileImage = backingStore.cgImage.cropping(to: tileRect) else {
                throw VisionWorkerError.invalidImageData
            }
            let tileBacking = ImageBackingStore(cgImage: tileImage, scaleFactor: backingStore.scaleFactor)
            let tileCandidates = try await scanRedactionCandidatesSingleTile(
                in: tileBacking,
                config: config,
                workerClient: workerClient,
                backend: backend
            )
            let offsetY = tileRect.origin.y
            for candidate in tileCandidates {
                let shifted = candidate.pixelRect
                    .offsetBy(dx: 0, dy: offsetY)
                    .intersection(fullBounds)
                guard !shifted.isNull, shifted.width > 0, shifted.height > 0 else { continue }
                aggregated.append(
                    RedactionCandidate(
                        id: candidate.id,
                        ruleID: candidate.ruleID,
                        label: candidate.label,
                        matchedText: candidate.matchedText,
                        pixelRect: shifted,
                        severity: candidate.severity
                    )
                )
            }
        }

        return deduplicateTiledCandidates(aggregated)
    }

    private static func scanRedactionCandidatesSingleTile(
        in backingStore: ImageBackingStore,
        config: RedactionConfig,
        workerClient: VisionWorkerClient,
        backend: (any VisionOCRBackend)?
    ) async throws -> [RedactionCandidate] {
        if workerClient.isConfigured {
            do {
                return try await workerClient.scanRedactionCandidates(
                    in: backingStore,
                    config: config
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if let backend {
                    return try await backend.scanRedactionCandidates(
                        in: backingStore,
                        config: config,
                        targetImageSize: nil
                    )
                }
                throw error
            }
        }

        if let backend {
            return try await backend.scanRedactionCandidates(
                in: backingStore,
                config: config,
                targetImageSize: nil
            )
        }

        throw VisionWorkerError.spawnFailed(
            "Neither SnapSealVisionWorker nor an in-process Vision backend is configured."
        )
    }

    /// Merges only trusted duplicates across overlapping vertical tiles (same `ruleID`,
    /// spatially overlapping seam boxes, and identical or substring-compatible matched text)
    /// into their **union bounding box** (preserving full coverage and the longer matched text).
    /// Distinct texts are NEVER dropped, even when they share a `ruleID` and partially intersect.
    internal static func deduplicateTiledCandidates(
        _ candidates: [RedactionCandidate]
    ) -> [RedactionCandidate] {
        guard candidates.count > 1 else {
            return sortCandidatesInReadingOrder(candidates)
        }

        let sorted = candidates.sorted { lhs, rhs in
            if lhs.severity != rhs.severity {
                return severityRank(lhs.severity) > severityRank(rhs.severity)
            }
            let a = lhs.pixelRect.standardized
            let b = rhs.pixelRect.standardized
            if a.minY != b.minY { return a.minY < b.minY }
            if a.minX != b.minX { return a.minX < b.minX }
            if lhs.matchedText.count != rhs.matchedText.count {
                return lhs.matchedText.count > rhs.matchedText.count
            }
            return (a.width * a.height) > (b.width * b.height)
        }

        var kept: [RedactionCandidate] = []
        kept.reserveCapacity(sorted.count)

        for candidate in sorted {
            let rect = candidate.pixelRect.standardized
            if let matchIndex = kept.firstIndex(where: { existing in
                shouldMergeTiledCandidate(existing, with: candidate)
            }) {
                let existing = kept[matchIndex]
                let mergedRect = existing.pixelRect.standardized.union(rect)
                let mergedText = candidate.matchedText.count > existing.matchedText.count
                    ? candidate.matchedText
                    : existing.matchedText
                let mergedSeverity = severityRank(candidate.severity) > severityRank(existing.severity)
                    ? candidate.severity
                    : existing.severity
                let mergedLabel = candidate.matchedText.count > existing.matchedText.count
                    ? candidate.label
                    : existing.label
                kept[matchIndex] = RedactionCandidate(
                    id: existing.id,
                    ruleID: existing.ruleID,
                    label: mergedLabel,
                    matchedText: mergedText,
                    pixelRect: mergedRect,
                    severity: mergedSeverity
                )
            } else {
                kept.append(candidate)
            }
        }

        return sortCandidatesInReadingOrder(kept)
    }

    private static func shouldMergeTiledCandidate(
        _ existing: RedactionCandidate,
        with incoming: RedactionCandidate
    ) -> Bool {
        guard existing.ruleID == incoming.ruleID else {
            return false
        }

        // Strict text-compatibility gate: distinct secrets/values must NEVER be merged or dropped.
        let tA = existing.matchedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let tB = incoming.matchedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tA.isEmpty, !tB.isEmpty else {
            return false
        }
        let textCompatible = (tA == tB) || tA.contains(tB) || tB.contains(tA)
        guard textCompatible else {
            return false
        }

        let rA = existing.pixelRect.standardized
        let rB = incoming.pixelRect.standardized
        let intersection = rA.intersection(rB)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
            return false
        }

        let minH = min(rA.height, rB.height)
        let minW = min(rA.width, rB.width)
        guard minH > 0, minW > 0 else {
            return false
        }
        let verticalOverlapRatio = intersection.height / minH
        let horizontalOverlapRatio = intersection.width / minW

        // Require substantial vertical alignment (same line across tile overlap) and horizontal overlap.
        return verticalOverlapRatio >= 0.40 && horizontalOverlapRatio >= 0.20
    }

    internal static func deduplicateTiledOCRLines(
        _ lines: [OCRRecognizedLine]
    ) -> [OCRRecognizedLine] {
        guard lines.count > 1 else { return lines }

        var kept: [OCRRecognizedLine] = []
        kept.reserveCapacity(lines.count)

        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let rect = line.pixelRect.standardized

            if let matchIndex = kept.firstIndex(where: { existing in
                let sameOrSubstring = (existing.text == trimmed)
                    || existing.text.contains(trimmed)
                    || trimmed.contains(existing.text)
                guard sameOrSubstring else { return false }
                let er = existing.pixelRect.standardized
                let minH = min(er.height, rect.height)
                let minW = min(er.width, rect.width)
                let vOverlap = min(er.maxY, rect.maxY) - max(er.minY, rect.minY)
                let hOverlap = min(er.maxX, rect.maxX) - max(er.minX, rect.minX)
                guard minH > 0, minW > 0 else {
                    return abs(er.midY - rect.midY) <= 2.0 && abs(er.midX - rect.midX) <= 2.0
                }
                return (vOverlap >= 0.5 * minH) && (hOverlap >= 0.5 * minW)
            }) {
                let existing = kept[matchIndex]
                let mergedRect = existing.pixelRect.standardized.union(rect)
                let mergedText = trimmed.count > existing.text.count ? trimmed : existing.text
                kept[matchIndex] = OCRRecognizedLine(text: mergedText, pixelRect: mergedRect)
            } else {
                kept.append(OCRRecognizedLine(text: trimmed, pixelRect: rect))
            }
        }
        return kept
    }

    private static func severityRank(_ severity: RedactionSeverity) -> Int {
        switch severity {
        case .high: return 3
        case .medium: return 2
        case .user: return 1
        }
    }

    // MARK: - Private Helpers

    private struct VisualRow<Element> {
        var items: [Element]
        var sumMinY: CGFloat
        var sumMaxY: CGFloat
        var minY: CGFloat
        var minX: CGFloat

        var representativeBand: CGRect {
            let count = CGFloat(items.count)
            let avgMinY = sumMinY / count
            let avgMaxY = sumMaxY / count
            return CGRect(x: 0, y: avgMinY, width: 1, height: max(0, avgMaxY - avgMinY))
        }
    }

    private static func areOnSameVisualRow(_ a: CGRect, _ b: CGRect) -> Bool {
        let minHeight = min(a.height, b.height)
        guard minHeight > 0 else {
            return abs(a.midY - b.midY) <= 1.0
        }
        let verticalOverlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return verticalOverlap >= 0.5 * minHeight
    }

    private static func groupIntoVisualRows<Element>(
        _ elements: [Element],
        rect: (Element) -> CGRect,
        tieBreaker: (Element, Element) -> Bool
    ) -> [[Element]] {
        guard !elements.isEmpty else { return [] }

        // Pre-sort deterministically so grouping is independent of input order.
        let ordered = elements.sorted { lhs, rhs in
            let a = rect(lhs).standardized
            let b = rect(rhs).standardized
            if a.minY != b.minY { return a.minY < b.minY }
            if a.minX != b.minX { return a.minX < b.minX }
            if a.maxY != b.maxY { return a.maxY < b.maxY }
            if a.maxX != b.maxX { return a.maxX < b.maxX }
            return tieBreaker(lhs, rhs)
        }

        var rows: [VisualRow<Element>] = []
        for element in ordered {
            let r = rect(element).standardized
            var bestRowIndex: Int?
            var bestMidYDelta = CGFloat.greatestFiniteMagnitude

            for index in rows.indices {
                let fitsAllItems = rows[index].items.allSatisfy { existing in
                    areOnSameVisualRow(rect(existing).standardized, r)
                }
                if fitsAllItems {
                    let delta = abs(rows[index].representativeBand.midY - r.midY)
                    if delta < bestMidYDelta {
                        bestMidYDelta = delta
                        bestRowIndex = index
                    }
                }
            }

            if let rowIndex = bestRowIndex {
                rows[rowIndex].items.append(element)
                rows[rowIndex].sumMinY += r.minY
                rows[rowIndex].sumMaxY += r.maxY
                rows[rowIndex].minY = min(rows[rowIndex].minY, r.minY)
                rows[rowIndex].minX = min(rows[rowIndex].minX, r.minX)
            } else {
                rows.append(
                    VisualRow(
                        items: [element],
                        sumMinY: r.minY,
                        sumMaxY: r.maxY,
                        minY: r.minY,
                        minX: r.minX
                    )
                )
            }
        }

        // Sort rows top-to-bottom (`minY` ascending, tie-break `minX` ascending)
        rows.sort { lhs, rhs in
            if lhs.minY != rhs.minY { return lhs.minY < rhs.minY }
            return lhs.minX < rhs.minX
        }

        // Sort items within each row left-to-right (`minX` ascending)
        return rows.map { row in
            row.items.sorted { lhs, rhs in
                let a = rect(lhs).standardized
                let b = rect(rhs).standardized
                if a.minX != b.minX { return a.minX < b.minX }
                if a.minY != b.minY { return a.minY < b.minY }
                if a.maxX != b.maxX { return a.maxX < b.maxX }
                if a.maxY != b.maxY { return a.maxY < b.maxY }
                return tieBreaker(lhs, rhs)
            }
        }
    }
}
