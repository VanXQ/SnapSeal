import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation
import Testing
@testable import CanvasRender

private func makeCanvasStore(
    width: Int,
    height: Int,
    scaleFactor: CGFloat = 1.0,
    pixelWriter: (_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8, UInt8)
) -> ImageBackingStore {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let (r, g, b, a) = pixelWriter(x, y)
            let offset = (y * width + x) * 4
            bytes[offset] = r
            bytes[offset + 1] = g
            bytes[offset + 2] = b
            bytes[offset + 3] = a
        }
    }
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let image = bytes.withUnsafeMutableBytes { buffer -> CGImage in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        return context.makeImage()!
    }
    return ImageBackingStore(cgImage: image, scaleFactor: scaleFactor)
}

private func samplePixel(
    _ store: ImageBackingStore,
    x: Int,
    y: Int
) throws -> SampledPixelColor {
    try #require(LoupePixelSampler.sample(in: store, atPixel: CGPoint(x: x, y: y)))
}

@Test func emptyDocumentReturnsIdenticalBackingStore() throws {
    let base = makeCanvasStore(width: 64, height: 48, scaleFactor: 2.0) { _, _ in
        (0x12, 0x34, 0x56, 0xFF)
    }
    let document = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: base.scaleFactor)
    let rendered = try CanvasCompositor.render(document: document, backingStore: base)

    #expect(rendered === base)
    #expect(rendered.cgImage.width == 64)
    #expect(rendered.cgImage.height == 48)
    #expect(rendered.scaleFactor == 2.0)
    let p = try samplePixel(rendered, x: 10, y: 10)
    #expect(p == SampledPixelColor(red: 0x12, green: 0x34, blue: 0x56))
}

@Test func rectangleAndEllipsePaintBorderAndInteriorCorrectly() throws {
    let base = makeCanvasStore(width: 120, height: 120) { _, _ in
        (0xFF, 0xFF, 0xFF, 0xFF)
    }
    let items: [AnnotationItem] = [
        AnnotationItem(
            payload: .rectangle(rect: CGRect(x: 10, y: 10, width: 40, height: 40), cornerRadius: 0),
            style: AnnotationStyle(strokeColor: .accentRed, lineWidth: 4, filled: false)
        ),
        AnnotationItem(
            payload: .rectangle(rect: CGRect(x: 60, y: 10, width: 40, height: 40), cornerRadius: 4),
            style: AnnotationStyle(strokeColor: .accentBlue, lineWidth: 2, filled: true)
        ),
        AnnotationItem(
            payload: .ellipse(rect: CGRect(x: 10, y: 65, width: 40, height: 40)),
            style: AnnotationStyle(strokeColor: .accentGreen, lineWidth: 4, filled: false)
        ),
        AnnotationItem(
            payload: .ellipse(rect: CGRect(x: 60, y: 65, width: 40, height: 40)),
            style: AnnotationStyle(strokeColor: .accentPurple, lineWidth: 2, filled: true)
        )
    ]
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: items)
    let rendered = try CanvasCompositor.render(document: doc, backingStore: base)

    // Hollow red rectangle: border red, center white
    let hollowRectBorder = try samplePixel(rendered, x: 30, y: 10)
    #expect(hollowRectBorder.red > 200 && hollowRectBorder.green < 100 && hollowRectBorder.blue < 100)
    let hollowRectCenter = try samplePixel(rendered, x: 30, y: 30)
    #expect(hollowRectCenter.red > 245 && hollowRectCenter.green > 245 && hollowRectCenter.blue > 245)

    // Filled blue rectangle: center blue
    let filledRectCenter = try samplePixel(rendered, x: 80, y: 30)
    #expect(filledRectCenter.blue > 200 && filledRectCenter.red < 100)

    // Hollow green ellipse: top perimeter green, center white
    let hollowEllipseTop = try samplePixel(rendered, x: 30, y: 65)
    #expect(hollowEllipseTop.green > 160 && hollowEllipseTop.red < 100)
    let hollowEllipseCenter = try samplePixel(rendered, x: 30, y: 85)
    #expect(hollowEllipseCenter.red > 245 && hollowEllipseCenter.green > 245 && hollowEllipseCenter.blue > 245)

    // Filled purple ellipse: center purple, bbox corner white
    let filledEllipseCenter = try samplePixel(rendered, x: 80, y: 85)
    #expect(filledEllipseCenter.red > 130 && filledEllipseCenter.blue > 200 && filledEllipseCenter.green < 120)
    let filledEllipseCorner = try samplePixel(rendered, x: 61, y: 66)
    #expect(filledEllipseCorner.red > 245 && filledEllipseCorner.green > 245 && filledEllipseCorner.blue > 245)
}

