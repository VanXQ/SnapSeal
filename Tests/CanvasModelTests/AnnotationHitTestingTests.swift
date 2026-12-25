import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

@Test func viewportTransformRoundTripAcrossScalesAndZooms() {
    struct Case {
        let imageSize: CGSize
        let viewBounds: CGRect
        let expectedScaleX: CGFloat
        let expectedScaleY: CGFloat
    }

    let cases: [Case] = [
        // 1x native
        Case(
            imageSize: CGSize(width: 800, height: 600),
            viewBounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            expectedScaleX: 1.0,
            expectedScaleY: 1.0
        ),
        // 2x Retina
        Case(
            imageSize: CGSize(width: 1600, height: 1200),
            viewBounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            expectedScaleX: 2.0,
            expectedScaleY: 2.0
        ),
        // 3x Super-Retina
        Case(
            imageSize: CGSize(width: 2400, height: 1800),
            viewBounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            expectedScaleX: 3.0,
            expectedScaleY: 3.0
        ),
        // 0.5x zoomed-out viewport of a 2x image with non-zero view origin
        Case(
            imageSize: CGSize(width: 1600, height: 1200),
            viewBounds: CGRect(x: 50, y: 40, width: 400, height: 300),
            expectedScaleX: 4.0,
            expectedScaleY: 4.0
        ),
        // 2.0x zoomed-in viewport of a 2x image with negative scrolled origin
        Case(
            imageSize: CGSize(width: 1600, height: 1200),
            viewBounds: CGRect(x: -120, y: -80, width: 1600, height: 1200),
            expectedScaleX: 1.0,
            expectedScaleY: 1.0
        )
    ]

    for testCase in cases {
        let transform = ViewportTransform(
            imagePixelSize: testCase.imageSize,
            viewBounds: testCase.viewBounds
        )
        #expect(abs(transform.scaleX - testCase.expectedScaleX) < 1e-6)
        #expect(abs(transform.scaleY - testCase.expectedScaleY) < 1e-6)
        #expect(abs(transform.averagePixelsPerViewPoint - (testCase.expectedScaleX + testCase.expectedScaleY) * 0.5) < 1e-6)

        // Verify top-left (pixel) <-> top-left (view, y = maxY) and bottom-left (view, y = minY) Y-flip
        let topLeftView = CGPoint(x: testCase.viewBounds.minX, y: testCase.viewBounds.maxY)
        let topLeftPx = transform.viewPointToPixelPoint(topLeftView)
        #expect(abs(topLeftPx.x - 0) < 0.5)
        #expect(abs(topLeftPx.y - 0) < 0.5)

        let bottomLeftView = CGPoint(x: testCase.viewBounds.minX, y: testCase.viewBounds.minY)
        let bottomLeftPx = transform.viewPointToPixelPoint(bottomLeftView)
        #expect(abs(bottomLeftPx.x - 0) < 0.5)
        #expect(abs(bottomLeftPx.y - testCase.imageSize.height) < 0.5)

        let topRightView = CGPoint(x: testCase.viewBounds.maxX, y: testCase.viewBounds.maxY)
        let topRightPx = transform.viewPointToPixelPoint(topRightView)
        #expect(abs(topRightPx.x - testCase.imageSize.width) < 0.5)
        #expect(abs(topRightPx.y - 0) < 0.5)

        let bottomRightView = CGPoint(x: testCase.viewBounds.maxX, y: testCase.viewBounds.minY)
        let bottomRightPx = transform.viewPointToPixelPoint(bottomRightView)
        #expect(abs(bottomRightPx.x - testCase.imageSize.width) < 0.5)
        #expect(abs(bottomRightPx.y - testCase.imageSize.height) < 0.5)

        // Interior point round-trip (< 0.5 px error)
        let samplePixelPoints = [
            CGPoint(x: 123.4, y: 89.6),
            CGPoint(x: testCase.imageSize.width * 0.5, y: testCase.imageSize.height * 0.5),
            CGPoint(x: testCase.imageSize.width - 17.25, y: testCase.imageSize.height - 42.75)
        ]
        for px in samplePixelPoints {
            let v = transform.pixelPointToViewPoint(px)
            let roundTrip = transform.viewPointToPixelPoint(v)
            #expect(abs(roundTrip.x - px.x) < 0.5)
            #expect(abs(roundTrip.y - px.y) < 0.5)
        }

        // Rect round-trip (< 0.5 px error)
        let samplePixelRect = CGRect(x: 100, y: 150, width: 320, height: 180)
        let viewRect = transform.pixelRectToViewRect(samplePixelRect)
        let roundTripRect = transform.viewRectToPixelRect(viewRect)
        #expect(abs(roundTripRect.minX - samplePixelRect.minX) < 0.5)
        #expect(abs(roundTripRect.minY - samplePixelRect.minY) < 0.5)
        #expect(abs(roundTripRect.width - samplePixelRect.width) < 0.5)
        #expect(abs(roundTripRect.height - samplePixelRect.height) < 0.5)
    }

    // Non-standardized viewBounds is standardized
    let nonStandard = ViewportTransform(
        imagePixelSize: CGSize(width: 800, height: 600),
        viewBounds: CGRect(x: 400, y: 300, width: -400, height: -300)
    )
    #expect(nonStandard.viewBounds == CGRect(x: 0, y: 0, width: 400, height: 300))
    #expect(nonStandard.scaleX == 2.0)
    #expect(nonStandard.scaleY == 2.0)
}

