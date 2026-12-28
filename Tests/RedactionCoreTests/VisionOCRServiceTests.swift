import CanvasModel
import CanvasRender
import CoreGraphics
import CoreText
import Foundation
import Testing
import VisionEngine
@testable import RedactionCore

// MARK: - Helpers

private func renderSyntheticTextImage(
    width: Int,
    height: Int,
    lines: [(text: String, x: CGFloat, baselineFromBottom: CGFloat)],
    fontName: String = "Menlo",
    fontSize: CGFloat = 36,
    scaleFactor: CGFloat = 1.0
) throws -> ImageBackingStore {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        struct ContextError: Error {}
        throw ContextError()
    }

    // Crisp white background
    context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
    let black = CGColor(colorSpace: colorSpace, components: [0.05, 0.05, 0.05, 1.0])!

    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.textMatrix = .identity

    for entry in lines {
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: black
        ]
        let attributed = NSAttributedString(
            string: entry.text,
            attributes: attributes as [NSAttributedString.Key: Any]
        )
        let ctLine = CTLineCreateWithAttributedString(attributed)
        context.textPosition = CGPoint(x: entry.x, y: entry.baselineFromBottom)
        CTLineDraw(ctLine, context)
    }

    guard let cgImage = context.makeImage() else {
        struct ImageError: Error {}
        throw ImageError()
    }
    return ImageBackingStore(cgImage: cgImage, scaleFactor: scaleFactor)
}

