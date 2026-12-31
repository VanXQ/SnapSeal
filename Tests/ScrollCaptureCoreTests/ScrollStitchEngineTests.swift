import CanvasModel
import CoreGraphics
import Foundation
import Testing
@testable import ScrollCaptureCore

// MARK: - Synthetic Document Fixture Helpers

/// Generates a rich, deterministic tall synthetic document image where every band has distinct
/// vertical structure, horizontal gradients, and color strips so stitch offsets can be verified
/// down to exact pixels with zero external asset files.
private func makeSyntheticDocumentImage(width: Int, height: Int) throws -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    let ctx = try #require(
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    )

    // Light neutral page background
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.96, 0.97, 0.98, 1.0])!)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // Draw unique horizontal content rows every 24 px with deterministic pseudo-random glyph blocks
    // and varying card tones so no two bands share identical 1D/2D signatures.
    let bandH = 24
    let bandCount = height / bandH
    for band in 0..<bandCount {
        let topY = band * bandH
        let cgY = height - topY - bandH

        // Subtle card background every 5 bands
        if band % 5 == 0 {
            let tint = 0.88 + CGFloat((band * 7) % 9) * 0.01
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [tint, tint - 0.02, 0.95, 1.0])!)
            ctx.fill(CGRect(x: 24, y: cgY + 2, width: width - 48, height: bandH - 4))
        }

        // Deterministic hash-seeded "words" (dark bars of unique width/x position)
        var state: UInt64 = UInt64(band &+ 1) &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var cursorX = 32 + Int((state >> 16) % 24)
        let wordCount = 4 + Int((state >> 24) % 5)
        for _ in 0..<wordCount {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let w = 18 + Int((state >> 20) % 58)
            let h = 8 + Int((state >> 28) % 8)
            let r = CGFloat(25 + Int((state >> 32) % 120)) / 255.0
            let g = CGFloat(35 + Int((state >> 40) % 120)) / 255.0
            let b = CGFloat(45 + Int((state >> 48) % 140)) / 255.0
            if cursorX + w < width - 32 {
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [r, g, b, 1.0])!)
                ctx.fill(CGRect(x: cursorX, y: cgY + 4, width: w, height: h))
            }
            cursorX += w + 10 + Int((state >> 12) % 18)
        }

        // Thin unique accent stripe on the left gutter encoding the band index
        let accentR = CGFloat((band * 37) % 220) / 255.0
        let accentG = CGFloat((band * 73) % 220) / 255.0
        let accentB = CGFloat((band * 113) % 220) / 255.0
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [accentR, accentG, accentB, 1.0])!)
        ctx.fill(CGRect(x: 20, y: cgY + 3, width: 6, height: bandH - 6))
    }

    return try #require(ctx.makeImage())
}

/// Slices a viewport `[scrollY ..< scrollY + viewportHeight)` from `document` and optionally
/// composites a sticky header, sticky footer, moving right-edge scrollbar, or blinking caret.
private func renderSimulatedViewport(
    from document: CGImage,
    scrollY: Int,
    viewportHeight: Int,
    stickyHeaderHeight: Int = 0,
    stickyFooterHeight: Int = 0,
    scrollbarThumbY: Int? = nil,
    blinkingCaretAt: CGRect? = nil
) throws -> CGImage {
    let width = document.width
    let bodyH = viewportHeight - stickyHeaderHeight - stickyFooterHeight
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    let ctx = try #require(
        CGContext(
            data: nil,
            width: width,
            height: viewportHeight,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    )
    ctx.interpolationQuality = .none

    // 1. Draw scrolling body from `document` at `scrollY`
    let bodyCrop = try #require(
        document.cropping(to: CGRect(x: 0, y: scrollY, width: width, height: bodyH))
    )
    ctx.draw(bodyCrop, in: CGRect(x: 0, y: stickyFooterHeight, width: width, height: bodyH))

    // 2. Optional sticky top header (fixed across all frames)
    if stickyHeaderHeight > 0 {
        let headerCGY = viewportHeight - stickyHeaderHeight
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.20, 0.28, 1.0])!)
        ctx.fill(CGRect(x: 0, y: headerCGY, width: width, height: stickyHeaderHeight))
        // Textured navbar pills so header is realistic UI chrome
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.92, 0.94, 0.98, 1.0])!)
        ctx.fill(CGRect(x: 32, y: headerCGY + stickyHeaderHeight / 2 - 8, width: 96, height: 16))
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.25, 0.58, 0.96, 1.0])!)
        ctx.fill(CGRect(x: width - 110, y: headerCGY + stickyHeaderHeight / 2 - 9, width: 72, height: 18))
    }

    // 3. Optional sticky bottom footer (fixed across all frames)
    if stickyFooterHeight > 0 {
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.91, 0.92, 0.94, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: stickyFooterHeight))
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.22, 0.24, 0.28, 1.0])!)
        ctx.fill(CGRect(x: 28, y: stickyFooterHeight / 2 - 6, width: width - 140, height: 12))
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.14, 0.68, 0.38, 1.0])!)
        ctx.fill(CGRect(x: width - 92, y: stickyFooterHeight / 2 - 10, width: 64, height: 20))
    }

    // 4. Optional right-edge overlay scrollbar (changes position every frame)
    if let thumbY = scrollbarThumbY {
        let thumbH = 44
        let cgY = max(4, viewportHeight - thumbY - thumbH)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.35, 0.35, 0.38, 0.85])!)
        ctx.fill(CGRect(x: width - 10, y: cgY, width: 6, height: thumbH))
    }

    // 5. Optional blinking text caret (top-left coordinates)
    if let caret = blinkingCaretAt {
        let cgY = CGFloat(viewportHeight) - caret.maxY
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.05, 0.05, 0.05, 1.0])!)
        ctx.fill(CGRect(x: caret.minX, y: cgY, width: caret.width, height: caret.height))
    }

    return try #require(ctx.makeImage())
}

