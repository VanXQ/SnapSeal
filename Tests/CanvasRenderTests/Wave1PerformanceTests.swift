import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation
import Testing
@testable import CanvasRender

private func makeDetailedBackingStore(
    width: Int = 200,
    height: Int = 160,
    scaleFactor: CGFloat = 2.0
) -> ImageBackingStore {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let offset = (y * width + x) * 4
            // Structured high-contrast pattern so smartFill, pixelate, and blur all produce distinct output.
            let stripe: UInt8 = ((x / 3) + (y / 5)) % 2 == 0 ? 0x24 : 0xDC
            bytes[offset] = stripe
            bytes[offset + 1] = UInt8((x * 2 + 30) & 0xFF)
            bytes[offset + 2] = UInt8((y * 2 + 50) & 0xFF)
            bytes[offset + 3] = 0xFF
        }
    }
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    let image = bytes.withUnsafeMutableBytes { buffer -> CGImage in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        return context.makeImage()!
    }
    return ImageBackingStore(cgImage: image, scaleFactor: scaleFactor)
}

private func extractSRGBPixels(from store: ImageBackingStore) -> [UInt8] {
    let width = store.cgImage.width
    let height = store.cgImage.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(store.cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

private func makeMouseEvent(
    type: NSEvent.EventType,
    location: CGPoint
) throws -> NSEvent {
    try #require(
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        )
    )
}

// MARK: - 1. RedactionRenderCache Bit-Exact Parity & Hit Accounting

@Test func redactionRenderCacheHitsAndMatchesUncachedBitForBitAcrossAllStyles() throws {
    let base = makeDetailedBackingStore(width: 220, height: 160, scaleFactor: 2.0)
    let items: [AnnotationItem] = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 12.25, y: 14.5, width: 52.75, height: 28.25),
                style: .smartFill,
                source: .manual,
                severity: .user
            ),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 78.4, y: 20.6, width: 56.2, height: 36.8),
                style: .pixelate,
                source: .manual,
                severity: .user
            ),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 142.1, y: 40.3, width: 60.5, height: 42.4),
                style: .blur,
                source: .manual,
                severity: .user
            ),
            style: .defaultAnnotation
        )
    ]
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: base.scaleFactor, items: items)
    let cache = RedactionRenderCache()

    // First cached render populates all 3 entries (3 misses, 0 hits).
    let uncached = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: nil)
    let firstCached = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: cache)
    #expect(cache.cacheMissCount == 3)
    #expect(cache.cacheHitCount == 0)
    #expect(extractSRGBPixels(from: firstCached) == extractSRGBPixels(from: uncached))

    // Second render hits all 3 cached redactions (still 3 misses, now 3 hits) with bit-identical pixels.
    let secondCached = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: cache)
    #expect(cache.cacheMissCount == 3)
    #expect(cache.cacheHitCount == 3)
    #expect(extractSRGBPixels(from: secondCached) == extractSRGBPixels(from: uncached))
}

@Test func redactionRenderCacheEnforcesEvictionCapWhileDragging() throws {
    let base = makeDetailedBackingStore(width: 240, height: 120, scaleFactor: 1.0)
    let cache = RedactionRenderCache(maxEntries: 8)

    for step in 0..<25 {
        let smartFill = AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: CGFloat(step * 4 + 4), y: 10, width: 32, height: 20),
                style: .smartFill,
                source: .manual,
                severity: .user
            ),
            style: .defaultAnnotation
        )
        let blur = AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: CGFloat(step * 4 + 4), y: 50, width: 32, height: 24),
                style: .blur,
                source: .manual,
                severity: .user
            ),
            style: .defaultAnnotation
        )
        let doc = CanvasDocument(
            baseImageSize: base.pixelSize,
            baseScaleFactor: 1.0,
            items: [smartFill, blur]
        )
        _ = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: cache)
    }

    #expect(cache.cachedSmartFillCount <= 8)
    #expect(cache.cachedFilteredImageCount <= 8)

    cache.clear()
    #expect(cache.cachedSmartFillCount == 0)
    #expect(cache.cachedFilteredImageCount == 0)
}

// MARK: - 2. Fast Foreground Overlay Eligibility