@Test func curvedBezierArrowPaintsAlongControlApex() throws {
    let base = makeCanvasStore(width: 160, height: 120) { _, _ in
        (0xFF, 0xFF, 0xFF, 0xFF)
    }
    // B(0.5) = 0.25*(20,90) + 0.5*(80,10) + 0.25*(140,90) = (80, 50)
    let arrow = AnnotationItem(
        payload: .arrow(
            start: CGPoint(x: 20, y: 90),
            control: CGPoint(x: 80, y: 10),
            end: CGPoint(x: 140, y: 90)
        ),
        style: AnnotationStyle(strokeColor: .accentRed, lineWidth: 5, filled: false)
    )
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: [arrow])
    let rendered = try CanvasCompositor.render(document: doc, backingStore: base)

    // Apex of quadratic Bezier curve must be painted red
    let apex = try samplePixel(rendered, x: 80, y: 50)
    #expect(apex.red > 200 && apex.green < 100 && apex.blue < 100)

    // Straight chord midpoint (80, 90) must stay untouched white
    let chord = try samplePixel(rendered, x: 80, y: 90)
    #expect(chord.red > 245 && chord.green > 245 && chord.blue > 245)
}

@Test func stepBadgePaintsAccentCircleTailAndWhiteDigits() throws {
    let base = makeCanvasStore(width: 100, height: 100) { _, _ in
        (0x1E, 0x1E, 0x1E, 0xFF)
    }
    let badge = AnnotationItem(
        payload: .stepBadge(center: CGPoint(x: 50, y: 50), tail: CGPoint(x: 80, y: 72), number: 1),
        style: AnnotationStyle(strokeColor: .accentBlue, lineWidth: 2, filled: false)
    )
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: [badge])
    let rendered = try CanvasCompositor.render(document: doc, backingStore: base)

    var foundBlueFill = false
    var foundWhiteDigit = false
    for y in 40...60 {
        for x in 40...60 {
            let p = try samplePixel(rendered, x: x, y: y)
            if p.blue > 200 && p.red < 100 {
                foundBlueFill = true
            }
            if p.red > 210 && p.green > 210 && p.blue > 210 {
                foundWhiteDigit = true
            }
        }
    }
    #expect(foundBlueFill)
    #expect(foundWhiteDigit)

    // Background corner untouched
    let corner = try samplePixel(rendered, x: 8, y: 8)
    #expect(corner == SampledPixelColor(red: 0x1E, green: 0x1E, blue: 0x1E))
}

@Test func multiplyHighlighterTintsWhiteAndPreservesDarkText() throws {
    let base = makeCanvasStore(width: 100, height: 60) { x, y in
        // Dark text bar at y = 28...32
        if x >= 20 && x <= 80 && y >= 28 && y <= 32 {
            return (0x10, 0x10, 0x10, 0xFF)
        }
        return (0xFF, 0xFF, 0xFF, 0xFF)
    }
    let highlighter = AnnotationItem(
        payload: .highlighter(
            points: [CGPoint(x: 10, y: 30), CGPoint(x: 90, y: 30)],
            width: 24
        ),
        style: .defaultHighlighter
    )
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: [highlighter])
    let rendered = try CanvasCompositor.render(document: doc, backingStore: base)

    // White paper inside stroke becomes tinted yellow (blue channel drops noticeably)
    let tintedWhite = try samplePixel(rendered, x: 50, y: 22)
    #expect(tintedWhite.red > 235)
    #expect(tintedWhite.green > 215)
    #expect(tintedWhite.blue < 185)

    // Dark text inside stroke stays dark (multiply keeps dark ink legible)
    let darkText = try samplePixel(rendered, x: 50, y: 30)
    #expect(darkText.red < 35 && darkText.green < 35 && darkText.blue < 35)

    // Outside stroke remains pure white
    let outside = try samplePixel(rendered, x: 50, y: 4)
    #expect(outside == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))
}

