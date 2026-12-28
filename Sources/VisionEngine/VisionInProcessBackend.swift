import CanvasModel
import CoreGraphics
import Foundation
import RedactionCore
import Vision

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

public struct VisionInProcessBackend: VisionOCRBackend {
    private static let recognitionLanguages = ["zh-Hans", "en-US"]

    public init() {}

    public func recognizeText(
        in backingStore: ImageBackingStore
    ) async throws -> OCRResult {
        try Task.checkCancellation()

        let imageSize = backingStore.pixelSize
        guard imageSize.width > 0, imageSize.height > 0 else {
            return OCRResult(fullText: "", lines: [])
        }

        return try await Self.performVisionTextRequest(cgImage: backingStore.cgImage) { observations in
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
                let pixelRect = VisionOCRService.visionNormalizedRectToImagePixelRect(
                    observation.boundingBox,
                    imageSize: imageSize,
                    applyPadding: false
                )
                guard pixelRect.width > 0, pixelRect.height > 0 else {
                    continue
                }
                recognizedLines.append(OCRRecognizedLine(text: trimmedText, pixelRect: pixelRect))
            }

            let sortedLines = VisionOCRService.sortLinesInReadingOrder(recognizedLines)
            let fullText = VisionOCRService.formatReadingOrderText(from: sortedLines)
            return OCRResult(fullText: fullText, lines: sortedLines)
        }
    }

    public func scanRedactionCandidates(
        in backingStore: ImageBackingStore,
        config: RedactionConfig = .default,
        targetImageSize: CGSize? = nil
    ) async throws -> [RedactionCandidate] {
        try Task.checkCancellation()

        let coordinateImageSize = targetImageSize ?? backingStore.pixelSize
        guard coordinateImageSize.width > 0, coordinateImageSize.height > 0 else {
            return []
        }

        let scanImage = VisionOCRService.downscaledForScanning(backingStore)

        return try await Self.performVisionTextRequest(cgImage: scanImage) { observations in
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
                        substringPixelRect = VisionOCRService.visionNormalizedRectToImagePixelRect(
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
                        pixelRect = VisionOCRService.visionNormalizedRectToImagePixelRect(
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

            return VisionOCRService.sortCandidatesInReadingOrder(candidates)
        }
    }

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
}

public enum VisionEngineBootstrap {
    public static func registerInProcessBackend() {
        VisionOCRService.registerInProcessBackend(VisionInProcessBackend())
    }
}
