import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

@Test func allNineAnnotationPayloadsConstructAndCompareEquatably() {
    let style = AnnotationStyle(strokeColor: .accentRed, lineWidth: 4, filled: false)
    let items: [AnnotationItem] = [
        AnnotationItem(
            payload: .rectangle(rect: CGRect(x: 10, y: 20, width: 100, height: 60), cornerRadius: 6),
            style: style
        ),
        AnnotationItem(
            payload: .ellipse(rect: CGRect(x: 30, y: 40, width: 80, height: 80)),
            style: style
        ),
        AnnotationItem(
            payload: .arrow(start: CGPoint(x: 10, y: 10), control: CGPoint(x: 60, y: 0), end: CGPoint(x: 120, y: 40)),
            style: style
        ),
        AnnotationItem(
            payload: .stepBadge(center: CGPoint(x: 50, y: 50), tail: CGPoint(x: 80, y: 80), number: 1),
            style: style
        ),
        AnnotationItem(
            payload: .highlighter(points: [CGPoint(x: 0, y: 10), CGPoint(x: 100, y: 10)], width: 24),
            style: .defaultHighlighter
        ),
        AnnotationItem(
            payload: .text(origin: CGPoint(x: 20, y: 30), content: "Hello", fontSize: 28, capsuleBackground: true),
            style: style
        ),
        AnnotationItem(
            payload: .spotlight(rect: CGRect(x: 50, y: 50, width: 200, height: 120), dimOpacity: 0.55),
            style: style
        ),
        AnnotationItem(
            payload: .loupe(
                sourceCenter: CGPoint(x: 100, y: 100),
                displayCenter: CGPoint(x: 260, y: 100),
                radius: 70,
                magnification: 2.0
            ),
            style: style
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 40, y: 90, width: 180, height: 28),
                style: .smartFill,
                source: .manual,
                severity: nil
            ),
            style: style
        )
    ]

    let autoRedaction = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 10, y: 120, width: 140, height: 24),
            style: .pixelate,
            source: .auto(ruleID: "aws-secret"),
            severity: .high
        ),
        style: style
    )
    let blurRedaction = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 10, y: 150, width: 140, height: 24),
            style: .blur,
            source: .auto(ruleID: "email"),
            severity: .medium
        ),
        style: style
    )

    #expect(RedactionStyle.allCases == [.smartFill, .pixelate, .blur])
    #expect(RedactionSeverity.user.rawValue == "user")
    #expect(autoRedaction != blurRedaction)

    var doc = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0, items: items)
    let snapshot = doc
    #expect(doc.items.count == 9)
    #expect(doc == snapshot)

    doc.selectedItemID = items[2].id
    #expect(doc.selectedItemID == items[2].id)
    #expect(doc != snapshot)
}

