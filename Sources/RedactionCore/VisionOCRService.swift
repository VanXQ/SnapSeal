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
        var aggregatedLines: [TiledOCRLine] = []

        for (bandIndex, tileRect) in tiles.enumerated() {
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
                aggregatedLines.append(
                    TiledOCRLine(
                        bandIndex: bandIndex,
                        line: OCRRecognizedLine(text: line.text, pixelRect: shifted)
                    )
                )
            }
        }

        let deduped = deduplicateTiledOCRLines(aggregatedLines, tiles: tiles)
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
        var aggregated: [TiledRedactionCandidate] = []

        for (bandIndex, tileRect) in tiles.enumerated() {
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
                    TiledRedactionCandidate(
                        bandIndex: bandIndex,
                        candidate: RedactionCandidate(
                            id: candidate.id,
                            ruleID: candidate.ruleID,
                            label: candidate.label,
                            matchedText: candidate.matchedText,
                            pixelRect: shifted,
                            severity: candidate.severity
                        )
                    )
                )
            }
        }

        return deduplicateTiledCandidates(aggregated, tiles: tiles)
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

    internal struct TiledRedactionCandidate: Sendable, Equatable {
        let bandIndex: Int
        let candidate: RedactionCandidate
    }

    internal struct TiledOCRLine: Sendable, Equatable {
        let bandIndex: Int
        let line: OCRRecognizedLine
    }

    private struct MergedTiledCandidate {
        var candidate: RedactionCandidate
        var members: [(bandIndex: Int, rect: CGRect, matchedText: String)]
    }

    private struct MergedTiledOCRLine {
        var line: OCRRecognizedLine
        var members: [(bandIndex: Int, rect: CGRect, text: String)]
    }

    /// Merges ONLY trusted cross-band seam duplicates between adjacent vertical tiles
    /// (`abs(bandA - bandB) == 1`) inside their shared overlap interval:
    /// - Never merges candidates originating from the same tile band (preventing independent
    ///   horizontally offset high-risk secrets from collapsing into a wider box that dilutes
    ///   per-secret coverage checks).
    /// - For non-equal substring pairs across adjacent bands, requires explicit seam-truncation
    ///   evidence (shorter box sits at/near its tile cut edge and is horizontally contained
    ///   within the fuller box without expanding coverage width).
    /// - Distinct texts are NEVER merged or dropped.
    internal static func deduplicateTiledCandidates(
        _ items: [TiledRedactionCandidate],
        tiles: [CGRect]
    ) -> [RedactionCandidate] {
        guard items.count > 1 else {
            return sortCandidatesInReadingOrder(items.map(\.candidate))
        }

        let sorted = items.sorted { lhs, rhs in
            if lhs.candidate.severity != rhs.candidate.severity {
                return severityRank(lhs.candidate.severity) > severityRank(rhs.candidate.severity)
            }
            let a = lhs.candidate.pixelRect.standardized
            let b = rhs.candidate.pixelRect.standardized
            if a.minY != b.minY { return a.minY < b.minY }
            if a.minX != b.minX { return a.minX < b.minX }
            if lhs.bandIndex != rhs.bandIndex { return lhs.bandIndex < rhs.bandIndex }
            if lhs.candidate.matchedText.count != rhs.candidate.matchedText.count {
                return lhs.candidate.matchedText.count > rhs.candidate.matchedText.count
            }
            return (a.width * a.height) > (b.width * b.height)
        }

        var kept: [MergedTiledCandidate] = []
        kept.reserveCapacity(sorted.count)

        for item in sorted {
            let rect = item.candidate.pixelRect.standardized
            if let matchIndex = kept.firstIndex(where: { existing in
                shouldMergeTiledEntry(existing, with: item, tiles: tiles)
            }) {
                var existing = kept[matchIndex]
                let mergedRect = existing.candidate.pixelRect.standardized.union(rect)
                let useIncomingText = item.candidate.matchedText.count > existing.candidate.matchedText.count
                let mergedText = useIncomingText
                    ? item.candidate.matchedText
                    : existing.candidate.matchedText
                let mergedSeverity = severityRank(item.candidate.severity) > severityRank(existing.candidate.severity)
                    ? item.candidate.severity
                    : existing.candidate.severity
                let mergedLabel = useIncomingText
                    ? item.candidate.label
                    : existing.candidate.label
                let mergedMemberRects = existing.candidate.requiredCoverageRects
                    + item.candidate.requiredCoverageRects
                existing.candidate = RedactionCandidate(
                    id: existing.candidate.id,
                    ruleID: existing.candidate.ruleID,
                    label: mergedLabel,
                    matchedText: mergedText,
                    pixelRect: mergedRect,
                    severity: mergedSeverity,
                    memberRects: mergedMemberRects
                )
                existing.members.append((bandIndex: item.bandIndex, rect: rect, matchedText: item.candidate.matchedText))
                kept[matchIndex] = existing
            } else {
                kept.append(
                    MergedTiledCandidate(
                        candidate: item.candidate,
                        members: [(bandIndex: item.bandIndex, rect: rect, matchedText: item.candidate.matchedText)]
                    )
                )
            }
        }

        return sortCandidatesInReadingOrder(kept.map(\.candidate))
    }

    private static func adjacentSeamInterval(
        bandA: Int,
        bandB: Int,
        tiles: [CGRect]
    ) -> (minY: CGFloat, maxY: CGFloat, upperBand: Int, lowerBand: Int)? {
        guard abs(bandA - bandB) == 1 else { return nil }
        let upperBand = min(bandA, bandB)
        let lowerBand = max(bandA, bandB)
        guard upperBand >= 0, lowerBand < tiles.count else { return nil }
        let seamMinY = tiles[lowerBand].minY
        let seamMaxY = tiles[upperBand].maxY
        guard seamMaxY > seamMinY else { return nil }
        return (minY: seamMinY, maxY: seamMaxY, upperBand: upperBand, lowerBand: lowerBand)
    }

    private static func intersectsVerticalInterval(_ rect: CGRect, minY: CGFloat, maxY: CGFloat) -> Bool {
        rect.maxY > minY && rect.minY < maxY
    }

    private static func shouldMergeCrossBandBoxes(
        bandA: Int,
        rectA: CGRect,
        textA: String,
        bandB: Int,
        rectB: CGRect,
        textB: String,
        tiles: [CGRect]
    ) -> Bool {
        guard let seam = adjacentSeamInterval(bandA: bandA, bandB: bandB, tiles: tiles) else {
            return false
        }

        let rA = rectA.standardized
        let rB = rectB.standardized
        // Both detections MUST intersect the shared overlap seam between adjacent bands.
        guard intersectsVerticalInterval(rA, minY: seam.minY, maxY: seam.maxY),
              intersectsVerticalInterval(rB, minY: seam.minY, maxY: seam.maxY) else {
            return false
        }

        let tA = textA.trimmingCharacters(in: .whitespacesAndNewlines)
        let tB = textB.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tA.isEmpty, !tB.isEmpty else {
            return false
        }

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
        guard verticalOverlapRatio >= 0.40 else {
            return false
        }

        let unionRect = rA.union(rB)

        // Exact equal text across an adjacent overlap seam: require tight horizontal alignment
        // so horizontally offset identical secrets are never merged.
        if tA == tB {
            let hOverlapMin = intersection.width / minW
            let hIoU = unionRect.width > 0 ? (intersection.width / unionRect.width) : 0
            return hOverlapMin >= 0.75 && hIoU >= 0.65
        }

        // Strict substring across an adjacent overlap seam: require explicit seam-truncation
        // evidence on the shorter box AND horizontal containment inside the fuller box so
        // independent boxes can never collapse and dilute coverage checks.
        let shorterBand: Int
        let shorterRect: CGRect
        let longerRect: CGRect
        if tA.contains(tB) {
            shorterBand = bandB
            shorterRect = rB
            longerRect = rA
        } else if tB.contains(tA) {
            shorterBand = bandA
            shorterRect = rA
            longerRect = rB
        } else {
            return false
        }

        let seamEdgeTolerance = max(16.0, 0.75 * max(rA.height, rB.height))
        let hasSeamTruncationEvidence: Bool
        if shorterBand == seam.upperBand {
            // Clipped near bottom cut edge of the upper tile (`seam.maxY`).
            hasSeamTruncationEvidence = (seam.maxY - shorterRect.maxY) <= seamEdgeTolerance
                && shorterRect.maxY <= seam.maxY + 1.0
        } else {
            // Clipped near top cut edge of the lower tile (`seam.minY`).
            hasSeamTruncationEvidence = (shorterRect.minY - seam.minY) <= seamEdgeTolerance
                && shorterRect.minY >= seam.minY - 1.0
        }
        guard hasSeamTruncationEvidence else {
            return false
        }

        let shorterContainedHorizontally = (intersection.width / shorterRect.width) >= 0.75
        let noHorizontalExpansion = unionRect.width <= (longerRect.width * 1.15 + 8.0)
        return shorterContainedHorizontally && noHorizontalExpansion
    }

    private static func shouldMergeTiledEntry(
        _ existing: MergedTiledCandidate,
        with incoming: TiledRedactionCandidate,
        tiles: [CGRect]
    ) -> Bool {
        guard existing.candidate.ruleID == incoming.candidate.ruleID else {
            return false
        }
        // Strictly forbid merging any two candidates from the same tile band and require
        // compatibility with ALL existing members (`allSatisfy`), mathematically eliminating
        // 0 -> 1 -> 2 transitive multi-band chains.
        guard !existing.members.isEmpty,
              !existing.members.contains(where: { $0.bandIndex == incoming.bandIndex }) else {
            return false
        }

        let incomingRect = incoming.candidate.pixelRect.standardized
        return existing.members.allSatisfy { member in
            shouldMergeCrossBandBoxes(
                bandA: member.bandIndex,
                rectA: member.rect,
                textA: member.matchedText,
                bandB: incoming.bandIndex,
                rectB: incomingRect,
                textB: incoming.candidate.matchedText,
                tiles: tiles
            )
        }
    }

    internal static func deduplicateTiledOCRLines(
        _ items: [TiledOCRLine],
        tiles: [CGRect]
    ) -> [OCRRecognizedLine] {
        guard items.count > 1 else {
            return items.compactMap { item in
                let trimmed = item.line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return OCRRecognizedLine(text: trimmed, pixelRect: item.line.pixelRect.standardized)
            }
        }

        var kept: [MergedTiledOCRLine] = []
        kept.reserveCapacity(items.count)

        for item in items {
            let trimmed = item.line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let rect = item.line.pixelRect.standardized

            if let matchIndex = kept.firstIndex(where: { existing in
                guard !existing.members.isEmpty,
                      !existing.members.contains(where: { $0.bandIndex == item.bandIndex }) else {
                    return false
                }
                return existing.members.allSatisfy { member in
                    shouldMergeCrossBandBoxes(
                        bandA: member.bandIndex,
                        rectA: member.rect,
                        textA: member.text,
                        bandB: item.bandIndex,
                        rectB: rect,
                        textB: trimmed,
                        tiles: tiles
                    )
                }
            }) {
                var existing = kept[matchIndex]
                let mergedRect = existing.line.pixelRect.standardized.union(rect)
                let mergedText = trimmed.count > existing.line.text.count ? trimmed : existing.line.text
                existing.line = OCRRecognizedLine(text: mergedText, pixelRect: mergedRect)
                existing.members.append((bandIndex: item.bandIndex, rect: rect, text: trimmed))
                kept[matchIndex] = existing
            } else {
                kept.append(
                    MergedTiledOCRLine(
                        line: OCRRecognizedLine(text: trimmed, pixelRect: rect),
                        members: [(bandIndex: item.bandIndex, rect: rect, text: trimmed)]
                    )
                )
            }
        }
        return kept.map(\.line)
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