@Test func multiSpotlightUnionCutoutDimsExteriorWithoutDoubleDarkening() throws {
    let base = makeCanvasStore(width: 160, height: 100) { _, _ in
        (0xFF, 0xFF, 0xFF, 0xFF)
    }
    let items: [AnnotationItem] = [
        AnnotationItem(
            payload: .spotlight(rect: CGRect(x: 10, y: 20, width: 50, height: 60), dimOpacity: 0.6),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .spotlight(rect: CGRect(x: 90, y: 20, width: 50, height: 60), dimOpacity: 0.5),
            style: .defaultAnnotation
        )
    ]
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: items)
    let rendered = try CanvasCompositor.render(document: doc, backingStore: base)

    // Inside spotlight 1 -> full original brightness
    let insideA = try samplePixel(rendered, x: 35, y: 50)
    #expect(insideA == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))

    // Inside spotlight 2 -> full original brightness
    let insideB = try samplePixel(rendered, x: 115, y: 50)
    #expect(insideB == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))

    // Exterior -> dimmed once at max(0.6, 0.5) = 0.6 -> ~102 (NOT double-darkened ~51)
    let outside = try samplePixel(rendered, x: 75, y: 50)
    #expect(outside.red >= 88 && outside.red <= 116)
    #expect(outside.green >= 88 && outside.green <= 116)
    #expect(outside.blue >= 88 && outside.blue <= 116)

    // Overlapping spotlights must ALSO keep their intersection bright (true union, never even-odd inverted)
    let overlappingDoc = CanvasDocument(
        baseImageSize: base.pixelSize,
        baseScaleFactor: 1.0,
        items: [
            AnnotationItem(
                payload: .spotlight(rect: CGRect(x: 20, y: 20, width: 70, height: 60), dimOpacity: 0.6),
                style: .defaultAnnotation
            ),
            AnnotationItem(
                payload: .spotlight(rect: CGRect(x: 60, y: 20, width: 70, height: 60), dimOpacity: 0.6),
                style: .defaultAnnotation
            )
        ]
    )
    let overlappingRendered = try CanvasCompositor.render(document: overlappingDoc, backingStore: base)
    let overlapCenter = try samplePixel(overlappingRendered, x: 75, y: 50)
    #expect(overlapCenter == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))
}

@Test func redactionSmartFillMatchesSurroundingDarkBackground() throws {
    let targetRect = CGRect(x: 25, y: 25, width: 50, height: 30)
    let base = makeCanvasStore(width: 100, height: 80) { x, y in
        if x >= 25 && x < 75 && y >= 25 && y < 55 {
            return (0xFF, 0xFF, 0xFF, 0xFF)
        }
        return (0x1E, 0x1E, 0x1E, 0xFF)
    }
    let redaction = AnnotationItem(
        payload: .redaction(rect: targetRect, style: .smartFill, source: .manual, severity: nil),
        style: .defaultAnnotation
    )
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: [redaction])
    let rendered = try CanvasCompositor.render(document: doc, backingStore: base)

    let center = try samplePixel(rendered, x: 50, y: 40)
    #expect(abs(Int(center.red) - 30) <= 3)
    #expect(abs(Int(center.green) - 30) <= 3)
    #expect(abs(Int(center.blue) - 30) <= 3)

    let outside = try samplePixel(rendered, x: 5, y: 5)
    #expect(outside == SampledPixelColor(red: 0x1E, green: 0x1E, blue: 0x1E))
}