@Test func fastForegroundOverlayEligibilityMatchesCompositorZOrderRules() {
    let rectA = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 20, y: 20, width: 80, height: 60), cornerRadius: 0),
        style: .defaultAnnotation
    )
    let ellipseFar = AnnotationItem(
        payload: .ellipse(rect: CGRect(x: 300, y: 260, width: 80, height: 60)),
        style: .defaultAnnotation
    )
    let arrowOverlapA = AnnotationItem(
        payload: .arrow(start: CGPoint(x: 30, y: 30), control: nil, end: CGPoint(x: 110, y: 70)),
        style: .defaultAnnotation
    )
    let stepBadge = AnnotationItem(
        payload: .stepBadge(center: CGPoint(x: 200, y: 120), tail: nil, number: 1),
        style: .defaultAnnotation
    )
    let textItem = AnnotationItem(
        payload: .text(origin: CGPoint(x: 180, y: 200), content: "Label", fontSize: 24, capsuleBackground: false),
        style: .defaultAnnotation
    )
    let redaction = AnnotationItem(
        payload: .redaction(rect: CGRect(x: 10, y: 10, width: 100, height: 40), style: .blur, source: .manual, severity: .user),
        style: .defaultAnnotation
    )
    let spotlight = AnnotationItem(
        payload: .spotlight(rect: CGRect(x: 40, y: 40, width: 100, height: 80), dimOpacity: 0.6),
        style: .defaultAnnotation
    )
    let highlighter = AnnotationItem(
        payload: .highlighter(points: [CGPoint(x: 20, y: 20), CGPoint(x: 100, y: 20)], width: 20),
        style: .defaultHighlighter
    )
    let loupe = AnnotationItem(
        payload: .loupe(sourceCenter: CGPoint(x: 60, y: 60), displayCenter: CGPoint(x: 200, y: 60), radius: 40, magnification: 2.0),
        style: .defaultAnnotation
    )

    // 1. All Pass-4 new drafts are eligible when no loupe exists (even over redactions/spotlights/highlighters).
    let baseWithEffects = [redaction, spotlight, highlighter, rectA]
    for candidate in [rectA, ellipseFar, arrowOverlapA, stepBadge, textItem] {
        #expect(
            AnnotationCanvasView.canUseFastForegroundOverlay(
                activeItem: candidate,
                inDocumentItems: baseWithEffects,
                isNewDraft: true,
                scaleFactor: 2.0
            ) == true
        )
    }

    // 2. Non-Pass-4 payloads (redaction, spotlight, highlighter, loupe) are NEVER eligible.
    for ineligible in [redaction, spotlight, highlighter, loupe] {
        #expect(
            AnnotationCanvasView.canUseFastForegroundOverlay(
                activeItem: ineligible,
                inDocumentItems: baseWithEffects,
                isNewDraft: true,
                scaleFactor: 2.0
            ) == false
        )
    }

    // 3. Presence of ANY loupe disables fast foreground overlay (loupe is Pass 5 on top of Pass 4).
    #expect(
        AnnotationCanvasView.canUseFastForegroundOverlay(
            activeItem: ellipseFar,
            inDocumentItems: [rectA, loupe],
            isNewDraft: true,
            scaleFactor: 2.0
        ) == false
    )

    // 4. Existing Pass-4 item underneath a NON-overlapping higher-Z Pass-4 item IS eligible.
    #expect(
        AnnotationCanvasView.canUseFastForegroundOverlay(
            activeItem: rectA,
            inDocumentItems: [rectA, ellipseFar],
            isNewDraft: false,
            scaleFactor: 2.0
        ) == true
    )

    // 5. Existing Pass-4 item underneath an OVERLAPPING higher-Z Pass-4 item is NOT eligible.
    #expect(
        AnnotationCanvasView.canUseFastForegroundOverlay(
            activeItem: rectA,
            inDocumentItems: [rectA, arrowOverlapA],
            isNewDraft: false,
            scaleFactor: 2.0
        ) == false
    )

    // 6. Topmost Pass-4 item overlapping a lower-Z Pass-4 item IS eligible (it sits on top!).
    #expect(
        AnnotationCanvasView.canUseFastForegroundOverlay(
            activeItem: arrowOverlapA,
            inDocumentItems: [rectA, arrowOverlapA],
            isNewDraft: false,
            scaleFactor: 2.0
        ) == true
    )
}