@Test func hitTestItemGeometryAcrossAllNinePayloads() {
    let imageSize = CGSize(width: 2000, height: 1500)
    let hollowStyle = AnnotationStyle(strokeColor: .accentRed, lineWidth: 3.0, filled: false)
    let filledStyle = AnnotationStyle(strokeColor: .accentBlue, lineWidth: 3.0, filled: true)

    // 1a. Hollow rectangle: hits edges, misses center
    let hollowRect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 100, y: 100, width: 200, height: 140), cornerRadius: 4),
        style: hollowStyle
    )
    var doc = CanvasDocument(baseImageSize: imageSize, baseScaleFactor: 2.0, items: [hollowRect])
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 170), tolerancePx: 8) == nil)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 102), tolerancePx: 8) == hollowRect.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 100, y: 170), tolerancePx: 8) == hollowRect.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 300, y: 240), tolerancePx: 8) == hollowRect.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 50, y: 50), tolerancePx: 8) == nil)

    // 1b. Filled rectangle: hits center and edge
    let filledRect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 100, y: 100, width: 200, height: 140), cornerRadius: 0),
        style: filledStyle
    )
    doc.items = [filledRect]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 170), tolerancePx: 8) == filledRect.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 50, y: 50), tolerancePx: 8) == nil)

    // 2a. Hollow ellipse: misses center, hits perimeter
    let hollowEllipse = AnnotationItem(
        payload: .ellipse(rect: CGRect(x: 400, y: 100, width: 200, height: 120)),
        style: hollowStyle
    )
    doc.items = [hollowEllipse]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 500, y: 160), tolerancePx: 8) == nil)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 500, y: 100), tolerancePx: 8) == hollowEllipse.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 600, y: 160), tolerancePx: 8) == hollowEllipse.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 400, y: 100), tolerancePx: 8) == nil) // bbox corner outside ellipse

    // 2b. Filled ellipse: hits center, misses bbox corner outside ellipse
    let filledEllipse = AnnotationItem(
        payload: .ellipse(rect: CGRect(x: 400, y: 100, width: 200, height: 120)),
        style: filledStyle
    )
    doc.items = [filledEllipse]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 500, y: 160), tolerancePx: 8) == filledEllipse.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 400, y: 100), tolerancePx: 8) == nil)

    // 3a. Straight arrow
    let straightArrow = AnnotationItem(
        payload: .arrow(start: CGPoint(x: 100, y: 400), control: nil, end: CGPoint(x: 300, y: 400)),
        style: hollowStyle
    )
    doc.items = [straightArrow]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 404), tolerancePx: 8) == straightArrow.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 440), tolerancePx: 8) == nil)

    // 3b. Curved quadratic Bezier arrow
    // B(0.5) = 0.25*(100,400) + 0.5*(200,200) + 0.25*(300,400) = (200, 300)
    let curvedArrow = AnnotationItem(
        payload: .arrow(start: CGPoint(x: 100, y: 400), control: CGPoint(x: 200, y: 200), end: CGPoint(x: 300, y: 400)),
        style: hollowStyle
    )
    doc.items = [curvedArrow]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 300), tolerancePx: 8) == curvedArrow.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 400), tolerancePx: 8) == nil) // straight chord misses curve

    // 4. StepBadge (circle + tail)
    let badge = AnnotationItem(
        payload: .stepBadge(center: CGPoint(x: 600, y: 400), tail: CGPoint(x: 700, y: 460), number: 1),
        style: hollowStyle
    )
    doc.items = [badge]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 600, y: 400), tolerancePx: 8) == badge.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 650, y: 430), tolerancePx: 8) == badge.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 700, y: 300), tolerancePx: 8) == nil)

    // 5. Highlighter polyline
    let highlighter = AnnotationItem(
        payload: .highlighter(
            points: [CGPoint(x: 100, y: 600), CGPoint(x: 250, y: 600), CGPoint(x: 250, y: 720)],
            width: 24
        ),
        style: .defaultHighlighter
    )
    doc.items = [highlighter]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 180, y: 608), tolerancePx: 6) == highlighter.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 256, y: 660), tolerancePx: 6) == highlighter.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 150, y: 680), tolerancePx: 6) == nil)

    // 6. Text
    let textItem = AnnotationItem(
        payload: .text(origin: CGPoint(x: 400, y: 600), content: "SnapSeal", fontSize: 32, capsuleBackground: true),
        style: hollowStyle
    )
    doc.items = [textItem]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 430, y: 618), tolerancePx: 6) == textItem.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 900, y: 900), tolerancePx: 6) == nil)

    // 7. Spotlight
    let spotlight = AnnotationItem(
        payload: .spotlight(rect: CGRect(x: 800, y: 200, width: 240, height: 140), dimOpacity: 0.6),
        style: hollowStyle
    )
    doc.items = [spotlight]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 920, y: 270), tolerancePx: 8) == spotlight.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 796, y: 270), tolerancePx: 8) == spotlight.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 700, y: 270), tolerancePx: 8) == nil)

    // 8. Loupe (display circle AND source circle)
    let loupe = AnnotationItem(
        payload: .loupe(
            sourceCenter: CGPoint(x: 1000, y: 800),
            displayCenter: CGPoint(x: 1300, y: 800),
            radius: 80,
            magnification: 2.0
        ),
        style: hollowStyle
    )
    doc.items = [loupe]
    // Source circle radius = 80 / 2 = 40
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 1020, y: 800), tolerancePx: 8) == loupe.id)
    // Display circle radius = 80
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 1350, y: 800), tolerancePx: 8) == loupe.id)
    // Gap between source (max x = 1040) and display (min x = 1220)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 1130, y: 800), tolerancePx: 8) == nil)

    // 9. Redaction
    let redaction = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 100, y: 900, width: 220, height: 40),
            style: .smartFill,
            source: .manual,
            severity: nil
        ),
        style: hollowStyle
    )
    doc.items = [redaction]
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 200, y: 920), tolerancePx: 8) == redaction.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 98, y: 920), tolerancePx: 8) == redaction.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 80, y: 920), tolerancePx: 8) == nil)

    // Non-finite point returns nil
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: CGFloat.nan, y: 920), tolerancePx: 8) == nil)
}