private func extractRGBAPixels(from image: CGImage) throws -> [UInt8] {
    let w = image.width
    let h = image.height
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let ok: Bool = bytes.withUnsafeMutableBytes { buf in
        guard let base = buf.baseAddress,
              let ctx = CGContext(
                data: base,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
              ) else {
            return false
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    #expect(ok)
    return bytes
}

private func meanPixelDifference(
    _ lhs: CGImage,
    _ rhs: CGImage,
    ignoringRightMarginPx: Int = 0
) throws -> Double {
    #expect(lhs.width == rhs.width)
    #expect(lhs.height == rhs.height)
    let a = try extractRGBAPixels(from: lhs)
    let b = try extractRGBAPixels(from: rhs)
    let w = lhs.width
    let h = lhs.height
    let compareW = max(1, w - ignoringRightMarginPx)

    var totalDiff: Int64 = 0
    for y in 0..<h {
        let rowBase = y * w * 4
        for x in 0..<compareW {
            let idx = rowBase + x * 4
            totalDiff += abs(Int64(a[idx]) - Int64(b[idx]))
            totalDiff += abs(Int64(a[idx + 1]) - Int64(b[idx + 1]))
            totalDiff += abs(Int64(a[idx + 2]) - Int64(b[idx + 2]))
        }
    }
    return Double(totalDiff) / Double(compareW * h * 3)
}

// MARK: - Tests

@Test func stitchesVariableSpeedDownwardScrollPixelAccurately() throws {
    let width = 480
    let viewportH = 600
    let deltas = [90, 140, 210, 85, 180, 160, 240, 110, 150, 195, 130, 175, 135]
    let totalDocHeight = viewportH + deltas.reduce(0, +)
    let groundTruth = try makeSyntheticDocumentImage(width: width, height: totalDocHeight)

    let engine = ScrollStitchEngine(scaleFactor: 2.0)
    var scrollY = 0
    let frame0 = try renderSimulatedViewport(from: groundTruth, scrollY: scrollY, viewportHeight: viewportH)
    #expect(engine.appendFrame(frame0) == .initial(heightPx: viewportH))

    for delta in deltas {
        scrollY += delta
        let frame = try renderSimulatedViewport(from: groundTruth, scrollY: scrollY, viewportHeight: viewportH)
        let outcome = engine.appendFrame(frame)
        #expect(outcome == .appended(deltaY: delta, totalHeightPx: viewportH + scrollY, reachedLimit: false))
    }

    let stitched = try #require(engine.finalize())
    #expect(stitched.cgImage.width == width)
    #expect(stitched.cgImage.height == totalDocHeight)
    #expect(stitched.scaleFactor == 2.0)

    let diff = try meanPixelDifference(stitched.cgImage, groundTruth)
    #expect(diff < 0.01)
}

@Test func stripsDynamicStickyHeaderAndStickyFooterWithoutBodyGhosts() throws {
    let width = 520
    let viewportH = 640
    let stickyTop = 96
    let stickyBottom = 64
    let bodyViewportH = viewportH - stickyTop - stickyBottom
    let deltas = [110, 150, 125, 180, 95, 160]
    let totalBodyH = bodyViewportH + deltas.reduce(0, +)

    let bodyGroundTruth = try makeSyntheticDocumentImage(width: width, height: totalBodyH)
    let engine = ScrollStitchEngine(scaleFactor: 2.0)

    var scrollY = 0
    let frame0 = try renderSimulatedViewport(
        from: bodyGroundTruth,
        scrollY: scrollY,
        viewportHeight: viewportH,
        stickyHeaderHeight: stickyTop,
        stickyFooterHeight: stickyBottom
    )
    #expect(engine.appendFrame(frame0) == .initial(heightPx: viewportH))

    for delta in deltas {
        scrollY += delta
        let frame = try renderSimulatedViewport(
            from: bodyGroundTruth,
            scrollY: scrollY,
            viewportHeight: viewportH,
            stickyHeaderHeight: stickyTop,
            stickyFooterHeight: stickyBottom
        )
        let outcome = engine.appendFrame(frame)
        guard case .appended(let actualDy, _, false) = outcome else {
            Issue.record("Expected forward append for delta=\(delta), got \(outcome)")
            return
        }
        #expect(actualDy == delta)
    }

    let progress = engine.currentProgress
    #expect(progress.topStickyPx >= stickyTop)
    #expect(progress.bottomStickyPx >= stickyBottom)

    let stitched = try #require(engine.finalize())
    let expectedTotalHeight = stickyTop + totalBodyH + stickyBottom
    #expect(stitched.cgImage.height == expectedTotalHeight)

    // Verify the middle body region [stickyTop ..< stickyTop + totalBodyH) matches ground truth
    // pixel-for-pixel with zero sticky header/footer ghosts.
    let stitchedBody = try #require(
        stitched.cgImage.cropping(
            to: CGRect(x: 0, y: stickyTop, width: width, height: totalBodyH)
        )
    )
    let bodyDiff = try meanPixelDifference(stitchedBody, bodyGroundTruth)
    #expect(bodyDiff < 0.01)

    // Verify header appears at top and footer appears at bottom.
    let expectedHeader = try #require(frame0.cropping(to: CGRect(x: 0, y: 0, width: width, height: stickyTop)))
    let actualHeader = try #require(stitched.cgImage.cropping(to: CGRect(x: 0, y: 0, width: width, height: stickyTop)))
    #expect(try meanPixelDifference(actualHeader, expectedHeader) < 0.01)

    let expectedFooter = try #require(
        frame0.cropping(to: CGRect(x: 0, y: viewportH - stickyBottom, width: width, height: stickyBottom))
    )
    let actualFooter = try #require(
        stitched.cgImage.cropping(
            to: CGRect(x: 0, y: expectedTotalHeight - stickyBottom, width: width, height: stickyBottom)
        )
    )
    #expect(try meanPixelDifference(actualFooter, expectedFooter) < 0.01)
}