@Test func redactionPixelateAndBlurAlterStripesStrictlyInsideTargetRect() throws {
    // High-contrast 1px alternating black/white vertical stripes
    let base = makeCanvasStore(width: 100, height: 80) { x, _ in
        x % 2 == 0 ? (0x00, 0x00, 0x00, 0xFF) : (0xFF, 0xFF, 0xFF, 0xFF)
    }
    let targetRect = CGRect(x: 20, y: 20, width: 60, height: 40)

    // 1. Pixelate
    let pixelateDoc = CanvasDocument(
        baseImageSize: base.pixelSize,
        baseScaleFactor: 1.0,
        items: [
            AnnotationItem(
                payload: .redaction(rect: targetRect, style: .pixelate, source: .manual, severity: nil),
                style: .defaultAnnotation
            )
        ]
    )
    let pixelated = try CanvasCompositor.render(document: pixelateDoc, backingStore: base)

    // Count high-contrast adjacent transitions inside target row y=40 (original had 49 transitions across x=25..<75)
    var pixelateTransitions = 0
    for x in 25..<74 {
        let a = try samplePixel(pixelated, x: x, y: 40)
        let b = try samplePixel(pixelated, x: x + 1, y: 40)
        if abs(Int(a.red) - Int(b.red)) > 200 {
            pixelateTransitions += 1
        }
    }
    #expect(pixelateTransitions < 15)

    // Outside target rect remains 100% untouched
    #expect(try samplePixel(pixelated, x: 4, y: 5) == SampledPixelColor(red: 0x00, green: 0x00, blue: 0x00))
    #expect(try samplePixel(pixelated, x: 5, y: 5) == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))

    // 2. Blur
    let blurDoc = CanvasDocument(
        baseImageSize: base.pixelSize,
        baseScaleFactor: 1.0,
        items: [
            AnnotationItem(
                payload: .redaction(rect: targetRect, style: .blur, source: .manual, severity: nil),
                style: .defaultAnnotation
            )
        ]
    )
    let blurred = try CanvasCompositor.render(document: blurDoc, backingStore: base)

    // Interior stripes blur to mid-gray (neither pure 0 nor pure 255)
    let blurCenter = try samplePixel(blurred, x: 50, y: 40)
    #expect(blurCenter.red >= 70 && blurCenter.red <= 190)
    // Edge inside blur rect must not darken to black
    let blurEdge = try samplePixel(blurred, x: 21, y: 40)
    #expect(blurEdge.red >= 60 && blurEdge.red <= 200)

    // Outside target rect remains 100% untouched
    #expect(try samplePixel(blurred, x: 4, y: 5) == SampledPixelColor(red: 0x00, green: 0x00, blue: 0x00))
    #expect(try samplePixel(blurred, x: 5, y: 5) == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))
}

@Test func loupeMagnifiesSourceAndNeverLeaksRedactedSecret() throws {
    let base = makeCanvasStore(width: 200, height: 120) { x, y in
        // Visible green 10x10 square centered at (40, 60)
        if x >= 35 && x < 45 && y >= 55 && y < 65 {
            return (0x10, 0xD0, 0x30, 0xFF)
        }
        // Bright white secret 10x10 square centered at (40, 30)
        if x >= 35 && x < 45 && y >= 25 && y < 35 {
            return (0xFF, 0xFF, 0xFF, 0xFF)
        }
        return (0x1E, 0x1E, 0x1E, 0xFF)
    }

    // Loupe 1 magnifies the visible green 10x10 square at 2x -> becomes 20x20 centered at (140, 60)
    let magnifyDoc = CanvasDocument(
        baseImageSize: base.pixelSize,
        baseScaleFactor: 1.0,
        items: [
            AnnotationItem(
                payload: .loupe(
                    sourceCenter: CGPoint(x: 40, y: 60),
                    displayCenter: CGPoint(x: 140, y: 60),
                    radius: 30,
                    magnification: 2.0
                ),
                style: AnnotationStyle(strokeColor: .accentBlue, lineWidth: 2, filled: false)
            )
        ]
    )
    let magnified = try CanvasCompositor.render(document: magnifyDoc, backingStore: base)
    let loupeCenter = try samplePixel(magnified, x: 140, y: 60)
    #expect(loupeCenter.green > 170 && loupeCenter.red < 60)
    // 8px from center is within 2x magnified 10px half-width, proving 2x scaling
    let loupeScaled = try samplePixel(magnified, x: 148, y: 60)
    #expect(loupeScaled.green > 170 && loupeScaled.red < 60)

    // Loupe 2 points at the redacted secret -> must magnify the smart-filled #1E1E1E background, NEVER white!
    let redactedLoupeDoc = CanvasDocument(
        baseImageSize: base.pixelSize,
        baseScaleFactor: 1.0,
        items: [
            AnnotationItem(
                payload: .loupe(
                    sourceCenter: CGPoint(x: 40, y: 30),
                    displayCenter: CGPoint(x: 140, y: 30),
                    radius: 24,
                    magnification: 2.0
                ),
                style: AnnotationStyle(strokeColor: .accentBlue, lineWidth: 2, filled: false)
            ),
            AnnotationItem(
                payload: .redaction(
                    rect: CGRect(x: 30, y: 20, width: 20, height: 20),
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                ),
                style: .defaultAnnotation
            )
        ]
    )
    let redactedLoupe = try CanvasCompositor.render(document: redactedLoupeDoc, backingStore: base)
    let secretInLoupe = try samplePixel(redactedLoupe, x: 140, y: 30)
    #expect(abs(Int(secretInLoupe.red) - 30) <= 5)
    #expect(abs(Int(secretInLoupe.green) - 30) <= 5)
    #expect(abs(Int(secretInLoupe.blue) - 30) <= 5)
}