@Test func hitTestItemSelectsTopmostZOrder() {
    let bottom = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 100, y: 100, width: 300, height: 300),
            style: .blur,
            source: .manual,
            severity: nil
        ),
        style: .defaultAnnotation
    )
    let middle = AnnotationItem(
        payload: .spotlight(rect: CGRect(x: 150, y: 150, width: 200, height: 200), dimOpacity: 0.5),
        style: .defaultAnnotation
    )
    let top = AnnotationItem(
        payload: .ellipse(rect: CGRect(x: 200, y: 200, width: 100, height: 100)),
        style: AnnotationStyle(strokeColor: .accentGreen, lineWidth: 3, filled: true)
    )

    var doc = CanvasDocument(
        baseImageSize: CGSize(width: 1000, height: 1000),
        baseScaleFactor: 2.0,
        items: [bottom, middle, top]
    )

    // Center (250, 250) overlaps all 3 -> topmost wins
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 250, y: 250), tolerancePx: 8) == top.id)
    // (175, 175) overlaps bottom + middle -> middle wins
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 175, y: 175), tolerancePx: 8) == middle.id)
    // (120, 120) overlaps only bottom -> bottom wins
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 120, y: 120), tolerancePx: 8) == bottom.id)

    // Removing top exposes middle at (250, 250)
    doc.removeItem(id: top.id)
    #expect(CanvasHitTesting.hitTestItem(in: doc, atPixelPoint: CGPoint(x: 250, y: 250), tolerancePx: 8) == middle.id)
}

