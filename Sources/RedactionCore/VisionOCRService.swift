import CanvasModel
import CoreGraphics
import Foundation
import Vision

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

/// Thread-safe cancellation bridge that forwards Swift structured task cancellation
/// to an in-flight `VNRequest.cancel()` call.
private final class VisionRequestCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var request: VNRequest?

    func register(_ request: VNRequest) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            return false
        }
        self.request = request
        return true
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        self.request = nil
    }

    func cancel() {
        let requestToCancel: VNRequest?
        lock.lock()
        isCancelled = true
        requestToCancel = request
        request = nil
        lock.unlock()

        requestToCancel?.cancel()
    }
}

public enum VisionOCRService {
    private static let recognitionLanguages = ["zh-Hans", "en-US"]
    internal static let defaultScanMaxEdge: CGFloat = 2560

    // MARK: - Out-of-Process Worker Lifecycle

    /// Configures an out-of-process `--vision-worker` executable URL for auto-reaping Vision execution.
    /// Pass `nil` to run Vision strictly in-process (default for unit tests).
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
    internal static func downscaledForScanning(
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
        let cleaned: [OCRRecognizedLine] = lines.compactMap { line in
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return OCRRecognizedLine(text: trimmed, pixelRect: line.pixelRect)
        }
        guard !cleaned.isEmpty else { return "" }
        let rows = groupIntoVisualRows(cleaned, rect: \.pixelRect) { lhs, rhs in
            lhs.text < rhs.text
        }
        return rows
            .map { row in row.map(\.text).joined(separator: " ") }
            .joined(separator: "\n")
    }

    // MARK: - Public Offline Vision Execution (Worker-Routed with Transparent In-Process Fallback)

    public static func recognizeText(
        in backingStore: ImageBackingStore
    ) async throws -> OCRResult {
        try Task.checkCancellation()

        let imageSize = backingStore.pixelSize
        guard imageSize.width > 0, imageSize.height > 0 else {
            return OCRResult(fullText: "", lines: [])
        }

        if VisionWorkerClient.shared.isConfigured {
            do {
                return try await VisionWorkerClient.shared.recognizeText(in: backingStore)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Transparent fallback to in-process Vision if worker spawn or IPC fails.
                try Task.checkCancellation()
            }
        }

        return try await inProcessRecognizeText(in: backingStore)
    }