@Test func textWithCapsuleBackgroundDrawsVisibleCapsuleAndGlyphsAtOrigin() throws {
    let base = makeCanvasStore(width: 200, height: 90) { _, _ in
        (0xFF, 0xFF, 0xFF, 0xFF)
    }
    let textItem = AnnotationItem(
        payload: .text(
            origin: CGPoint(x: 20, y: 20),
            content: "SnapSeal\nTest",
            fontSize: 18,
            capsuleBackground: true
        ),
        style: AnnotationStyle(strokeColor: .accentBlue, lineWidth: 2, filled: false)
    )
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: [textItem])
    let rendered = try CanvasCompositor.render(document: doc, backingStore: base)

    var foundBlueCapsule = false
    var foundLightGlyph = false
    for y in 20..<75 {
        for x in 20..<130 {
            let p = try samplePixel(rendered, x: x, y: y)
            if p.blue > 180 && p.red < 100 {
                foundBlueCapsule = true
            }
            if foundBlueCapsule && p.red > 220 && p.green > 220 && p.blue > 220 {
                foundLightGlyph = true
            }
        }
    }
    #expect(foundBlueCapsule)
    #expect(foundLightGlyph)

    // Untouched corner stays white
    let farPixel = try samplePixel(rendered, x: 190, y: 10)
    #expect(farPixel == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))

    // Empty text does not paint any pixels
    let emptyTextDoc = CanvasDocument(
        baseImageSize: base.pixelSize,
        baseScaleFactor: 1.0,
        items: [
            AnnotationItem(
                payload: .text(origin: CGPoint(x: 20, y: 20), content: "", fontSize: 18, capsuleBackground: true),
                style: AnnotationStyle(strokeColor: .accentRed, lineWidth: 2, filled: false)
            )
        ]
    )
    let emptyRendered = try CanvasCompositor.render(document: emptyTextDoc, backingStore: base)
    #expect(try samplePixel(emptyRendered, x: 25, y: 25) == SampledPixelColor(red: 0xFF, green: 0xFF, blue: 0xFF))
}

@Test func redactionBlurAtImageCornerDoesNotDarkenToBlack() throws {
    // 1. Uniform bright warm surface: corner blur with kvImageEdgeExtend must preserve color without dark vignette.
    let brightBase = makeCanvasStore(width: 100, height: 80) { _, _ in
        (0xF0, 0xDC, 0xC8, 0xFF)
    }
    let cornerItems: [AnnotationItem] = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 0, y: 0, width: 32, height: 24),
                style: .blur,
                source: .manual,
                severity: nil
            ),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 68, y: 56, width: 32, height: 24),
                style: .blur,
                source: .manual,
                severity: nil
            ),
            style: .defaultAnnotation
        )
    ]
    let cornerDoc = CanvasDocument(baseImageSize: brightBase.pixelSize, baseScaleFactor: 1.0, items: cornerItems)
    let blurredCorners = try CanvasCompositor.render(document: cornerDoc, backingStore: brightBase)

    for (x, y) in [(0, 0), (1, 1), (15, 12), (99, 79), (80, 68)] {
        let p = try samplePixel(blurredCorners, x: x, y: y)
        #expect(abs(Int(p.red) - 0xF0) <= 2)
        #expect(abs(Int(p.green) - 0xDC) <= 2)
        #expect(abs(Int(p.blue) - 0xC8) <= 2)
    }

    // 2. High-contrast light/mid stripes at (0, 0): corner pixel stays well above black.
    let stripeBase = makeCanvasStore(width: 80, height: 60) { x, _ in
        x % 2 == 0 ? (0x80, 0x80, 0x80, 0xFF) : (0xFF, 0xFF, 0xFF, 0xFF)
    }
    let stripeCornerDoc = CanvasDocument(
        baseImageSize: stripeBase.pixelSize,
        baseScaleFactor: 1.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: CGRect(x: 0, y: 0, width: 28, height: 20),
                    style: .blur,
                    source: .manual,
                    severity: nil
                ),
                style: .defaultAnnotation
            )
        ]
    )
    let blurredStripeCorner = try CanvasCompositor.render(document: stripeCornerDoc, backingStore: stripeBase)
    let topLeft = try samplePixel(blurredStripeCorner, x: 0, y: 0)
    #expect(topLeft.red >= 120 && topLeft.green >= 120 && topLeft.blue >= 120)
}