@Test func boundingPixelRectCoversAllNinePayloads() {
    let scale: CGFloat = 2.0
    let rect = AnnotationItem(payload: .rectangle(rect: CGRect(x: 10, y: 20, width: 100, height: 50), cornerRadius: 4))
    #expect(CanvasHitTesting.boundingPixelRect(of: rect, scaleFactor: scale) == CGRect(x: 10, y: 20, width: 100, height: 50))

    let ellipse = AnnotationItem(payload: .ellipse(rect: CGRect(x: 30, y: 40, width: 60, height: 80)))
    #expect(CanvasHitTesting.boundingPixelRect(of: ellipse, scaleFactor: scale) == CGRect(x: 30, y: 40, width: 60, height: 80))

    let curvedArrow = AnnotationItem(
        payload: .arrow(start: CGPoint(x: 0, y: 100), control: CGPoint(x: 100, y: 0), end: CGPoint(x: 200, y: 100))
    )
    let arrowBounds = CanvasHitTesting.boundingPixelRect(of: curvedArrow, scaleFactor: scale)
    #expect(abs(arrowBounds.minX - 0) < 1e-3)
    #expect(abs(arrowBounds.maxX - 200) < 1e-3)
    #expect(abs(arrowBounds.minY - 50) < 1e-3) // Exact quadratic Bezier apex at t=0.5 is y=50
    #expect(abs(arrowBounds.maxY - 100) < 1e-3)

    let badge = AnnotationItem(payload: .stepBadge(center: CGPoint(x: 100, y: 100), tail: CGPoint(x: 180, y: 140), number: 1))
    let badgeBounds = CanvasHitTesting.boundingPixelRect(of: badge, scaleFactor: scale)
    let expectedBadgeR = max(14 * scale, 16)
    #expect(abs(badgeBounds.minX - (100 - expectedBadgeR)) < 1e-3)
    #expect(abs(badgeBounds.minY - (100 - expectedBadgeR)) < 1e-3)
    #expect(abs(badgeBounds.maxX - 180) < 1e-3)
    #expect(abs(badgeBounds.maxY - 140) < 1e-3)

    let hl = AnnotationItem(payload: .highlighter(points: [CGPoint(x: 50, y: 50), CGPoint(x: 150, y: 80)], width: 20))
    #expect(CanvasHitTesting.boundingPixelRect(of: hl, scaleFactor: scale) == CGRect(x: 40, y: 40, width: 120, height: 50))

    let text = AnnotationItem(payload: .text(origin: CGPoint(x: 20, y: 30), content: "Hello World", fontSize: 24, capsuleBackground: true))
    let textBounds = CanvasHitTesting.boundingPixelRect(of: text, scaleFactor: scale)
    #expect(textBounds.origin == CGPoint(x: 20, y: 30))
    #expect(textBounds.width > 50)
    #expect(textBounds.height >= 24)

    let spotlight = AnnotationItem(payload: .spotlight(rect: CGRect(x: 50, y: 60, width: 120, height: 90), dimOpacity: 0.5))
    #expect(CanvasHitTesting.boundingPixelRect(of: spotlight, scaleFactor: scale) == CGRect(x: 50, y: 60, width: 120, height: 90))

    let loupe = AnnotationItem(
        payload: .loupe(sourceCenter: CGPoint(x: 100, y: 100), displayCenter: CGPoint(x: 300, y: 100), radius: 60, magnification: 2.0)
    )
    // source circle: x in [70, 130], y in [70, 130]; display circle: x in [240, 360], y in [40, 160]
    #expect(CanvasHitTesting.boundingPixelRect(of: loupe, scaleFactor: scale) == CGRect(x: 70, y: 40, width: 290, height: 120))

    let redaction = AnnotationItem(
        payload: .redaction(rect: CGRect(x: 15, y: 25, width: 85, height: 35), style: .pixelate, source: .manual, severity: nil)
    )
    #expect(CanvasHitTesting.boundingPixelRect(of: redaction, scaleFactor: scale) == CGRect(x: 15, y: 25, width: 85, height: 35))
}