@Test func ignoresOverlayScrollbarMovementAndBlinkingCaretJitter() throws {
    let width = 480
    let viewportH = 560
    let deltas = [120, 145, 130, 160]
    let totalDocHeight = viewportH + deltas.reduce(0, +)
    let groundTruth = try makeSyntheticDocumentImage(width: width, height: totalDocHeight)

    let engine = ScrollStitchEngine(scaleFactor: 2.0)

    let frame0 = try renderSimulatedViewport(
        from: groundTruth,
        scrollY: 0,
        viewportHeight: viewportH,
        scrollbarThumbY: 20,
        blinkingCaretAt: CGRect(x: 120, y: 200, width: 2, height: 18)
    )
    #expect(engine.appendFrame(frame0) == .initial(heightPx: viewportH))

    // Frame with only caret blinking off and scrollbar twitching -> unchanged!
    let blinkOnlyFrame = try renderSimulatedViewport(
        from: groundTruth,
        scrollY: 0,
        viewportHeight: viewportH,
        scrollbarThumbY: 24,
        blinkingCaretAt: nil
    )
    #expect(engine.appendFrame(blinkOnlyFrame) == .unchanged)

    var scrollY = 0
    for (idx, delta) in deltas.enumerated() {
        scrollY += delta
        let caret = idx.isMultiple(of: 2) ? CGRect(x: 160, y: 240, width: 2, height: 18) : nil
        let frame = try renderSimulatedViewport(
            from: groundTruth,
            scrollY: scrollY,
            viewportHeight: viewportH,
            scrollbarThumbY: 40 + idx * 90,
            blinkingCaretAt: caret
        )
        let outcome = engine.appendFrame(frame)
        #expect(outcome == .appended(deltaY: delta, totalHeightPx: viewportH + scrollY, reachedLimit: false))
    }

    let stitched = try #require(engine.finalize())
    #expect(stitched.cgImage.height == totalDocHeight)
    // Interior pixels (ignoring right 16 px scrollbar track) match ground truth closely.
    let diff = try meanPixelDifference(stitched.cgImage, groundTruth, ignoringRightMarginPx: 16)
    #expect(diff < 0.5)
}