private func countDarkPixels(
    in backingStore: ImageBackingStore,
    withinTopLeftRect rect: CGRect
) throws -> Int {
    let cgImage = backingStore.cgImage
    let width = cgImage.width
    let height = cgImage.height
    let bytesPerRow = width * 4
    var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    let drawn = buffer.withUnsafeMutableBytes { rawBuffer -> Bool in
        guard let baseAddress = rawBuffer.baseAddress,
              let context = CGContext(
                  data: baseAddress,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo
              ) else {
            return false
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }

    guard drawn else {
        struct BufferError: Error {}
        throw BufferError()
    }

    let std = rect.standardized
    let minX = max(0, min(width, Int(floor(std.minX))))
    let maxX = max(minX, min(width, Int(ceil(std.maxX))))
    let minY = max(0, min(height, Int(floor(std.minY))))
    let maxY = max(minY, min(height, Int(ceil(std.maxY))))

    var darkCount = 0
    for y in minY..<maxY {
        let rowOffset = y * bytesPerRow
        for x in minX..<maxX {
            let offset = rowOffset + x * 4
            let r = buffer[offset]
            let g = buffer[offset + 1]
            let b = buffer[offset + 2]
            if r < 120 && g < 120 && b < 120 {
                darkCount += 1
            }
        }
    }
    return darkCount
}

private func expectRectApproximatelyEqual(
    _ actual: CGRect,
    _ expected: CGRect,
    tolerance: CGFloat = 1e-6
) {
    #expect(abs(actual.origin.x - expected.origin.x) <= tolerance)
    #expect(abs(actual.origin.y - expected.origin.y) <= tolerance)
    #expect(abs(actual.size.width - expected.size.width) <= tolerance)
    #expect(abs(actual.size.height - expected.size.height) <= tolerance)
}

// MARK: - Coordinate Conversion Tests

@Test func visionNormalizedRectExactFlipWithoutPadding() {
    let normalized = CGRect(x: 0.25, y: 0.70, width: 0.50, height: 0.10)
    let result = VisionOCRService.visionNormalizedRectToImagePixelRect(
        normalized,
        imageSize: CGSize(width: 1000, height: 500),
        applyPadding: false
    )

    expectRectApproximatelyEqual(result, CGRect(x: 250, y: 100, width: 500, height: 50))
}

@Test func visionNormalizedRectAppliesProportionalPadding() {
    let normalized = CGRect(x: 0.25, y: 0.70, width: 0.50, height: 0.10)
    let result = VisionOCRService.visionNormalizedRectToImagePixelRect(
        normalized,
        imageSize: CGSize(width: 1000, height: 500),
        applyPadding: true
    )

    // rawH = 50 -> pad = max(2.0, 0.08 * 50) = 4.0
    expectRectApproximatelyEqual(result, CGRect(x: 246, y: 96, width: 508, height: 58))
}

@Test func visionNormalizedRectUsesMinimumTwoPixelPaddingForTinyHeight() {
    // 10 px tall on 1000x500 -> 0.08 * 10 = 0.8 -> clamped up to 2.0 px pad
    let normalized = CGRect(x: 0.10, y: 0.50, width: 0.20, height: 0.02)
    let result = VisionOCRService.visionNormalizedRectToImagePixelRect(
        normalized,
        imageSize: CGSize(width: 1000, height: 500),
        applyPadding: true
    )

    // rawX = 100, rawY = (1 - 0.50 - 0.02) * 500 = 240, rawW = 200, rawH = 10
    expectRectApproximatelyEqual(result, CGRect(x: 98, y: 238, width: 204, height: 14))
}

@Test func visionNormalizedRectClampsEdgeBoxesStrictlyInsideImageBounds() {
    let imageSize = CGSize(width: 1000, height: 500)

    // Near Vision bottom-left (0, 0) -> Image Pixel Space bottom-left (x=0, maxY=500)
    let bottomLeft = VisionOCRService.visionNormalizedRectToImagePixelRect(
        CGRect(x: 0.0, y: 0.0, width: 0.10, height: 0.10),
        imageSize: imageSize,
        applyPadding: true
    )
    // raw: x=0, y=450, w=100, h=50, pad=4 -> clamped minX=0, maxX=104, minY=446, maxY=500
    expectRectApproximatelyEqual(bottomLeft, CGRect(x: 0, y: 446, width: 104, height: 54))
    #expect(bottomLeft.minX >= 0 && bottomLeft.minY >= 0)
    #expect(bottomLeft.maxX <= imageSize.width && bottomLeft.maxY <= imageSize.height)

    // Near Vision top-right (1, 1) -> Image Pixel Space top-right (maxX=1000, minY=0)
    let topRight = VisionOCRService.visionNormalizedRectToImagePixelRect(
        CGRect(x: 0.90, y: 0.90, width: 0.10, height: 0.10),
        imageSize: imageSize,
        applyPadding: true
    )
    // raw: x=900, y=0, w=100, h=50, pad=4 -> clamped minX=896, maxX=1000, minY=0, maxY=54
    expectRectApproximatelyEqual(topRight, CGRect(x: 896, y: 0, width: 104, height: 54))
    #expect(topRight.minX >= 0 && topRight.minY >= 0)
    #expect(topRight.maxX <= imageSize.width && topRight.maxY <= imageSize.height)
}

@Test func visionNormalizedRectReturnsZeroForDegenerateAndInvalidInputs() {
    let validSize = CGSize(width: 1000, height: 500)
    let validRect = CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)

    #expect(VisionOCRService.visionNormalizedRectToImagePixelRect(.null, imageSize: validSize) == .zero)
    #expect(VisionOCRService.visionNormalizedRectToImagePixelRect(.infinite, imageSize: validSize) == .zero)
    #expect(VisionOCRService.visionNormalizedRectToImagePixelRect(.zero, imageSize: validSize) == .zero)
    #expect(
        VisionOCRService.visionNormalizedRectToImagePixelRect(
            CGRect(x: CGFloat.nan, y: 0.1, width: 0.2, height: 0.2),
            imageSize: validSize
        ) == .zero
    )
    #expect(
        VisionOCRService.visionNormalizedRectToImagePixelRect(
            CGRect(x: 0.1, y: 0.1, width: 0.0, height: 0.2),
            imageSize: validSize
        ) == .zero
    )
    #expect(
        VisionOCRService.visionNormalizedRectToImagePixelRect(
            CGRect(x: 1.5, y: 0.2, width: 0.2, height: 0.2),
            imageSize: validSize
        ) == .zero
    )
    #expect(VisionOCRService.visionNormalizedRectToImagePixelRect(validRect, imageSize: .zero) == .zero)
    #expect(
        VisionOCRService.visionNormalizedRectToImagePixelRect(
            validRect,
            imageSize: CGSize(width: -100, height: 500)
        ) == .zero
    )
    #expect(
        VisionOCRService.visionNormalizedRectToImagePixelRect(
            validRect,
            imageSize: CGSize(width: CGFloat.infinity, height: 500)
        ) == .zero
    )
}