@Test func translateMovesAllNinePayloadsAndGuardsNonFiniteDelta() {
    let delta = CGPoint(x: 25, y: -15)
    let items: [AnnotationItem] = [
        AnnotationItem(payload: .rectangle(rect: CGRect(x: 10, y: 20, width: 100, height: 60), cornerRadius: 6)),
        AnnotationItem(payload: .ellipse(rect: CGRect(x: 30, y: 40, width: 80, height: 80))),
        AnnotationItem(payload: .arrow(start: CGPoint(x: 10, y: 20), control: CGPoint(x: 50, y: 10), end: CGPoint(x: 90, y: 40))),
        AnnotationItem(payload: .stepBadge(center: CGPoint(x: 50, y: 60), tail: CGPoint(x: 80, y: 90), number: 3)),
        AnnotationItem(payload: .highlighter(points: [CGPoint(x: 10, y: 20), CGPoint(x: 60, y: 30)], width: 20)),
        AnnotationItem(payload: .text(origin: CGPoint(x: 20, y: 30), content: "Label", fontSize: 22, capsuleBackground: true)),
        AnnotationItem(payload: .spotlight(rect: CGRect(x: 50, y: 60, width: 120, height: 80), dimOpacity: 0.55)),
        AnnotationItem(payload: .loupe(sourceCenter: CGPoint(x: 100, y: 100), displayCenter: CGPoint(x: 260, y: 120), radius: 70, magnification: 2.0)),
        AnnotationItem(payload: .redaction(rect: CGRect(x: 40, y: 90, width: 180, height: 28), style: .smartFill, source: .auto(ruleID: "r1"), severity: .high))
    ]

    let moved = items.map { CanvasHitTesting.translate($0, by: delta) }

    // IDs and styles are preserved
    for (orig, shifted) in zip(items, moved) {
        #expect(orig.id == shifted.id)
        #expect(orig.style == shifted.style)
    }

    #expect(moved[0].payload == .rectangle(rect: CGRect(x: 35, y: 5, width: 100, height: 60), cornerRadius: 6))
    #expect(moved[1].payload == .ellipse(rect: CGRect(x: 55, y: 25, width: 80, height: 80)))
    #expect(moved[2].payload == .arrow(start: CGPoint(x: 35, y: 5), control: CGPoint(x: 75, y: -5), end: CGPoint(x: 115, y: 25)))
    #expect(moved[3].payload == .stepBadge(center: CGPoint(x: 75, y: 45), tail: CGPoint(x: 105, y: 75), number: 3))
    #expect(moved[4].payload == .highlighter(points: [CGPoint(x: 35, y: 5), CGPoint(x: 85, y: 15)], width: 20))
    #expect(moved[5].payload == .text(origin: CGPoint(x: 45, y: 15), content: "Label", fontSize: 22, capsuleBackground: true))
    #expect(moved[6].payload == .spotlight(rect: CGRect(x: 75, y: 45, width: 120, height: 80), dimOpacity: 0.55))
    #expect(moved[7].payload == .loupe(sourceCenter: CGPoint(x: 125, y: 85), displayCenter: CGPoint(x: 285, y: 105), radius: 70, magnification: 2.0))
    #expect(moved[8].payload == .redaction(rect: CGRect(x: 65, y: 75, width: 180, height: 28), style: .smartFill, source: .auto(ruleID: "r1"), severity: .high))

    // Non-finite deltas must be ignored (item unchanged)
    let badDeltas = [
        CGPoint(x: CGFloat.nan, y: 10),
        CGPoint(x: 10, y: CGFloat.infinity),
        CGPoint(x: -CGFloat.infinity, y: 0)
    ]
    for bad in badDeltas {
        for item in items {
            #expect(CanvasHitTesting.translate(item, by: bad) == item)
        }
    }
}