@Test func redactionTinyRectsPixelateAndBlurSafely() throws {
    let base = makeCanvasStore(width: 40, height: 30) { x, y in
        if x < 20 {
            return (0x40, 0x80, 0xC0, 0xFF)
        }
        return y % 2 == 0 ? (0x20, 0xA0, 0x60, 0xFF) : (0xE0, 0xE0, 0xE0, 0xFF)
    }

    let tinyRects = [
        CGRect(x: 0, y: 0, width: 1, height: 1),
        CGRect(x: 10, y: 10, width: 1, height: 1),
        CGRect(x: 0, y: 0, width: 3, height: 2),
        CGRect(x: 20, y: 10, width: 3, height: 2)
    ]

    for style in [RedactionStyle.pixelate, RedactionStyle.blur] {
        for rect in tinyRects {
            let doc = CanvasDocument(
                baseImageSize: base.pixelSize,
                baseScaleFactor: 1.0,
                items: [
                    AnnotationItem(
                        payload: .redaction(rect: rect, style: style, source: .manual, severity: nil),
                        style: .defaultAnnotation
                    )
                ]
            )
            let rendered = try CanvasCompositor.render(document: doc, backingStore: base)
            #expect(rendered.cgImage.width == 40)
            #expect(rendered.cgImage.height == 30)
            // Far corner outside tiny rect remains untouched
            let untouched = try samplePixel(rendered, x: 39, y: 29)
            #expect(untouched == SampledPixelColor(red: 0xE0, green: 0xE0, blue: 0xE0))
        }
    }

    // 1x1 backing store edge case (kernel larger than entire image)
    let oneByOne = makeCanvasStore(width: 1, height: 1) { _, _ in
        (0x33, 0x66, 0x99, 0xFF)
    }
    for style in [RedactionStyle.pixelate, RedactionStyle.blur] {
        let doc = CanvasDocument(
            baseImageSize: oneByOne.pixelSize,
            baseScaleFactor: 1.0,
            items: [
                AnnotationItem(
                    payload: .redaction(
                        rect: CGRect(x: 0, y: 0, width: 1, height: 1),
                        style: style,
                        source: .manual,
                        severity: nil
                    ),
                    style: .defaultAnnotation
                )
            ]
        )
        let rendered = try CanvasCompositor.render(document: doc, backingStore: oneByOne)
        let p = try samplePixel(rendered, x: 0, y: 0)
        #expect(abs(Int(p.red) - 0x33) <= 1)
        #expect(abs(Int(p.green) - 0x66) <= 1)
        #expect(abs(Int(p.blue) - 0x99) <= 1)
    }
}

@Test func redactionPixelateAndBlurCachedParityIsBitExact() throws {
    let base = makeCanvasStore(width: 120, height: 90) { x, y in
        let r = UInt8(((x * 7 + y * 3) % 256))
        let g = UInt8(((x * 5 + y * 11) % 256))
        let b = UInt8(((x * 13 + y * 2) % 256))
        return (r, g, b, 0xFF)
    }
    let items: [AnnotationItem] = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 7, y: 9, width: 41, height: 29),
                style: .pixelate,
                source: .manual,
                severity: nil
            ),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 61, y: 31, width: 47, height: 37),
                style: .blur,
                source: .manual,
                severity: nil
            ),
            style: .defaultAnnotation
        )
    ]
    let doc = CanvasDocument(baseImageSize: base.pixelSize, baseScaleFactor: 1.0, items: items)
    let cache = RedactionRenderCache()

    let uncached = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: nil)
    let cachedMiss = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: cache)
    let cachedHit = try CanvasCompositor.render(document: doc, backingStore: base, redactionCache: cache)

    func extractBytes(_ store: ImageBackingStore) -> [UInt8] {
        let w = store.cgImage.width
        let h = store.cgImage.height
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        out.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            ctx.draw(store.cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return out
    }

    let expectedBytes = extractBytes(uncached)
    #expect(extractBytes(cachedMiss) == expectedBytes)
    #expect(extractBytes(cachedHit) == expectedBytes)
    #expect(cache.cacheMissCount == 2)
    #expect(cache.cacheHitCount == 2)
}