// MARK: - Reading Order Tests

@Test func sortsLinesInReadingOrderAndFormatsMultiColumnRows() {
    // Row 1 has two columns with minor vertical jitter (100..130 vs 104..134 -> overlap 26 >= 15)
    let row1Left = OCRRecognizedLine(text: "Authorization:", pixelRect: CGRect(x: 40, y: 100, width: 220, height: 30))
    let row1Right = OCRRecognizedLine(text: "Bearer token", pixelRect: CGRect(x: 280, y: 104, width: 240, height: 30))
    // Row 2 has a single column well below row 1
    let row2 = OCRRecognizedLine(text: "Contact: alice@corp.io", pixelRect: CGRect(x: 40, y: 200, width: 340, height: 30))

    let shuffled = [row2, row1Right, row1Left]
    let sorted = VisionOCRService.sortLinesInReadingOrder(shuffled)
    #expect(sorted == [row1Left, row1Right, row2])

    let formatted = VisionOCRService.formatReadingOrderText(from: shuffled)
    #expect(formatted == "Authorization: Bearer token\nContact: alice@corp.io")
}

@Test func readingOrderHandlesEmptyInput() {
    #expect(VisionOCRService.sortLinesInReadingOrder([]).isEmpty)
    #expect(VisionOCRService.formatReadingOrderText(from: []) == "")
}

@Test func readingOrderDoesNotTransitivelyMergeStackedLinesThroughTallHeader() {
    // Tall header spanning y: 100..180 next to two vertically disjoint stacked lines
    // where Line 2 starts slightly further left (x=195) than Line 1 (x=200).
    let header = OCRRecognizedLine(text: "Header", pixelRect: CGRect(x: 20, y: 100, width: 140, height: 80))
    let line1 = OCRRecognizedLine(text: "Line 1", pixelRect: CGRect(x: 200, y: 105, width: 120, height: 30))
    let line2 = OCRRecognizedLine(text: "Line 2", pixelRect: CGRect(x: 195, y: 140, width: 120, height: 30))

    let input = [line2, header, line1]
    let sorted = VisionOCRService.sortLinesInReadingOrder(input)
    #expect(sorted == [header, line1, line2])

    let formatted = VisionOCRService.formatReadingOrderText(from: input)
    #expect(formatted == "Header Line 1\nLine 2")
}

@Test func formatReadingOrderTextTrimsWhitespaceAndDropsWhitespaceOnlyLines() {
    let lines = [
        OCRRecognizedLine(text: "   \t\n  ", pixelRect: CGRect(x: 10, y: 20, width: 80, height: 24)),
        OCRRecognizedLine(text: "  Hello  ", pixelRect: CGRect(x: 20, y: 100, width: 100, height: 24)),
        OCRRecognizedLine(text: " \t ", pixelRect: CGRect(x: 130, y: 100, width: 40, height: 24)),
        OCRRecognizedLine(text: "\tWorld\n", pixelRect: CGRect(x: 180, y: 102, width: 100, height: 24)),
        OCRRecognizedLine(text: "   Second Row   ", pixelRect: CGRect(x: 20, y: 160, width: 160, height: 24))
    ]

    #expect(VisionOCRService.formatReadingOrderText(from: lines) == "Hello World\nSecond Row")
    #expect(
        VisionOCRService.formatReadingOrderText(from: [
            OCRRecognizedLine(text: "   ", pixelRect: CGRect(x: 0, y: 0, width: 50, height: 20))
        ]) == ""
    )
}