@Test func hitTestHandleAndApplyHandleDragBehavior() {
    let bounds = CGSize(width: 1000, height: 800)

    // 1. 4-corner resize & non-inversion clamp + bounds clamping
    let rectItem = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 100, y: 100, width: 200, height: 150), cornerRadius: 4)
    )
    var doc = CanvasDocument(baseImageSize: bounds, baseScaleFactor: 2.0, items: [rectItem], selectedItemID: nil)

    // No selection -> no handle hit
    #expect(CanvasHitTesting.hitTestHandle(in: doc, atPixelPoint: CGPoint(x: 100, y: 100), tolerancePx: 12) == nil)

    // Select item -> all 4 corners hit
    doc.selectedItemID = rectItem.id
    let hitTL = CanvasHitTesting.hitTestHandle(in: doc, atPixelPoint: CGPoint(x: 102, y: 98), tolerancePx: 12)
    #expect(hitTL?.0 == rectItem.id && hitTL?.1 == .topLeft)
    let hitTR = CanvasHitTesting.hitTestHandle(in: doc, atPixelPoint: CGPoint(x: 299, y: 101), tolerancePx: 12)
    #expect(hitTR?.0 == rectItem.id && hitTR?.1 == .topRight)
    let hitBL = CanvasHitTesting.hitTestHandle(in: doc, atPixelPoint: CGPoint(x: 100, y: 250), tolerancePx: 12)
    #expect(hitBL?.0 == rectItem.id && hitBL?.1 == .bottomLeft)
    let hitBR = CanvasHitTesting.hitTestHandle(in: doc, atPixelPoint: CGPoint(x: 300, y: 250), tolerancePx: 12)
    #expect(hitBR?.0 == rectItem.id && hitBR?.1 == .bottomRight)

    // Drag topLeft past bottomRight -> clamped to minimumRectDimensionPx without inversion
    let antiInvertTL = CanvasHitTesting.applyHandleDrag(rectItem, handle: .topLeft, to: CGPoint(x: 500, y: 500), imageBounds: bounds)
    if case .rectangle(let r, _) = antiInvertTL.payload {
        #expect(r.width == CanvasHitTesting.minimumRectDimensionPx)
        #expect(r.height == CanvasHitTesting.minimumRectDimensionPx)
        #expect(r.maxX == 300)
        #expect(r.maxY == 250)
    } else {
        Issue.record("Expected rectangle payload")
    }

    // Drag bottomRight past topLeft -> clamped to minimumRectDimensionPx anchored at topLeft
    let antiInvertBR = CanvasHitTesting.applyHandleDrag(rectItem, handle: .bottomRight, to: CGPoint(x: 10, y: 10), imageBounds: bounds)
    if case .rectangle(let r, _) = antiInvertBR.payload {
        #expect(r.width == CanvasHitTesting.minimumRectDimensionPx)
        #expect(r.height == CanvasHitTesting.minimumRectDimensionPx)
        #expect(r.minX == 100)
        #expect(r.minY == 100)
    } else {
        Issue.record("Expected rectangle payload")
    }

    // Drag topRight outside imageBounds -> clamped to imageBounds
    let clampedTR = CanvasHitTesting.applyHandleDrag(rectItem, handle: .topRight, to: CGPoint(x: 1500, y: -50), imageBounds: bounds)
    if case .rectangle(let r, _) = clampedTR.payload {
        #expect(r.minX == 100)
        #expect(r.maxX == bounds.width)
        #expect(r.minY == 0)
        #expect(r.maxY == 250)
    } else {
        Issue.record("Expected rectangle payload")
    }

    // Drag bottomLeft normally
    let resizedBL = CanvasHitTesting.applyHandleDrag(rectItem, handle: .bottomLeft, to: CGPoint(x: 50, y: 400), imageBounds: bounds)
    if case .rectangle(let r, _) = resizedBL.payload {
        #expect(r == CGRect(x: 50, y: 100, width: 250, height: 300))
    } else {
        Issue.record("Expected rectangle payload")
    }

    // 2. Straight arrow midpoint drag converts into curved Bezier; start/end drag updates endpoints
    let straightArrow = AnnotationItem(
        payload: .arrow(start: CGPoint(x: 100, y: 200), control: nil, end: CGPoint(x: 300, y: 200))
    )
    let arrowHandles = CanvasHitTesting.handles(for: straightArrow, scaleFactor: 2.0)
    let midpointHandle = arrowHandles.first { $0.0 == .arrowControl }
    #expect(midpointHandle?.1 == CGPoint(x: 200, y: 200))

    let bentArrow = CanvasHitTesting.applyHandleDrag(
        straightArrow,
        handle: .arrowControl,
        to: CGPoint(x: 200, y: 120),
        imageBounds: bounds
    )
    #expect(bentArrow.payload == .arrow(start: CGPoint(x: 100, y: 200), control: CGPoint(x: 200, y: 120), end: CGPoint(x: 300, y: 200)))

    let movedStart = CanvasHitTesting.applyHandleDrag(
        bentArrow,
        handle: .arrowStart,
        to: CGPoint(x: -20, y: 220),
        imageBounds: bounds
    )
    #expect(movedStart.payload == .arrow(start: CGPoint(x: 0, y: 220), control: CGPoint(x: 200, y: 120), end: CGPoint(x: 300, y: 200)))

    let movedEnd = CanvasHitTesting.applyHandleDrag(
        bentArrow,
        handle: .arrowEnd,
        to: CGPoint(x: 1200, y: 250),
        imageBounds: bounds
    )
    #expect(movedEnd.payload == .arrow(start: CGPoint(x: 100, y: 200), control: CGPoint(x: 200, y: 120), end: CGPoint(x: 1000, y: 250)))

    // 3. Loupe source drag & radius clamping (24...400 px)
    let loupe = AnnotationItem(
        payload: .loupe(
            sourceCenter: CGPoint(x: 200, y: 200),
            displayCenter: CGPoint(x: 500, y: 300),
            radius: 80,
            magnification: 2.0
        )
    )
    let loupeHandles = CanvasHitTesting.handles(for: loupe, scaleFactor: 2.0)
    #expect(loupeHandles.first(where: { $0.0 == .loupeSource })?.1 == CGPoint(x: 200, y: 200))
    #expect(loupeHandles.first(where: { $0.0 == .loupeRadius })?.1 == CGPoint(x: 580, y: 300))

    let movedSource = CanvasHitTesting.applyHandleDrag(loupe, handle: .loupeSource, to: CGPoint(x: 250, y: 260), imageBounds: bounds)
    #expect(movedSource.payload == .loupe(sourceCenter: CGPoint(x: 250, y: 260), displayCenter: CGPoint(x: 500, y: 300), radius: 80, magnification: 2.0))

    let tinyRadius = CanvasHitTesting.applyHandleDrag(loupe, handle: .loupeRadius, to: CGPoint(x: 505, y: 300), imageBounds: bounds)
    if case .loupe(_, _, let r, _) = tinyRadius.payload {
        #expect(r == CanvasHitTesting.minLoupeRadiusPx)
    } else {
        Issue.record("Expected loupe payload")
    }

    let hugeRadius = CanvasHitTesting.applyHandleDrag(loupe, handle: .loupeRadius, to: CGPoint(x: 1500, y: 300), imageBounds: bounds)
    if case .loupe(_, _, let r, _) = hugeRadius.payload {
        #expect(r == CanvasHitTesting.maxLoupeRadiusPx)
    } else {
        Issue.record("Expected loupe payload")
    }

    // 4. StepBadge tail drag (including starting from tail == nil)
    let taillessBadge = AnnotationItem(
        payload: .stepBadge(center: CGPoint(x: 300, y: 300), tail: nil, number: 2)
    )
    let badgeHandles = CanvasHitTesting.handles(for: taillessBadge, scaleFactor: 2.0)
    #expect(badgeHandles.count == 1)
    #expect(badgeHandles[0].0 == .badgeTail)

    let tailedBadge = CanvasHitTesting.applyHandleDrag(taillessBadge, handle: .badgeTail, to: CGPoint(x: 420, y: 380), imageBounds: bounds)
    #expect(tailedBadge.payload == .stepBadge(center: CGPoint(x: 300, y: 300), tail: CGPoint(x: 420, y: 380), number: 2))

    // 5. Non-finite drag point guard
    #expect(CanvasHitTesting.applyHandleDrag(rectItem, handle: .bottomRight, to: CGPoint(x: CGFloat.nan, y: 300), imageBounds: bounds) == rectItem)
    #expect(CanvasHitTesting.applyHandleDrag(loupe, handle: .loupeRadius, to: CGPoint(x: CGFloat.infinity, y: 300), imageBounds: bounds) == loupe)

    // 6. Nearest handle wins when multiple handles are within tolerance, and selected lower item wins
    let tinyRect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 100, y: 100, width: 12, height: 12), cornerRadius: 0)
    )
    let coverRect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 80, y: 80, width: 60, height: 60), cornerRadius: 0)
    )
    let overlapDoc = CanvasDocument(
        baseImageSize: bounds,
        baseScaleFactor: 2.0,
        items: [tinyRect, coverRect],
        selectedItemID: tinyRect.id
    )
    let nearestHit = CanvasHitTesting.hitTestHandle(in: overlapDoc, atPixelPoint: CGPoint(x: 111, y: 101), tolerancePx: 20)
    #expect(nearestHit?.0 == tinyRect.id && nearestHit?.1 == .topRight)

    // 7. Corner resize works across ellipse, spotlight, and redaction payloads
    let ellipseItem = AnnotationItem(payload: .ellipse(rect: CGRect(x: 100, y: 100, width: 100, height: 100)))
    let resizedEllipse = CanvasHitTesting.applyHandleDrag(ellipseItem, handle: .bottomRight, to: CGPoint(x: 260, y: 240), imageBounds: bounds)
    #expect(resizedEllipse.payload == .ellipse(rect: CGRect(x: 100, y: 100, width: 160, height: 140)))

    let spotlightItem = AnnotationItem(payload: .spotlight(rect: CGRect(x: 100, y: 100, width: 100, height: 100), dimOpacity: 0.6))
    let resizedSpotlight = CanvasHitTesting.applyHandleDrag(spotlightItem, handle: .topLeft, to: CGPoint(x: 80, y: 70), imageBounds: bounds)
    #expect(resizedSpotlight.payload == .spotlight(rect: CGRect(x: 80, y: 70, width: 120, height: 130), dimOpacity: 0.6))

    let redactionItem = AnnotationItem(
        payload: .redaction(rect: CGRect(x: 100, y: 100, width: 100, height: 40), style: .blur, source: .manual, severity: nil)
    )
    let resizedRedaction = CanvasHitTesting.applyHandleDrag(redactionItem, handle: .topRight, to: CGPoint(x: 250, y: 90), imageBounds: bounds)
    #expect(resizedRedaction.payload == .redaction(rect: CGRect(x: 100, y: 90, width: 150, height: 50), style: .blur, source: .manual, severity: nil))
}
