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

// MARK: - Vertical Tiling for Tall Scrolling Captures

@Test func verticalTileRectsPreservesNormalImagesAndCoversTallImagesWithOverlap() {
    // Standard 16:9 Retina display stays single-tile (zero tiling overhead).
    let normal = VisionOCRService.verticalTileRects(forPixelSize: CGSize(width: 2560, height: 1440))
    #expect(normal == [CGRect(x: 0, y: 0, width: 2560, height: 1440)])

    // Tall 1200 x 6000 scrolling capture splits into overlapping vertical tiles <= 2560 px.
    let tallTiles = VisionOCRService.verticalTileRects(forPixelSize: CGSize(width: 1200, height: 6000))
    #expect(tallTiles.count >= 4)
    #expect(tallTiles.first?.minY == 0)
    #expect(tallTiles.last?.maxY == 6000)

    for idx in tallTiles.indices {
        let tile = tallTiles[idx]
        #expect(tile.width == 1200)
        #expect(tile.height <= VisionOCRService.defaultScanMaxEdge)
        if idx > 0 {
            let overlap = tallTiles[idx - 1].maxY - tile.minY
            #expect(overlap >= CGFloat(VisionOCRService.verticalTileOverlapPx))
        }
    }

    // Max-height 1600 x 16384 Retina scrolling capture stays well under 128 MiB per tile.
    let maxHeightTiles = VisionOCRService.verticalTileRects(forPixelSize: CGSize(width: 1600, height: 16_384))
    #expect(maxHeightTiles.count >= 7)
    #expect(maxHeightTiles.first?.minY == 0)
    #expect(maxHeightTiles.last?.maxY == 16_384)
    for tile in maxHeightTiles {
        #expect(Int(tile.width) * Int(tile.height) * 4 <= VisionOCRService.verticalTileMaxPayloadBytes)
    }
}

@Test func tiledVisionRedactionDetectsSecretsAcrossTileSeamsWithoutDuplicatesAndFailsClosed() async throws {
    VisionEngineBootstrap.registerInProcessBackend()

    // 1000 x 4400 tall image -> tiles of height 1600 with 160 px overlap:
    // Tile 0: [0, 1600), Tile 1: [1440, 3040), Tile 2: [2800, 4400).
    // Place synthetic secrets in top tile, right inside the [1440, 1600) seam overlap, and bottom tile.
    let totalHeight = 4400
    let topToken = "\("gho_")aBcDeFgH1234567890abcd"
    let seamEmail = "seam-owner@corp.net"
    let bottomToken = "\("AKIA")IOSFODNN7EXAMPLE"

    let backing = try renderSyntheticTextImage(
        width: 1000,
        height: totalHeight,
        lines: [
            (text: "Top: \(topToken)", x: 40, baselineFromBottom: CGFloat(totalHeight - 360)),
            (text: "Seam: \(seamEmail)", x: 40, baselineFromBottom: CGFloat(totalHeight - 1530)),
            (text: "Bottom: \(bottomToken)", x: 40, baselineFromBottom: CGFloat(totalHeight - 4050))
        ],
        fontName: "Menlo",
        fontSize: 34
    )

    let candidates = try await VisionOCRService.scanRedactionCandidates(in: backing, config: .default)

    let topMatches = candidates.filter { $0.ruleID == "github-token" && $0.pixelRect.minY > 250 && $0.pixelRect.maxY < 500 }
    let seamMatches = candidates.filter { $0.ruleID == "email-address" && $0.matchedText == seamEmail }
    let bottomMatches = candidates.filter { $0.ruleID == "aws-access-key" && $0.matchedText == bottomToken }

    #expect(candidates.count == 3)
    #expect(topMatches.count == 1)
    #expect(seamMatches.count == 1) // Detected across the overlap seam and deduplicated cleanly!
    #expect(bottomMatches.count == 1)

    if let seamRect = seamMatches.first?.pixelRect {
        #expect(seamRect.minY > 1420 && seamRect.maxY < 1620)
    }
    if let bottomRect = bottomMatches.first?.pixelRect {
        #expect(bottomRect.minY > 3920 && bottomRect.maxY < 4160)
    }

    // Fail-closed: if any tile fails during multi-tile scanning, error propagates instead of returning partial hits.
    final class FailingSecondTileBackend: VisionOCRBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        func recognizeText(in backingStore: ImageBackingStore) async throws -> OCRResult {
            throw VisionWorkerError.workerFailed("Injected OCR tile failure")
        }

        func scanRedactionCandidates(
            in backingStore: ImageBackingStore,
            config: RedactionConfig,
            targetImageSize: CGSize?
        ) async throws -> [RedactionCandidate] {
            let callIndex: Int = lock.withLock {
                calls += 1
                return calls
            }
            if callIndex == 2 {
                throw VisionWorkerError.workerFailed("Injected second-tile scan failure")
            }
            return [
                RedactionCandidate(
                    ruleID: "github-token",
                    label: "GitHub Token",
                    matchedText: "\("ghp_")PartialTile0Token1234567890",
                    pixelRect: CGRect(x: 40, y: 100, width: 300, height: 32),
                    severity: .high
                )
            ]
        }
    }

    let unconfiguredClient = VisionWorkerClient()
    do {
        _ = try await VisionOCRService.scanRedactionCandidates(
            in: backing,
            config: .default,
            workerClient: unconfiguredClient,
            backend: FailingSecondTileBackend()
        )
        Issue.record("Expected multi-tile scan failure to propagate fail-closed instead of returning partial results")
    } catch let error as VisionWorkerError {
        #expect(error == .workerFailed("Injected second-tile scan failure"))
    }
}