// MARK: - 3. End-to-End 120Hz Layered Drag Skips Base Recompositing

@MainActor
@Test func liveVectorDraftAndDragPerformZeroBaseRendersPerFrameAndHitRedactionCache() throws {
    let store = makeDetailedBackingStore(width: 240, height: 180, scaleFactor: 2.0)
    let redactions: [AnnotationItem] = [
        AnnotationItem(
            payload: .redaction(rect: CGRect(x: 10, y: 10, width: 60, height: 24), style: .blur, source: .manual, severity: .user),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(rect: CGRect(x: 10, y: 44, width: 60, height: 24), style: .pixelate, source: .manual, severity: .user),
            style: .defaultAnnotation
        )
    ]
    let doc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: store.scaleFactor,
        items: redactions
    )
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: doc,
        mode: .captureSelection,
        autoStartRedactionScan: false
    )

    // Initial render populated the 2 redaction cache entries once.
    #expect(canvas.baseCompositeRenderCount == 1)
    #expect(canvas.redactionCache.cacheMissCount == 2)
    #expect(canvas.redactionCache.cacheHitCount == 0)

    // 1. Draw a new rectangle across 10 drag frames -> 0 base renders during drag!
    canvas.selectTool(.rectangle)
    canvas.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, location: CGPoint(x: 60, y: 20)))
    #expect(canvas.baseCompositeRenderCount == 1)

    for step in 1...10 {
        let pt = CGPoint(x: 60 + CGFloat(step * 4), y: 20 + CGFloat(step * 3))
        canvas.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, location: pt))
    }
    #expect(canvas.baseCompositeRenderCount == 1)
    #expect(canvas.redactionCache.cacheMissCount == 2)

    canvas.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, location: CGPoint(x: 100, y: 50)))
    #expect(canvas.document.items.count == 3)
    #expect(canvas.baseCompositeRenderCount == 2)
    // Commit re-rendered the base image with 100% cache hits on both redactions (0 new misses!).
    #expect(canvas.redactionCache.cacheMissCount == 2)
    #expect(canvas.redactionCache.cacheHitCount == 2)

    // 2. Select and drag the newly created rectangle across 10 frames -> 1 base split render, then 0 per frame!
    canvas.selectTool(.select)
    // Click on top edge of rectangle (view coords: x=80, y=50).
    canvas.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, location: CGPoint(x: 80, y: 50)))
    // Unmoved click should not re-render base image at all.
    #expect(canvas.baseCompositeRenderCount == 2)

    for step in 1...10 {
        let pt = CGPoint(x: 80 - CGFloat(step), y: 50 + CGFloat(step))
        canvas.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, location: pt))
    }
    // Only 1 split render on first moved frame, 0 renders on the remaining 9 drag frames!
    #expect(canvas.baseCompositeRenderCount == 3)
    #expect(canvas.redactionCache.cacheMissCount == 2)
    #expect(canvas.redactionCache.cacheHitCount == 4)

    canvas.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, location: CGPoint(x: 70, y: 60)))
    #expect(canvas.baseCompositeRenderCount == 4)
    #expect(canvas.redactionCache.cacheMissCount == 2)
    #expect(canvas.redactionCache.cacheHitCount == 6)

    canvas.teardown()
    #expect(canvas.redactionCache.cachedFilteredImageCount == 0)
    #expect(canvas.redactionCache.cachedSmartFillCount == 0)
}