@Test func rejectsDuplicateReverseScrollAndRecoversCleanlyFromOverSpeedJump() throws {
    let width = 480
    let viewportH = 600
    let groundTruth = try makeSyntheticDocumentImage(width: width, height: 2200)
    let engine = ScrollStitchEngine(scaleFactor: 2.0)

    let f0 = try renderSimulatedViewport(from: groundTruth, scrollY: 0, viewportHeight: viewportH)
    #expect(engine.appendFrame(f0) == .initial(heightPx: viewportH))

    // Scroll down +200
    let f1 = try renderSimulatedViewport(from: groundTruth, scrollY: 200, viewportHeight: viewportH)
    #expect(engine.appendFrame(f1) == .appended(deltaY: 200, totalHeightPx: 800, reachedLimit: false))

    // Duplicate frame -> unchanged
    #expect(engine.appendFrame(f1) == .unchanged)

    // Reverse scroll back up by 80 px -> rejected without corrupting height
    let fReverse = try renderSimulatedViewport(from: groundTruth, scrollY: 120, viewportHeight: viewportH)
    let revOutcome = engine.appendFrame(fReverse)
    guard case .reversed(let revDelta) = revOutcome else {
        Issue.record("Expected .reversed outcome, got \(revOutcome)")
        return
    }
    #expect(revDelta == -80)
    #expect(engine.totalStitchedHeightPx == 800)

    // Huge over-speed jump (+580 on 600 px viewport, overlap < minOverlap) -> .tooFast without corrupting buffer
    let fTooFast = try renderSimulatedViewport(from: groundTruth, scrollY: 780, viewportHeight: viewportH)
    #expect(engine.appendFrame(fTooFast) == .tooFast)
    #expect(engine.totalStitchedHeightPx == 800)

    // User slows/scrolls back into valid overlap (+160 from last committed y=200 -> scrollY=360)
    let fRecovered = try renderSimulatedViewport(from: groundTruth, scrollY: 360, viewportHeight: viewportH)
    #expect(engine.appendFrame(fRecovered) == .appended(deltaY: 160, totalHeightPx: 960, reachedLimit: false))

    let stitched = try #require(engine.finalize())
    let expected = try #require(groundTruth.cropping(to: CGRect(x: 0, y: 0, width: width, height: 960)))
    #expect(stitched.cgImage.height == 960)
    #expect(try meanPixelDifference(stitched.cgImage, expected) < 0.01)
}

@Test func enforcesHardHeightAndPixelCeilingsWithoutOvershoot() throws {
    let width = 480
    let viewportH = 500
    let customLimits = ScrollCaptureLimits(
        maxHeightPx: 1400,
        maxTotalPixels: width * 1200 // tightens effective max height to 1200 px
    )
    #expect(customLimits.effectiveMaxHeightPx(forWidth: width) == 1200)

    let groundTruth = try makeSyntheticDocumentImage(width: width, height: 2000)
    let engine = ScrollStitchEngine(scaleFactor: 2.0, limits: customLimits)

    #expect(engine.appendFrame(try renderSimulatedViewport(from: groundTruth, scrollY: 0, viewportHeight: viewportH)) == .initial(heightPx: 500))
    #expect(engine.appendFrame(try renderSimulatedViewport(from: groundTruth, scrollY: 300, viewportHeight: viewportH)) == .appended(deltaY: 300, totalHeightPx: 800, reachedLimit: false))
    #expect(engine.appendFrame(try renderSimulatedViewport(from: groundTruth, scrollY: 550, viewportHeight: viewportH)) == .appended(deltaY: 250, totalHeightPx: 1050, reachedLimit: false))
    #expect(engine.currentProgress.isNearLimit == true)

    // Next step (+250) would reach 1300 > 1200 -> clamped cleanly to +150 with reachedLimit=true.
    let limitOutcome = engine.appendFrame(try renderSimulatedViewport(from: groundTruth, scrollY: 800, viewportHeight: viewportH))
    #expect(limitOutcome == .appended(deltaY: 150, totalHeightPx: 1200, reachedLimit: true))
    #expect(engine.currentProgress.reachedLimit == true)

    // Subsequent frames after limit are ignored cleanly.
    #expect(engine.appendFrame(try renderSimulatedViewport(from: groundTruth, scrollY: 1000, viewportHeight: viewportH)) == .unchanged)

    let stitched = try #require(engine.finalize())
    #expect(stitched.cgImage.width == width)
    #expect(stitched.cgImage.height == 1200)
    let expected = try #require(groundTruth.cropping(to: CGRect(x: 0, y: 0, width: width, height: 1200)))
    #expect(try meanPixelDifference(stitched.cgImage, expected) < 0.01)
}

@Test func defaultLimitsStayWithinMetalTextureAndMemoryBudget() {
    let defaults = ScrollCaptureLimits.default
    #expect(defaults.maxHeightPx == 16_384)
    #expect(defaults.maxTotalPixels == 26_214_400)
    #expect(defaults.effectiveMaxHeightPx(forWidth: 1600) == 16_384)
    #expect(defaults.effectiveMaxHeightPx(forWidth: 2560) == 10_240)
}