@Test func deduplicateTiledCandidatesTakesUnionForSeamTruncatedDuplicatesAndPreservesDistinctTexts() {
    let tiles = VisionOCRService.verticalTileRects(forPixelSize: CGSize(width: 1000, height: 4000))
    // Expect 3 bands: [0..1600], [1440..3040], [2400..4000]
    #expect(tiles.count == 3)

    // 1. Adjacent bands (0 & 1), genuine seam-truncated box touching band 0 bottom cut (y=1600)
    //    arrives BEFORE fuller box in band 1: merged union box MUST cover 100% of BOTH and keep fuller text.
    let truncatedTop = RedactionCandidate(
        ruleID: "github-token",
        label: "GitHub Token",
        matchedText: "\("ghp_")OverlapSecret",
        pixelRect: CGRect(x: 100, y: 1580, width: 140, height: 20),
        severity: .high
    )
    let fullBottom = RedactionCandidate(
        ruleID: "github-token",
        label: "GitHub Token",
        matchedText: "\("ghp_")OverlapSecret1234567890",
        pixelRect: CGRect(x: 96, y: 1584, width: 280, height: 34),
        severity: .high
    )

    // 2. Same band (band 0), same ruleID, substring texts, horizontally staggered by 60 px
    //    (each width 100 -> x=[100..200] & x=[160..260]): MUST NOT merge (prevents coverage dilution!).
    let sameBandLeft = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret Value",
        matchedText: "token_alpha_123456",
        pixelRect: CGRect(x: 100, y: 300, width: 100, height: 28),
        severity: .high
    )
    let sameBandRight = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret Value",
        matchedText: "token_alpha_123456_ext",
        pixelRect: CGRect(x: 160, y: 304, width: 100, height: 28),
        severity: .high
    )

    // 3. Adjacent bands (0 & 1), inside overlap seam [1440..1600], substring texts WITHOUT
    //    seam-truncation evidence (center of seam, 76 px from both cut edges) & staggered: MUST NOT merge.
    let midSeamA = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret Value",
        matchedText: "mid_seam_key",
        pixelRect: CGRect(x: 400, y: 1500, width: 100, height: 24),
        severity: .high
    )
    let midSeamB = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret Value",
        matchedText: "mid_seam_key_longer",
        pixelRect: CGRect(x: 460, y: 1502, width: 100, height: 24),
        severity: .high
    )

    // 4. Same ruleID, overlapping boxes, DIFFERENT matched texts across adjacent seam: BOTH retained.
    let distinctEmailA = RedactionCandidate(
        ruleID: "email-address",
        label: "Email",
        matchedText: "alice@corp.net",
        pixelRect: CGRect(x: 50, y: 1500, width: 180, height: 30),
        severity: .medium
    )
    let distinctEmailB = RedactionCandidate(
        ruleID: "email-address",
        label: "Email",
        matchedText: "bob@corp.net",
        pixelRect: CGRect(x: 70, y: 1512, width: 160, height: 30),
        severity: .medium
    )

    // 5. Adjacent bands (1 & 2) exact duplicate inside seam [2400..3040] with aligned X -> union merges.
    let dupHeightA = RedactionCandidate(
        ruleID: "aws-access-key",
        label: "AWS Access Key",
        matchedText: "\("AKIA")IOSFODNN7EXAMPLE",
        pixelRect: CGRect(x: 40, y: 2500, width: 220, height: 24),
        severity: .high
    )
    let dupHeightB = RedactionCandidate(
        ruleID: "aws-access-key",
        label: "AWS Access Key",
        matchedText: "\("AKIA")IOSFODNN7EXAMPLE",
        pixelRect: CGRect(x: 44, y: 2508, width: 228, height: 32),
        severity: .high
    )

    let tiledInputs: [VisionOCRService.TiledRedactionCandidate] = [
        .init(bandIndex: 0, candidate: truncatedTop),
        .init(bandIndex: 1, candidate: fullBottom),
        .init(bandIndex: 0, candidate: sameBandLeft),
        .init(bandIndex: 0, candidate: sameBandRight),
        .init(bandIndex: 0, candidate: midSeamA),
        .init(bandIndex: 1, candidate: midSeamB),
        .init(bandIndex: 0, candidate: distinctEmailA),
        .init(bandIndex: 1, candidate: distinctEmailB),
        .init(bandIndex: 1, candidate: dupHeightA),
        .init(bandIndex: 2, candidate: dupHeightB)
    ]

    let deduped = VisionOCRService.deduplicateTiledCandidates(tiledInputs, tiles: tiles)

    // Expect 8 candidates:
    // 1 merged github-token + 2 unmerged same-band kv-secret + 2 unmerged mid-seam kv-secret
    // + 2 distinct emails + 1 merged aws-access-key.
    #expect(deduped.count == 8)

    let mergedGitHub = deduped.filter { $0.ruleID == "github-token" }
    #expect(mergedGitHub.count == 1)
    #expect(mergedGitHub.first?.matchedText == fullBottom.matchedText)
    #expect(mergedGitHub.first?.pixelRect == truncatedTop.pixelRect.union(fullBottom.pixelRect))

    let keptKV = deduped.filter { $0.ruleID == "kv-secret" }
    #expect(keptKV.count == 4)
    #expect(Set(keptKV.map(\.matchedText)) == Set([
        sameBandLeft.matchedText,
        sameBandRight.matchedText,
        midSeamA.matchedText,
        midSeamB.matchedText
    ]))

    let keptEmails = deduped.filter { $0.ruleID == "email-address" }
    #expect(keptEmails.count == 2)
    #expect(Set(keptEmails.map(\.matchedText)) == Set(["alice@corp.net", "bob@corp.net"]))

    let mergedAWS = deduped.filter { $0.ruleID == "aws-access-key" }
    #expect(mergedAWS.count == 1)
    #expect(mergedAWS.first?.pixelRect == dupHeightA.pixelRect.union(dupHeightB.pixelRect))

    // Guard anti-dilution check: masking ONLY sameBandLeft leaves sameBandRight at 40% coverage (< 60%),
    // so `evaluateRedactionExportGuard` MUST stay strictly blocked.
    let sameBandOnly = keptKV.filter { $0.pixelRect.minY < 500 }
    #expect(sameBandOnly.count == 2)
    let guardDocID = UUID()
    let guardDoc = CanvasDocument(
        id: guardDocID,
        baseImageSize: CGSize(width: 1000, height: 4000),
        baseScaleFactor: 2.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: sameBandLeft.pixelRect,
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                )
            )
        ],
        redactionCandidates: sameBandOnly,
        redactionScanState: .succeeded(documentID: guardDocID, generation: 1)
    )
    #expect(guardDoc.evaluateRedactionExportGuard(guardEnabled: true) == .block(.uncoveredHighRisk(count: 1)))

    // Verify 100% coverage of EVERY input original candidate rect by applying every deduped candidate.
    var doc = CanvasDocument(
        baseImageSize: CGSize(width: 1000, height: 4000),
        baseScaleFactor: 2.0,
        redactionCandidates: deduped
    )
    _ = doc.applyRedactionCandidates(style: .smartFill, threshold: 1.0)
    for item in tiledInputs {
        #expect(doc.coverageRatio(of: item.candidate) >= 0.999)
    }
}