@Test func stepBadgesAutoIncrementAndRenumberSequentiallyWhilePreservingNonBadges() {
    var doc = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    #expect(doc.nextStepBadgeNumber() == 1)
    #expect(doc.stepBadgeNumbers().isEmpty)

    let rect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 5, y: 5, width: 40, height: 30), cornerRadius: 4),
        style: .defaultAnnotation
    )
    let text = AnnotationItem(
        payload: .text(origin: CGPoint(x: 120, y: 40), content: "Note", fontSize: 18, capsuleBackground: false),
        style: AnnotationStyle(strokeColor: .accentBlue, lineWidth: 2, filled: false)
    )

    doc.items.append(rect)
    let b1 = doc.appendStepBadge(center: CGPoint(x: 10, y: 10), tail: CGPoint(x: 20, y: 20), style: .defaultAnnotation)
    doc.items.append(text)
    let b2 = doc.appendStepBadge(center: CGPoint(x: 50, y: 50), tail: nil, style: .defaultAnnotation)
    let b3 = doc.appendStepBadge(center: CGPoint(x: 90, y: 90), tail: CGPoint(x: 110, y: 120), style: .defaultAnnotation)

    #expect(doc.nextStepBadgeNumber() == 4)
    #expect(doc.stepBadgeNumbers() == [1, 2, 3])
    #expect(doc.selectedItemID == b3.id)

    // Delete middle badge -> remaining badges renumber to [1, 2], non-badges untouched
    doc.removeItem(id: b2.id)
    #expect(doc.stepBadgeNumbers() == [1, 2])
    #expect(doc.items.map(\.id) == [rect.id, b1.id, text.id, b3.id])
    #expect(doc.items[0] == rect)
    #expect(doc.items[2] == text)
    #expect(doc.nextStepBadgeNumber() == 3)
    if case .stepBadge(let center, let tail, let number) = doc.items[3].payload {
        #expect(center == CGPoint(x: 90, y: 90))
        #expect(tail == CGPoint(x: 110, y: 120))
        #expect(number == 2)
    } else {
        Issue.record("Expected remaining stepBadge payload at index 3")
    }

    // Delete first badge -> last remaining badge renumbers to [1], non-badges untouched
    doc.removeItem(id: b1.id)
    #expect(doc.stepBadgeNumbers() == [1])
    #expect(doc.items.map(\.id) == [rect.id, text.id, b3.id])
    #expect(doc.items[0] == rect)
    #expect(doc.items[1] == text)
    #expect(doc.nextStepBadgeNumber() == 2)

    // Explicit renumberStepBadges fixes manually out-of-sequence numbers
    doc.items[2].payload = .stepBadge(center: CGPoint(x: 90, y: 90), tail: CGPoint(x: 110, y: 120), number: 99)
    #expect(doc.stepBadgeNumbers() == [99])
    doc.renumberStepBadges()
    #expect(doc.stepBadgeNumbers() == [1])
}

@Test func removingSelectedItemClearsSelectedItemID() {
    var doc = CanvasDocument(baseImageSize: CGSize(width: 400, height: 300), baseScaleFactor: 2.0)
    let rect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 10, y: 10, width: 80, height: 40), cornerRadius: 0),
        style: .defaultAnnotation
    )
    let ellipse = AnnotationItem(
        payload: .ellipse(rect: CGRect(x: 100, y: 50, width: 60, height: 60)),
        style: .defaultAnnotation
    )
    doc.items = [rect, ellipse]
    doc.selectedItemID = rect.id

    // Removing a different item preserves selectedItemID
    doc.removeItem(id: ellipse.id)
    #expect(doc.items == [rect])
    #expect(doc.selectedItemID == rect.id)

    // Removing a non-existent ID preserves selectedItemID
    doc.removeItem(id: UUID())
    #expect(doc.selectedItemID == rect.id)

    // Removing the selected item clears selectedItemID
    doc.removeItem(id: rect.id)
    #expect(doc.items.isEmpty)
    #expect(doc.selectedItemID == nil)
}

@Test func annotationToolShortcutDigitMappingAndEightToggle() {
    #expect(AnnotationTool.fromShortcutDigit(1, currentTool: .rectangle) == .select)
    #expect(AnnotationTool.fromShortcutDigit(2, currentTool: .select) == .rectangle)
    #expect(AnnotationTool.fromShortcutDigit(3, currentTool: .select) == .ellipse)
    #expect(AnnotationTool.fromShortcutDigit(4, currentTool: .select) == .arrow)
    #expect(AnnotationTool.fromShortcutDigit(5, currentTool: .select) == .stepBadge)
    #expect(AnnotationTool.fromShortcutDigit(6, currentTool: .select) == .highlighter)
    #expect(AnnotationTool.fromShortcutDigit(7, currentTool: .select) == .text)
    #expect(AnnotationTool.fromShortcutDigit(9, currentTool: .select) == .redaction)

    // Key 8 enters spotlight from any non-spotlight tool, and toggles spotlight <-> loupe
    #expect(AnnotationTool.fromShortcutDigit(8, currentTool: .select) == .spotlight)
    #expect(AnnotationTool.fromShortcutDigit(8, currentTool: .spotlight) == .loupe)
    #expect(AnnotationTool.fromShortcutDigit(8, currentTool: .loupe) == .spotlight)

    // Out-of-range digits return nil
    #expect(AnnotationTool.fromShortcutDigit(0, currentTool: .select) == nil)
    #expect(AnnotationTool.fromShortcutDigit(10, currentTool: .select) == nil)
    #expect(AnnotationTool.fromShortcutDigit(-1, currentTool: .select) == nil)

    // Raw values match spec
    #expect(AnnotationTool.select.rawValue == 1)
    #expect(AnnotationTool.spotlight.rawValue == 8)
    #expect(AnnotationTool.loupe.rawValue == 18)
    #expect(AnnotationTool.redaction.rawValue == 9)
    #expect(AnnotationTool.allCases.count == 10)
}