// MARK: - Fail-Closed Redaction Compositing Guarantees (P0 #01)

@Test func redactionCompositingFailsClosedAcrossContextFilterAndOutputFailurePaths() {
    // Synthetic colored-block image: bright magenta secret block inside dark slate surround.
    let base = makeCanvasStore(width: 120, height: 80, scaleFactor: 2.0) { x, y in
        if x >= 24 && x < 96 && y >= 20 && y < 60 {
            return (0xFF, 0x00, 0xCC, 0xFF)
        }
        return (0x18, 0x20, 0x28, 0xFF)
    }
    let secretRect = CGRect(x: 24, y: 20, width: 72, height: 40)

    func doc(style: RedactionStyle) -> CanvasDocument {
        CanvasDocument(
            baseImageSize: base.pixelSize,
            baseScaleFactor: base.scaleFactor,
            items: [
                AnnotationItem(
                    payload: .redaction(
                        rect: secretRect,
                        style: style,
                        source: .auto(ruleID: "synthetic-secret"),
                        severity: .high
                    ),
                    style: .defaultAnnotation
                )
            ]
        )
    }

    // Path 1: Offscreen context creation failure MUST throw .contextCreationFailed (never return base).
    var contextFailHooks = CanvasCompositor.RenderHooks.live
    contextFailHooks.makeContext = { _, _ in nil }
    for style in RedactionStyle.allCases {
        do {
            _ = try CanvasCompositor.render(document: doc(style: style), backingStore: base, hooks: contextFailHooks)
            Issue.record("Expected contextCreationFailed for style \(style)")
        } catch let error as CanvasCompositorError {
            #expect(error == .contextCreationFailed)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    // Path 2: Local redaction filter failure (SmartFill / Mosaic / Blur) MUST throw .redactionFilterFailed(style:).
    var smartFillFailHooks = CanvasCompositor.RenderHooks.live
    smartFillFailHooks.makeSmartFillColor = { _, _ in nil }
    do {
        _ = try CanvasCompositor.render(document: doc(style: .smartFill), backingStore: base, hooks: smartFillFailHooks)
        Issue.record("Expected redactionFilterFailed(.smartFill)")
    } catch let error as CanvasCompositorError {
        #expect(error == .redactionFilterFailed(style: .smartFill))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }

    var pixelateFailHooks = CanvasCompositor.RenderHooks.live
    pixelateFailHooks.makePixelatedImage = { _, _ in nil }
    do {
        _ = try CanvasCompositor.render(document: doc(style: .pixelate), backingStore: base, hooks: pixelateFailHooks)
        Issue.record("Expected redactionFilterFailed(.pixelate)")
    } catch let error as CanvasCompositorError {
        #expect(error == .redactionFilterFailed(style: .pixelate))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }

    var blurFailHooks = CanvasCompositor.RenderHooks.live
    blurFailHooks.makeBlurredImage = { _, _ in nil }
    do {
        _ = try CanvasCompositor.render(document: doc(style: .blur), backingStore: base, hooks: blurFailHooks)
        Issue.record("Expected redactionFilterFailed(.blur)")
    } catch let error as CanvasCompositorError {
        #expect(error == .redactionFilterFailed(style: .blur))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }

    // Path 3: Final CGContext.makeImage() failure MUST throw .outputImageCreationFailed (never return base).
    var outputFailHooks = CanvasCompositor.RenderHooks.live
    outputFailHooks.makeOutputImage = { _ in nil }
    for style in RedactionStyle.allCases {
        do {
            _ = try CanvasCompositor.render(document: doc(style: style), backingStore: base, hooks: outputFailHooks)
            Issue.record("Expected outputImageCreationFailed for style \(style)")
        } catch let error as CanvasCompositorError {
            #expect(error == .outputImageCreationFailed)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

@MainActor
private final class RecordingOverlayFailClosedDelegate: CaptureOverlayViewDelegate {
    var copiedBackings: [ImageBackingStore] = []
    var savedBackings: [ImageBackingStore] = []
    var ocrBackings: [ImageBackingStore] = []
    var failedEvents: [(error: CanvasCompositorError?, action: String)] = []

    func overlayViewDidRequestHoverActivation(_ view: CaptureOverlayView) {}
    func overlayViewDidRequestPointerActivation(_ view: CaptureOverlayView) {}
    func overlayView(_ view: CaptureOverlayView, didCompleteCopy backing: ImageBackingStore) {
        copiedBackings.append(backing)
    }
    func overlayView(_ view: CaptureOverlayView, didCompleteSave backing: ImageBackingStore) {
        savedBackings.append(backing)
    }
    func overlayView(
        _ view: CaptureOverlayView,
        didCompletePin backing: ImageBackingStore,
        document: CanvasDocument,
        globalFrame: CGRect
    ) {}
    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String) {}
    func overlayView(_ view: CaptureOverlayView, didRequestOCR backing: ImageBackingStore) {
        ocrBackings.append(backing)
    }
    func overlayView(_ view: CaptureOverlayView, didFailCompositing error: any Error, action: String) {
        failedEvents.append((error as? CanvasCompositorError, action))
    }
    func overlayViewDidCancel(_ view: CaptureOverlayView) {}
}

@MainActor
@Test func captureOverlayBlocksCopySaveAndOCROnCompositingFailureWithZeroLeak() throws {
    let base = makeCanvasStore(width: 240, height: 160, scaleFactor: 2.0) { x, y in
        if x >= 40 && x < 200 && y >= 40 && y < 120 {
            return (0xFF, 0x20, 0x20, 0xFF)
        }
        return (0x10, 0x10, 0x10, 0xFF)
    }
    let geometry = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 120, height: 80),
        scaleFactor: 2.0,
        primaryDisplayHeight: 80
    )
    let frameData = CapturedDisplayFrame(geometry: geometry, backingStore: base)
    let snapEngine = WindowSnapEngine(windows: [], excludedWindowIDs: [])
    let candidate = RedactionCandidate(
        ruleID: "synthetic-secret",
        label: "Secret",
        matchedText: "SYNTHETIC_BLOCK",
        pixelRect: CGRect(x: 20, y: 20, width: 80, height: 40),
        severity: .high
    )

    var contextFail = CanvasCompositor.RenderHooks.live
    contextFail.makeContext = { _, _ in nil }
    var filterFail = CanvasCompositor.RenderHooks.live
    filterFail.makeBlurredImage = { _, _ in nil }
    var outputFail = CanvasCompositor.RenderHooks.live
    outputFail.makeOutputImage = { _ in nil }

    let failureCases: [(hooks: CanvasCompositor.RenderHooks, style: RedactionStyle, expected: CanvasCompositorError)] = [
        (contextFail, .smartFill, .contextCreationFailed),
        (filterFail, .blur, .redactionFilterFailed(style: .blur)),
        (outputFail, .pixelate, .outputImageCreationFailed)
    ]

    for testCase in failureCases {
        let overlay = CaptureOverlayView(
            frameData: frameData,
            snapEngine: snapEngine,
            accessibilityEnabled: false,
            autoCopyOnSelection: false
        )
        let delegate = RecordingOverlayFailClosedDelegate()
        overlay.delegate = delegate

        let hooks = testCase.hooks
        overlay.enterAnnotationEditing(
            for: CGRect(x: 10, y: 10, width: 100, height: 60),
            initialCandidates: [candidate],
            compositor: { doc, backing, cache in
                try CanvasCompositor.render(
                    document: doc,
                    backingStore: backing,
                    redactionCache: cache,
                    hooks: hooks
                )
            },
            autoStartRedactionScan: false
        )

        let canvas = try #require(overlay.annotationCanvasView)
        canvas.setRedactionStyle(testCase.style)
        #expect(canvas.applySmartRedaction(forceApply: true) == 1)

        // Attempt Copy, Save, and OCR through the overlay delegate callbacks.
        overlay.annotationCanvasDidRequestCopy(canvas)
        overlay.annotationCanvasDidRequestSave(canvas)
        overlay.annotationCanvasDidRequestOCR(canvas)

        #expect(delegate.copiedBackings.isEmpty)
        #expect(delegate.savedBackings.isEmpty)
        #expect(delegate.ocrBackings.isEmpty)
        #expect(delegate.failedEvents.count == 3)
        #expect(delegate.failedEvents.map(\.action) == ["copy", "save", "OCR"])
        #expect(delegate.failedEvents.allSatisfy { $0.error == testCase.expected })

        overlay.teardown()
    }
}