@Test func redactionRenderCacheEnforcesFilteredImageByteBudgetAndReadOnlyMode() throws {
    let base = makeDetailedBackingStore(width: 200, height: 160, scaleFactor: 1.0)
    // Each 50x40 RGBA8888 filtered image is ~8000 bytes; cap at 20000 bytes -> max 2 images retained.
    let cache = RedactionRenderCache(maxEntries: 64, maxFilteredImageBytes: 20_000)

    for step in 0..<5 {
        let blur = AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: CGFloat(step * 20), y: 20, width: 50, height: 40),
                style: .blur,
                source: .manual,
                severity: .user
            ),
            style: .defaultAnnotation
        )
        let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: [blur])
        _ = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: cache)
    }

    #expect(cache.cachedFilteredImageBytes <= 20_000)
    #expect(cache.cachedFilteredImageCount <= 2)

    let countBeforeReadOnly = cache.cachedFilteredImageCount
    let bytesBeforeReadOnly = cache.cachedFilteredImageBytes

    // Transient drag renders inside `performReadOnly` must NOT pollute or evict committed entries.
    let transientBlur = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 110, y: 80, width: 50, height: 40),
            style: .blur,
            source: .manual,
            severity: .user
        ),
        style: .defaultAnnotation
    )
    let transientDoc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: [transientBlur])
    _ = try cache.performReadOnly {
        try CanvasCompositor.render(document: transientDoc, backingStore: base, redactionCache: cache)
    }
    #expect(cache.cachedFilteredImageCount == countBeforeReadOnly)
    #expect(cache.cachedFilteredImageBytes == bytesBeforeReadOnly)
}

@MainActor
@Test func captureOverlayViewUsesRetinaContentsScaleAndSkipsRedundantShapeRebuilds() throws {
    let backing = makeDetailedBackingStore(width: 800, height: 600, scaleFactor: 2.0)
    let geometry = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 400, height: 300),
        scaleFactor: 2.0,
        primaryDisplayHeight: 300
    )
    let windowCandidate = WindowCandidate(
        windowID: 42,
        ownerPID: 99999,
        ownerName: "TestApp",
        title: "Main",
        cgBounds: CGRect(x: 40, y: 40, width: 200, height: 150),
        layer: 0,
        alpha: 1.0
    )
    let snapEngine = WindowSnapEngine(windows: [windowCandidate], excludedWindowIDs: [])
    let frameData = CapturedDisplayFrame(geometry: geometry, backingStore: backing)
    let overlay = CaptureOverlayView(
        frameData: frameData,
        snapEngine: snapEngine,
        accessibilityEnabled: false,
        autoCopyOnSelection: true
    )
    defer { overlay.teardown() }

    #expect(overlay.shapeLayerContentsScaleForTesting == 2.0)

    overlay.setActive(true, initialGlobalMouseLocation: CGPoint(x: 100, y: 180))
    let rebuildsAfterFirstHover = overlay.shapePathRebuildCountForTesting

    // Moving cursor repeatedly within the exact same hovered window rect must NOT rebuild shape paths.
    for dx in 1...20 {
        let pt = CGPoint(x: 100 + CGFloat(dx * 2), y: 180)
        overlay.mouseMoved(with: try makeMouseEvent(type: .mouseMoved, location: pt))
    }
    #expect(overlay.shapePathRebuildCountForTesting == rebuildsAfterFirstHover)
}

@MainActor
@Test func inlineTextCommitAtBottomRightEdgePreservesClampedOriginInsideBounds() throws {
    let backing = makeDetailedBackingStore(width: 400, height: 300, scaleFactor: 2.0)
    let doc = CanvasDocument(baseImageSize: backing.pixelSize, baseScaleFactor: backing.scaleFactor)
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 200, height: 150),
        backingStore: backing,
        document: doc,
        mode: .captureSelection,
        autoStartRedactionScan: false
    )
    defer { canvas.teardown() }

    canvas.selectTool(.text)
    // Click 4 pt from bottom-right corner (view coords x=196, y=4 -> pixel x=392, y=292).
    canvas.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, location: CGPoint(x: 196, y: 4)))
    #expect(canvas.isEditingText == true)

    let textView = try #require(canvas.subviews.compactMap { $0 as? NSTextView }.first)
    textView.string = "EdgeText"
    textView.didChangeText()
    canvas.commitActiveTextIfNeeded()

    #expect(canvas.document.items.count == 1)
    guard case .text(let origin, let content, _, _) = canvas.document.items[0].payload else {
        Issue.record("Expected committed .text item")
        return
    }
    #expect(content == "EdgeText")
    // Origin must have been clamped inward from (392, 292) so text stays inside image bounds.
    #expect(origin.x < 360)
    #expect(origin.y < 280)
}