@Test func rgbaColorAndAnnotationStyleClampOutOfRangeAndNonFiniteValues() {
    let clamped = RGBAColor(red: -0.5, green: 1.5, blue: 0.25, alpha: 2.0)
    #expect(clamped == RGBAColor(red: 0.0, green: 1.0, blue: 0.25, alpha: 1.0))

    let nonFinite = RGBAColor(red: .nan, green: .infinity, blue: -.infinity, alpha: .nan)
    #expect(nonFinite == RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0))

    let negativeAlpha = RGBAColor(red: 0.5, green: 0.5, blue: 0.5, alpha: -1.0)
    #expect(negativeAlpha.alpha == 0.0)

    var mutableColor = RGBAColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 0.5)
    mutableColor.red = 5.0
    mutableColor.green = .nan
    mutableColor.blue = -3.0
    mutableColor.alpha = .infinity
    #expect(mutableColor == RGBAColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0))

    #expect(RGBAColor.defaultPalette.count == 8)
    #expect(RGBAColor.defaultPalette.first == .accentRed)
    #expect(RGBAColor.defaultPalette.last == .black)
    #expect(RGBAColor.accentRed.cgColor.numberOfComponents == 4)

    let tooThin = AnnotationStyle(strokeColor: .accentGreen, lineWidth: 0.0)
    #expect(tooThin.lineWidth == 1.0)

    let tooThick = AnnotationStyle(strokeColor: .accentGreen, lineWidth: 100.0)
    #expect(tooThick.lineWidth == 24.0)

    let nanWidth = AnnotationStyle(strokeColor: .accentGreen, lineWidth: .nan)
    #expect(nanWidth.lineWidth == 3.0)

    let infWidth = AnnotationStyle(strokeColor: .accentGreen, lineWidth: .infinity)
    #expect(infWidth.lineWidth == 3.0)

    let negInfWidth = AnnotationStyle(strokeColor: .accentGreen, lineWidth: -.infinity)
    #expect(negInfWidth.lineWidth == 3.0)

    var mutableStyle = AnnotationStyle.defaultAnnotation
    mutableStyle.lineWidth = 0.2
    #expect(mutableStyle.lineWidth == 1.0)
    mutableStyle.lineWidth = 99.0
    #expect(mutableStyle.lineWidth == 24.0)
    mutableStyle.lineWidth = .nan
    #expect(mutableStyle.lineWidth == 3.0)

    #expect(AnnotationStyle.defaultAnnotation == AnnotationStyle(strokeColor: .accentRed, lineWidth: 3.0, filled: false))
    #expect(AnnotationStyle.defaultHighlighter == AnnotationStyle(strokeColor: .accentYellow, lineWidth: 16.0, filled: false))
}