    public static func scanRedactionCandidates(
        in backingStore: ImageBackingStore,
        config: RedactionConfig = .default
    ) async throws -> [RedactionCandidate] {
        try Task.checkCancellation()

        let imageSize = backingStore.pixelSize
        guard imageSize.width > 0, imageSize.height > 0 else {
            return []
        }

        if VisionWorkerClient.shared.isConfigured {
            do {
                return try await VisionWorkerClient.shared.scanRedactionCandidates(
                    in: backingStore,
                    config: config
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Transparent fallback to in-process Vision if worker spawn or IPC fails.
                try Task.checkCancellation()
            }
        }

        return try await inProcessScanRedactionCandidates(in: backingStore, config: config)
    }

    // MARK: - In-Process Vision Execution

    internal static func inProcessRecognizeText(
        in backingStore: ImageBackingStore
    ) async throws -> OCRResult {
        try Task.checkCancellation()

        let imageSize = backingStore.pixelSize
        guard imageSize.width > 0, imageSize.height > 0 else {
            return OCRResult(fullText: "", lines: [])
        }

        return try await performVisionTextRequest(cgImage: backingStore.cgImage) { observations in
            var recognizedLines: [OCRRecognizedLine] = []
            recognizedLines.reserveCapacity(observations.count)

            for observation in observations {
                try Task.checkCancellation()
                guard let top = observation.topCandidates(1).first else {
                    continue
                }
                let trimmedText = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedText.isEmpty else {
                    continue
                }
                let pixelRect = visionNormalizedRectToImagePixelRect(
                    observation.boundingBox,
                    imageSize: imageSize,
                    applyPadding: false
                )
                guard pixelRect.width > 0, pixelRect.height > 0 else {
                    continue
                }
                recognizedLines.append(OCRRecognizedLine(text: trimmedText, pixelRect: pixelRect))
            }

            let sortedLines = sortLinesInReadingOrder(recognizedLines)
            let fullText = formatReadingOrderText(from: sortedLines)
            return OCRResult(fullText: fullText, lines: sortedLines)
        }
    }

    internal static func inProcessScanRedactionCandidates(
        in backingStore: ImageBackingStore,
        config: RedactionConfig = .default,
        targetImageSize: CGSize? = nil
    ) async throws -> [RedactionCandidate] {
        try Task.checkCancellation()

        let coordinateImageSize = targetImageSize ?? backingStore.pixelSize
        guard coordinateImageSize.width > 0, coordinateImageSize.height > 0 else {
            return []
        }

        let scanImage = downscaledForScanning(backingStore)

        return try await performVisionTextRequest(cgImage: scanImage) { observations in
            var candidates: [RedactionCandidate] = []

            for observation in observations {
                try Task.checkCancellation()
                guard let top = observation.topCandidates(1).first else {
                    continue
                }
                let lineText = top.string
                guard !lineText.isEmpty else {
                    continue
                }

                let matches = SensitiveTextMatcher.matches(in: lineText, config: config)
                for match in matches {
                    try Task.checkCancellation()
                    let substringPixelRect: CGRect
                    if let substringBox = (try? top.boundingBox(for: match.range))?.boundingBox {
                        substringPixelRect = visionNormalizedRectToImagePixelRect(
                            substringBox,
                            imageSize: coordinateImageSize,
                            applyPadding: true
                        )
                    } else {
                        substringPixelRect = .zero
                    }

                    let pixelRect: CGRect
                    if substringPixelRect.width > 0, substringPixelRect.height > 0 {
                        pixelRect = substringPixelRect
                    } else {
                        pixelRect = visionNormalizedRectToImagePixelRect(
                            observation.boundingBox,
                            imageSize: coordinateImageSize,
                            applyPadding: true
                        )
                    }
                    guard pixelRect.width > 0, pixelRect.height > 0 else {
                        continue
                    }

                    candidates.append(
                        RedactionCandidate(
                            ruleID: match.ruleID,
                            label: match.label,
                            matchedText: match.matchedText,
                            pixelRect: pixelRect,
                            severity: match.severity
                        )
                    )
                }
            }

            return sortCandidatesInReadingOrder(candidates)
        }
    }

    // MARK: - Private Helpers

    private static func performVisionTextRequest<T: Sendable>(
        cgImage: CGImage,
        transform: @escaping @Sendable ([VNRecognizedTextObservation]) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()

        let cancelBox = VisionRequestCancelBox()
        let detached = Task.detached(priority: .utility) { () throws -> T in
            try Task.checkCancellation()

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = recognitionLanguages
            request.usesLanguageCorrection = false

            guard cancelBox.register(request) else {
                throw CancellationError()
            }

            do {
                defer { cancelBox.clear() }
                let handler = VNImageRequestHandler(
                    cgImage: cgImage,
                    orientation: .up,
                    options: [:]
                )
                try Task.checkCancellation()
                try handler.perform([request])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }

            try Task.checkCancellation()
            let observations = request.results ?? []
            return try transform(observations)
        }

        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            detached.cancel()
            cancelBox.cancel()
        }
    }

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

    private static func sortCandidatesInReadingOrder(
        _ candidates: [RedactionCandidate]
    ) -> [RedactionCandidate] {
        let rows = groupIntoVisualRows(candidates, rect: \.pixelRect) { lhs, rhs in
            if lhs.ruleID != rhs.ruleID { return lhs.ruleID < rhs.ruleID }
            return lhs.matchedText < rhs.matchedText
        }
        return rows.flatMap { $0 }
    }
}