// MARK: - Cancellation Tests

@Test func preCancelledTaskThrowsCancellationErrorForOCRAndScan() async throws {
    VisionEngineBootstrap.registerInProcessBackend()

    let backing = try renderSyntheticTextImage(
        width: 400,
        height: 120,
        lines: [(text: "hello@corp.io", x: 20, baselineFromBottom: 45)]
    )

    let recognizeTask = Task<OCRResult, Error> {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await VisionOCRService.recognizeText(in: backing)
    }

    do {
        _ = try await recognizeTask.value
        Issue.record("Expected recognizeText to throw CancellationError for a cancelled task")
    } catch is CancellationError {
        // Expected
    }

    let scanTask = Task<[RedactionCandidate], Error> {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await VisionOCRService.scanRedactionCandidates(in: backing)
    }

    do {
        _ = try await scanTask.value
        Issue.record("Expected scanRedactionCandidates to throw CancellationError for a cancelled task")
    } catch is CancellationError {
        // Expected
    }
}

// MARK: - End-to-End Offline Vision OCR + Substring Localization + Compositing Verification

@Test func endToEndVisionOCRAndSubstringSmartFillMasking() async throws {
    VisionEngineBootstrap.registerInProcessBackend()

    let backing = try renderSyntheticTextImage(
        width: 1400,
        height: 360,
        lines: [
            (text: "Authorization: Bearer \("gho_")aBcDeFgH1234567890abcd", x: 60, baselineFromBottom: 230),
            (text: "Contact: alice@corp.io", x: 60, baselineFromBottom: 100)
        ],
        fontName: "Menlo",
        fontSize: 36
    )

    // 1. Verify full offline OCR text extraction
    let ocrResult = try await VisionOCRService.recognizeText(in: backing)
    #expect(!ocrResult.lines.isEmpty)
    #expect(ocrResult.fullText.contains("Authorization"))
    #expect(ocrResult.fullText.contains("alice@corp.io"))

    // 2. Verify sensitive-region localization finds both high-risk token and medium-risk email
    let candidates = try await VisionOCRService.scanRedactionCandidates(in: backing, config: .default)
    let tokenCandidate = candidates.first { $0.severity == .high }
    let emailCandidate = candidates.first { $0.severity == .medium && $0.ruleID == "email-address" }

    #expect(tokenCandidate != nil)
    #expect(emailCandidate != nil)

    guard let token = tokenCandidate else {
        Issue.record("Missing high-severity token candidate in: \(candidates)")
        return
    }

    // Substring localization: token box must sit well to the right of "Authorization:"
    #expect(token.pixelRect.minX > 200)
    #expect(token.pixelRect.maxX <= backing.pixelSize.width)
    #expect(token.pixelRect.minY >= 0 && token.pixelRect.maxY <= backing.pixelSize.height)

    // 3. Apply smartFill redaction and composite into pixel buffer
    var doc = CanvasDocument(
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor,
        redactionCandidates: candidates
    )
    let appliedCount = doc.applyRedactionCandidates(style: .smartFill)
    #expect(appliedCount >= 2)

    let composited = try CanvasCompositor.render(document: doc, backingStore: backing)

    // Inside redacted token rect: 0 dark pixels remain (100% masked to white background)
    let darkInsideToken = try countDarkPixels(in: composited, withinTopLeftRect: token.pixelRect)
    #expect(darkInsideToken == 0)

    // Prefix region ("Authorization:") on the left side of Row 1, strictly outside token.pixelRect:
    // dark text glyphs must remain intact!
    let prefixRect = CGRect(
        x: 40,
        y: max(0, token.pixelRect.minY - 8),
        width: max(0, min(260, token.pixelRect.minX - 60)),
        height: token.pixelRect.height + 16
    )
    let darkInPrefix = try countDarkPixels(in: composited, withinTopLeftRect: prefixRect)
    #expect(darkInPrefix > 50)
}