@Test func canvasDocumentCodableRoundTripPreservesAllNinePayloadsAndCandidates() throws {
    let accentStyle = AnnotationStyle(strokeColor: .accentBlue, lineWidth: 4.5, filled: false)
    let filledStyle = AnnotationStyle(strokeColor: .accentGreen, lineWidth: 2.0, filled: true)

    let items: [AnnotationItem] = [
        AnnotationItem(
            payload: .rectangle(rect: CGRect(x: 10, y: 20, width: 120, height: 64), cornerRadius: 8),
            style: filledStyle
        ),
        AnnotationItem(
            payload: .ellipse(rect: CGRect(x: 35, y: 45, width: 90, height: 70)),
            style: accentStyle
        ),
        AnnotationItem(
            payload: .arrow(start: CGPoint(x: 12, y: 18), control: nil, end: CGPoint(x: 140, y: 80)),
            style: accentStyle
        ),
        AnnotationItem(
            payload: .arrow(start: CGPoint(x: 20, y: 30), control: CGPoint(x: 75, y: 5), end: CGPoint(x: 160, y: 95)),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .stepBadge(center: CGPoint(x: 50, y: 55), tail: CGPoint(x: 92, y: 88), number: 1),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .stepBadge(center: CGPoint(x: 110, y: 120), tail: nil, number: 2),
            style: accentStyle
        ),
        AnnotationItem(
            payload: .highlighter(
                points: [CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 14), CGPoint(x: 120, y: 12)],
                width: 20
            ),
            style: .defaultHighlighter
        ),
        AnnotationItem(
            payload: .text(origin: CGPoint(x: 24, y: 36), content: "Callout label", fontSize: 22, capsuleBackground: true),
            style: accentStyle
        ),
        AnnotationItem(
            payload: .text(origin: CGPoint(x: 30, y: 80), content: "Plain note", fontSize: 16, capsuleBackground: false),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .spotlight(rect: CGRect(x: 60, y: 60, width: 240, height: 150), dimOpacity: 0.62),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .loupe(
                sourceCenter: CGPoint(x: 120, y: 130),
                displayCenter: CGPoint(x: 310, y: 140),
                radius: 72,
                magnification: 2.5
            ),
            style: accentStyle
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 40, y: 110, width: 180, height: 28),
                style: .smartFill,
                source: .manual,
                severity: nil
            ),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 40, y: 150, width: 200, height: 28),
                style: .pixelate,
                source: .auto(ruleID: "email-address"),
                severity: .medium
            ),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 40, y: 190, width: 220, height: 28),
                style: .blur,
                source: .auto(ruleID: "custom-rule"),
                severity: .high
            ),
            style: .defaultAnnotation
        )
    ]

    let candidates: [RedactionCandidate] = [
        RedactionCandidate(
            ruleID: "email-address",
            label: "Email",
            matchedText: "alice@example.com",
            pixelRect: CGRect(x: 40, y: 150, width: 200, height: 28),
            severity: .medium
        ),
        RedactionCandidate(
            ruleID: "custom-rule",
            label: "Custom",
            matchedText: "redacted-placeholder-value",
            pixelRect: CGRect(x: 40, y: 190, width: 220, height: 28),
            severity: .high
        )
    ]

    let original = CanvasDocument(
        baseImageSize: CGSize(width: 1200, height: 800),
        baseScaleFactor: 2.0,
        items: items,
        selectedItemID: items[4].id,
        redactionCandidates: candidates
    )

    let data = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(CanvasDocument.self, from: data)

    #expect(decoded == original)
    #expect(decoded.items.count == 14)
    #expect(decoded.selectedItemID == items[4].id)
    #expect(decoded.redactionCandidates == candidates)

    // Verify decoding clamps out-of-range style/color/scale values safely.
    let rawColorJSON = Data(#"{"red":2.5,"green":-1.0,"blue":0.5,"alpha":3.0}"#.utf8)
    let decodedColor = try JSONDecoder().decode(RGBAColor.self, from: rawColorJSON)
    #expect(decodedColor == RGBAColor(red: 1.0, green: 0.0, blue: 0.5, alpha: 1.0))

    let rawStyleJSON = Data(#"{"strokeColor":{"red":0.2,"green":0.3,"blue":0.4,"alpha":1.0},"lineWidth":99.0,"filled":true}"#.utf8)
    let decodedStyle = try JSONDecoder().decode(AnnotationStyle.self, from: rawStyleJSON)
    #expect(decodedStyle.lineWidth == 24.0)
    #expect(decodedStyle.filled == true)
}