@Test func deduplicateTiledCandidatesPreventsThreeBandTransitiveChainAndGuardsMergedMembersIndependently() {
    // 1. Exact 3-band counterexample: 1000x3180 produces [0,1600), [1440,3040), [1580,3180).
    let tiles = VisionOCRService.verticalTileRects(forPixelSize: CGSize(width: 1000, height: 3180))
    #expect(tiles == [
        CGRect(x: 0, y: 0, width: 1000, height: 1600),
        CGRect(x: 0, y: 1440, width: 1000, height: 1600),
        CGRect(x: 0, y: 1580, width: 1000, height: 1600)
    ])

    let band0 = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret",
        matchedText: "alpha_mid_part",
        pixelRect: CGRect(x: 100, y: 1580, width: 100, height: 20),
        severity: .high
    )
    let band1 = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret",
        matchedText: "alpha_mid_part_beta_tail",
        pixelRect: CGRect(x: 120, y: 1580, width: 102, height: 20),
        severity: .high
    )
    let band2 = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret",
        matchedText: "mid_part_beta_tail",
        pixelRect: CGRect(x: 142, y: 1580, width: 100, height: 20),
        severity: .high
    )

    let deduped = VisionOCRService.deduplicateTiledCandidates(
        [
            .init(bandIndex: 0, candidate: band0),
            .init(bandIndex: 1, candidate: band1),
            .init(bandIndex: 2, candidate: band2)
        ],
        tiles: tiles
    )

    // `allSatisfy` MUST forbid 0 -> 1 -> 2 transitive merging: band 0 and band 2 cannot share a group.
    #expect(deduped.count == 2)
    #expect(deduped.allSatisfy { $0.pixelRect.width < 140 })

    // Masking ONLY band 0 `[100, 200)` leaves band 2 `[142, 242)` at 58% (< 60%) -> guard MUST block.
    let chainDocID = UUID()
    let chainDoc = CanvasDocument(
        id: chainDocID,
        baseImageSize: CGSize(width: 1000, height: 3180),
        baseScaleFactor: 2.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: band0.pixelRect,
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                )
            )
        ],
        redactionCandidates: deduped,
        redactionScanState: .succeeded(documentID: chainDocID, generation: 1)
    )
    #expect(chainDoc.evaluateRedactionExportGuard(guardEnabled: true) == .block(.uncoveredHighRisk(count: 1)))

    // OCR line deduplication MUST also forbid 0 -> 1 -> 2 transitive chaining.
    let dedupedLines = VisionOCRService.deduplicateTiledOCRLines(
        [
            .init(bandIndex: 0, line: OCRRecognizedLine(text: band0.matchedText, pixelRect: band0.pixelRect)),
            .init(bandIndex: 1, line: OCRRecognizedLine(text: band1.matchedText, pixelRect: band1.pixelRect)),
            .init(bandIndex: 2, line: OCRRecognizedLine(text: band2.matchedText, pixelRect: band2.pixelRect))
        ],
        tiles: tiles
    )
    #expect(dedupedLines.count == 2)

    // 2. Adjacent 2-band slight horizontal offset merge (`[100,200)` + `[120,222)` -> union `[100,222)`):
    //    merged candidate retains both original member rects; masking `[100,175)` achieves 61.5% on
    //    the union (>= 60%) and 75% on member 0, yet only 53.9% on member 1 (< 60%) -> MUST block.
    let twoBandDeduped = VisionOCRService.deduplicateTiledCandidates(
        [
            .init(bandIndex: 0, candidate: band0),
            .init(bandIndex: 1, candidate: band1)
        ],
        tiles: tiles
    )
    #expect(twoBandDeduped.count == 1)
    let merged = twoBandDeduped[0]
    #expect(merged.pixelRect == CGRect(x: 100, y: 1580, width: 122, height: 20))
    #expect(merged.memberRects == [band0.pixelRect, band1.pixelRect])

    let offsetDocID = UUID()
    var offsetDoc = CanvasDocument(
        id: offsetDocID,
        baseImageSize: CGSize(width: 1000, height: 3180),
        baseScaleFactor: 2.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: CGRect(x: 100, y: 1580, width: 75, height: 20),
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                )
            )
        ],
        redactionCandidates: twoBandDeduped,
        redactionScanState: .succeeded(documentID: offsetDocID, generation: 1)
    )
    #expect(offsetDoc.coverageRatio(ofRect: merged.pixelRect) >= 0.60)
    #expect(offsetDoc.coverageRatio(ofRect: band0.pixelRect) >= 0.60)
    #expect(offsetDoc.coverageRatio(ofRect: band1.pixelRect) < 0.60)
    #expect(offsetDoc.evaluateRedactionExportGuard(guardEnabled: true) == .block(.uncoveredHighRisk(count: 1)))

    // Expanding mask to `[100, 182)` brings member 1 to 62/102 = 60.8% (>= 60%) -> guard allows.
    offsetDoc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 100, y: 1580, width: 82, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(offsetDoc.evaluateRedactionExportGuard(guardEnabled: true) == .allow)
}
