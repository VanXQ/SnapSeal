import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

@Test func redactionCandidateConstructionStandardizesRectAndComparesEquatably() {
    let id = UUID()
    let rawRect = CGRect(x: 120, y: 80, width: -100, height: -24)
    let candidate = RedactionCandidate(
        id: id,
        ruleID: "aws-access-key",
        label: "AWS Access Key",
        matchedText: "\("AKIA")IOSFODNN7EXAMPLE",
        pixelRect: rawRect,
        severity: .high
    )

    #expect(candidate.id == id)
    #expect(candidate.ruleID == "aws-access-key")
    #expect(candidate.label == "AWS Access Key")
    #expect(candidate.matchedText == "\("AKIA")IOSFODNN7EXAMPLE")
    #expect(candidate.pixelRect == CGRect(x: 20, y: 56, width: 100, height: 24))
    #expect(candidate.severity == .high)

    let equalCandidate = RedactionCandidate(
        id: id,
        ruleID: "aws-access-key",
        label: "AWS Access Key",
        matchedText: "\("AKIA")IOSFODNN7EXAMPLE",
        pixelRect: CGRect(x: 20, y: 56, width: 100, height: 24),
        severity: .high
    )
    let differentSeverity = RedactionCandidate(
        id: id,
        ruleID: "aws-access-key",
        label: "AWS Access Key",
        matchedText: "\("AKIA")IOSFODNN7EXAMPLE",
        pixelRect: CGRect(x: 20, y: 56, width: 100, height: 24),
        severity: .medium
    )

    #expect(candidate == equalCandidate)
    #expect(candidate != differentSeverity)
}

@Test func redactionStyleAndSeverityCodableJSONRoundTrip() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    for style in RedactionStyle.allCases {
        let data = try encoder.encode(style)
        let jsonString = try #require(String(data: data, encoding: .utf8))
        #expect(jsonString == "\"\(style.rawValue)\"")
        let decoded = try decoder.decode(RedactionStyle.self, from: data)
        #expect(decoded == style)
    }

    let severities: [RedactionSeverity] = [.high, .medium, .user]
    for severity in severities {
        let data = try encoder.encode(severity)
        let jsonString = try #require(String(data: data, encoding: .utf8))
        #expect(jsonString == "\"\(severity.rawValue)\"")
        let decoded = try decoder.decode(RedactionSeverity.self, from: data)
        #expect(decoded == severity)
    }
}

@Test func coverageRatioComputesExact2DUnionAndIgnoresNonRedactions() {
    let candidate = RedactionCandidate(
        ruleID: "api-key",
        label: "API Key",
        matchedText: "sk-1234567890",
        pixelRect: CGRect(x: 0, y: 0, width: 100, height: 20),
        severity: .high
    )

    // No redactions -> 0
    var doc = CanvasDocument(
        baseImageSize: CGSize(width: 800, height: 600),
        baseScaleFactor: 2.0,
        redactionCandidates: [candidate]
    )
    #expect(doc.coverageRatio(of: candidate) == 0)
    #expect(!doc.isCandidateCovered(candidate))

    // Non-redaction rectangle covering 100% -> still 0
    doc.items = [
        AnnotationItem(
            payload: .rectangle(rect: CGRect(x: 0, y: 0, width: 100, height: 20), cornerRadius: 0),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .highlighter(points: [CGPoint(x: 0, y: 10), CGPoint(x: 100, y: 10)], width: 20),
            style: .defaultHighlighter
        )
    ]
    #expect(doc.coverageRatio(of: candidate) == 0)
    #expect(!doc.isCandidateCovered(candidate))

    // Single redaction covering 50% -> 0.5 (not covered at default 0.60 threshold)
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 0, y: 0, width: 50, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(abs(doc.coverageRatio(of: candidate) - 0.5) < 1e-9)
    #expect(!doc.isCandidateCovered(candidate))

    // Two disjoint redactions covering 35% + 35% -> 0.7 (covered)
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 0, y: 0, width: 35, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 65, y: 0, width: 35, height: 20),
                style: .pixelate,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(abs(doc.coverageRatio(of: candidate) - 0.7) < 1e-9)
    #expect(doc.isCandidateCovered(candidate))

    // Two overlapping redactions covering [0..50] and [10..60] -> exact 0.6 (NOT 1.0)
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 0, y: 0, width: 50, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 10, y: 0, width: 50, height: 20),
                style: .blur,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(abs(doc.coverageRatio(of: candidate) - 0.6) < 1e-9)
    #expect(doc.isCandidateCovered(candidate))

    // 2D cross overlap: horizontal [0..100]x[5..15] (50%) + vertical [25..75]x[0..20] (50%)
    // Overlap is [25..75]x[5..15] (25%) -> exact union is 75% (NOT 100%)
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 0, y: 5, width: 100, height: 10),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 25, y: 0, width: 50, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(abs(doc.coverageRatio(of: candidate) - 0.75) < 1e-9)

    // Oversized redaction extending past candidate bounds -> clamped to 1.0
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: -50, y: -50, width: 300, height: 200),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(doc.coverageRatio(of: candidate) == 1.0)

    // Degenerate zero-area and non-finite candidate rects -> 0
    let zeroWidthCandidate = RedactionCandidate(
        ruleID: "empty",
        label: "Empty",
        matchedText: "",
        pixelRect: CGRect(x: 10, y: 10, width: 0, height: 20),
        severity: .high
    )
    let nanCandidate = RedactionCandidate(
        ruleID: "nan",
        label: "NaN",
        matchedText: "",
        pixelRect: CGRect(x: CGFloat.nan, y: 10, width: 50, height: 20),
        severity: .high
    )
    #expect(doc.coverageRatio(of: zeroWidthCandidate) == 0)
    #expect(doc.coverageRatio(of: nanCandidate) == 0)
    #expect(!doc.isCandidateCovered(zeroWidthCandidate))

    // Non-finite and empty redaction items in document are safely ignored
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: CGFloat.nan, y: 0, width: 100, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 0, y: 0, width: 0, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(doc.coverageRatio(of: candidate) == 0)
}

@Test func uncoveredCandidatesAndUncoveredHighRiskCandidatesFilterByCoverageAndSeverity() {
    let highUncovered = RedactionCandidate(
        ruleID: "aws-secret",
        label: "AWS Secret",
        matchedText: "secret-1",
        pixelRect: CGRect(x: 10, y: 10, width: 100, height: 20),
        severity: .high
    )
    let highCovered = RedactionCandidate(
        ruleID: "github-pat",
        label: "GitHub Token",
        matchedText: "ghp_123456",
        pixelRect: CGRect(x: 10, y: 50, width: 100, height: 20),
        severity: .high
    )
    let mediumUncovered = RedactionCandidate(
        ruleID: "email",
        label: "Email",
        matchedText: "alice@example.com",
        pixelRect: CGRect(x: 10, y: 90, width: 100, height: 20),
        severity: .medium
    )
    let userUncovered = RedactionCandidate(
        ruleID: "user-keyword",
        label: "Custom Keyword",
        matchedText: "ProjectOmega",
        pixelRect: CGRect(x: 10, y: 130, width: 100, height: 20),
        severity: .user
    )

    let doc = CanvasDocument(
        baseImageSize: CGSize(width: 800, height: 600),
        baseScaleFactor: 2.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: CGRect(x: 10, y: 50, width: 80, height: 20),
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                )
            )
        ],
        redactionCandidates: [highUncovered, highCovered, mediumUncovered, userUncovered]
    )

    #expect(doc.uncoveredCandidates() == [highUncovered, mediumUncovered, userUncovered])
    #expect(doc.uncoveredHighRiskCandidates() == [highUncovered])
}

@Test func applyRedactionCandidatesCreatesAutoVectorItemsIsIdempotentAndReactsToDeletion() {
    let c1 = RedactionCandidate(
        ruleID: "aws-access-key",
        label: "AWS Key",
        matchedText: "AKIA1234567890",
        pixelRect: CGRect(x: 20, y: 20, width: 140, height: 24),
        severity: .high
    )
    let c2 = RedactionCandidate(
        ruleID: "email",
        label: "Email",
        matchedText: "user@example.com",
        pixelRect: CGRect(x: 20, y: 80, width: 160, height: 24),
        severity: .medium
    )
    let existingRect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 300, y: 300, width: 80, height: 50), cornerRadius: 4),
        style: .defaultAnnotation
    )

    var doc = CanvasDocument(
        baseImageSize: CGSize(width: 800, height: 600),
        baseScaleFactor: 2.0,
        items: [existingRect],
        selectedItemID: existingRect.id,
        redactionCandidates: [c1, c2]
    )

    let addedFirst = doc.applyRedactionCandidates(style: .pixelate)
    #expect(addedFirst == 2)
    #expect(doc.items.count == 3)
    #expect(doc.selectedItemID == nil)
    #expect(doc.uncoveredCandidates().isEmpty)
    #expect(doc.uncoveredHighRiskCandidates().isEmpty)

    if case .redaction(let rect, let style, let source, let severity) = doc.items[1].payload {
        #expect(rect == c1.pixelRect)
        #expect(style == .pixelate)
        #expect(source == .auto(ruleID: "aws-access-key"))
        #expect(severity == .high)
    } else {
        Issue.record("Expected auto redaction item at index 1")
    }

    if case .redaction(let rect, let style, let source, let severity) = doc.items[2].payload {
        #expect(rect == c2.pixelRect)
        #expect(style == .pixelate)
        #expect(source == .auto(ruleID: "email"))
        #expect(severity == .medium)
    } else {
        Issue.record("Expected auto redaction item at index 2")
    }

    // Re-selecting an existing item and calling applyRedactionCandidates again appends 0 and preserves selection
    doc.selectedItemID = existingRect.id
    let addedSecond = doc.applyRedactionCandidates(style: .blur)
    #expect(addedSecond == 0)
    #expect(doc.items.count == 3)
    #expect(doc.selectedItemID == existingRect.id)

    // Deleting the first auto-redacted item makes c1 uncovered again while c2 stays covered
    let firstAutoID = doc.items[1].id
    doc.removeItem(id: firstAutoID)
    #expect(doc.uncoveredCandidates() == [c1])
    #expect(doc.uncoveredHighRiskCandidates() == [c1])
}

@Test func undoStackUpdateRedactionCandidatesSyncsAcrossUndoRedoAndCommit() {
    let base = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    var stack = CanvasUndoStack(initial: base)

    var doc1 = base
    doc1.items.append(
        AnnotationItem(payload: .rectangle(rect: CGRect(x: 10, y: 10, width: 60, height: 40), cornerRadius: 4))
    )
    stack.commit(doc1)

    var doc2 = doc1
    doc2.items.append(
        AnnotationItem(payload: .ellipse(rect: CGRect(x: 100, y: 100, width: 50, height: 50)))
    )
    stack.commit(doc2)

    // Undo once so undoHistory = [base], current = doc1, redoHistory = [doc2]
    _ = stack.undo()
    #expect(stack.canUndo)
    #expect(stack.canRedo)
    #expect(stack.undoCount == 1)
    #expect(stack.redoCount == 1)

    let scanned = [
        RedactionCandidate(
            ruleID: "openai-key",
            label: "OpenAI Key",
            matchedText: "sk-proj-abcdef",
            pixelRect: CGRect(x: 40, y: 40, width: 120, height: 22),
            severity: .high
        )
    ]

    // Background scan completes: syncs candidates without altering undo/redo counts
    stack.updateRedactionCandidates(scanned)
    #expect(stack.current.redactionCandidates == scanned)
    #expect(stack.canUndo)
    #expect(stack.canRedo)
    #expect(stack.undoCount == 1)
    #expect(stack.redoCount == 1)

    // Undo to base retains scanned candidates
    let undone = stack.undo()
    #expect(undone?.items.isEmpty == true)
    #expect(undone?.redactionCandidates == scanned)
    #expect(stack.current.redactionCandidates == scanned)

    // Redo back through doc1 and doc2 retains scanned candidates
    let redone1 = stack.redo()
    #expect(redone1?.items.count == 1)
    #expect(redone1?.redactionCandidates == scanned)

    let redone2 = stack.redo()
    #expect(redone2?.items.count == 2)
    #expect(redone2?.redactionCandidates == scanned)

    // Subsequent commit preserves scanned candidates on current and history
    var doc3 = stack.current
    doc3.applyRedactionCandidates(style: .smartFill)
    stack.commit(doc3)
    #expect(stack.current.redactionCandidates == scanned)
    #expect(stack.current.uncoveredCandidates().isEmpty)

    _ = stack.undo()
    #expect(stack.current.redactionCandidates == scanned)
    #expect(stack.current.uncoveredCandidates() == scanned)
}

@Test func coverageRatioAndThresholdHandleFloatingPointPrecisionAndEdgeRects() {
    // Fractional 60% boundary case 1: CGRect(x: 0, y: 13.3, width: 100, height: 19) with width 60
    let fracCandidate1 = RedactionCandidate(
        ruleID: "token-1",
        label: "Token 1",
        matchedText: "tok_1",
        pixelRect: CGRect(x: 0, y: 13.3, width: 100, height: 19),
        severity: .high
    )
    var doc = CanvasDocument(
        baseImageSize: CGSize(width: 1200, height: 800),
        baseScaleFactor: 2.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: CGRect(x: 0, y: 13.3, width: 60, height: 19),
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                )
            )
        ],
        redactionCandidates: [fracCandidate1]
    )
    #expect(abs(doc.coverageRatio(of: fracCandidate1) - 0.6) < 1e-9)
    #expect(doc.isCandidateCovered(fracCandidate1))

    // Fractional 60% boundary case 2: CGRect(x: 512.7, y: 13.3, width: 29, height: 19) with width 29 * 0.6
    let fracCandidate2 = RedactionCandidate(
        ruleID: "token-2",
        label: "Token 2",
        matchedText: "tok_2",
        pixelRect: CGRect(x: 512.7, y: 13.3, width: 29, height: 19),
        severity: .high
    )
    doc.redactionCandidates = [fracCandidate2]
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 512.7, y: 13.3, width: 29 * 0.6, height: 19),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(abs(doc.coverageRatio(of: fracCandidate2) - 0.6) < 1e-9)
    #expect(doc.isCandidateCovered(fracCandidate2))

    // Threshold edge guards: non-finite thresholds return false, zero coverage stays uncovered for tiny positive threshold
    #expect(!doc.isCandidateCovered(fracCandidate2, threshold: .nan))
    #expect(!doc.isCandidateCovered(fracCandidate2, threshold: .infinity))
    #expect(!doc.isCandidateCovered(fracCandidate2, threshold: -.infinity))
    doc.items = []
    #expect(!doc.isCandidateCovered(fracCandidate2, threshold: 1e-12))
    #expect(doc.isCandidateCovered(fracCandidate2, threshold: 0))

    // applyRedactionCandidates(threshold: 1.0) idempotency on fractional CGRect(x: 0.1, y: 13.3, width: 10, height: 19)
    let fracFullCandidate = RedactionCandidate(
        ruleID: "token-full",
        label: "Token Full",
        matchedText: "tok_full",
        pixelRect: CGRect(x: 0.1, y: 13.3, width: 10, height: 19),
        severity: .high
    )
    doc.redactionCandidates = [fracFullCandidate]
    doc.items = []
    let firstApplied = doc.applyRedactionCandidates(style: .smartFill, threshold: 1.0)
    #expect(firstApplied == 1)
    #expect(doc.coverageRatio(of: fracFullCandidate) == 1.0)
    #expect(doc.isCandidateCovered(fracFullCandidate, threshold: 1.0))
    let secondApplied = doc.applyRedactionCandidates(style: .smartFill, threshold: 1.0)
    #expect(secondApplied == 0)
    #expect(doc.items.count == 1)

    // Negative-width/height .redaction rects inside doc.items standardize cleanly
    let stdCandidate = RedactionCandidate(
        ruleID: "neg-rect-test",
        label: "Neg Rect",
        matchedText: "secret",
        pixelRect: CGRect(x: 10, y: 20, width: 100, height: 20),
        severity: .medium
    )
    doc.redactionCandidates = [stdCandidate]
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 90, y: 40, width: -80, height: -20),
                style: .blur,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(abs(doc.coverageRatio(of: stdCandidate) - 0.8) < 1e-9)
    #expect(doc.isCandidateCovered(stdCandidate))

    // CGRect.infinite, CGRect.null, and overflowed maxX/maxY rects are rejected safely
    let overflowRect = CGRect(
        x: CGFloat.greatestFiniteMagnitude,
        y: 0,
        width: CGFloat.greatestFiniteMagnitude,
        height: 20
    )
    let infiniteCandidate = RedactionCandidate(
        ruleID: "inf",
        label: "Inf",
        matchedText: "",
        pixelRect: .infinite,
        severity: .high
    )
    let nullCandidate = RedactionCandidate(
        ruleID: "null",
        label: "Null",
        matchedText: "",
        pixelRect: .null,
        severity: .high
    )
    let overflowCandidate = RedactionCandidate(
        ruleID: "overflow",
        label: "Overflow",
        matchedText: "",
        pixelRect: overflowRect,
        severity: .high
    )

    doc.items = [
        AnnotationItem(payload: .redaction(rect: .infinite, style: .smartFill, source: .manual, severity: nil)),
        AnnotationItem(payload: .redaction(rect: .null, style: .smartFill, source: .manual, severity: nil)),
        AnnotationItem(payload: .redaction(rect: overflowRect, style: .smartFill, source: .manual, severity: nil))
    ]
    #expect(doc.coverageRatio(of: stdCandidate) == 0)
    #expect(doc.coverageRatio(of: infiniteCandidate) == 0)
    #expect(doc.coverageRatio(of: nullCandidate) == 0)
    #expect(doc.coverageRatio(of: overflowCandidate) == 0)

    doc.redactionCandidates = [infiniteCandidate, nullCandidate, overflowCandidate]
    #expect(doc.applyRedactionCandidates(style: .smartFill) == 0)
}

@Test func independentHorizontallyOffsetHighRiskCandidatesAreGuardedIndividually() {
    let docID = UUID()
    let leftSecret = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret",
        matchedText: "secret_token_a",
        pixelRect: CGRect(x: 0, y: 100, width: 100, height: 24),
        severity: .high
    )
    let rightSecret = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret",
        matchedText: "secret_token_a_longer",
        pixelRect: CGRect(x: 60, y: 100, width: 100, height: 24),
        severity: .high
    )

    var doc = CanvasDocument(
        id: docID,
        baseImageSize: CGSize(width: 400, height: 300),
        baseScaleFactor: 2.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: leftSecret.pixelRect,
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                )
            )
        ],
        redactionCandidates: [leftSecret, rightSecret],
        redactionScanState: .succeeded(documentID: docID, generation: 1)
    )

    // Left box is 100% covered, right box is only 40% covered (< 60%): export MUST remain blocked.
    #expect(doc.coverageRatio(of: leftSecret) >= 0.999)
    #expect(abs(doc.coverageRatio(of: rightSecret) - 0.4) < 1e-6)
    #expect(doc.evaluateRedactionExportGuard(guardEnabled: true) == .block(.uncoveredHighRisk(count: 1)))

    // Covering the second box as well allows export cleanly.
    doc.items.append(
        AnnotationItem(
            payload: .redaction(
                rect: rightSecret.pixelRect,
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    )
    #expect(doc.evaluateRedactionExportGuard(guardEnabled: true) == .allow)
}

@Test func legacyCanvasDocumentJSONWithoutScanStateDecodesFailClosedAsUnverified() throws {
    let candidate = RedactionCandidate(
        ruleID: "github-token",
        label: "GitHub Token",
        matchedText: "\("ghp_")LegacyArchiveToken123456",
        pixelRect: CGRect(x: 20, y: 30, width: 180, height: 24),
        severity: .high
    )
    let modernDoc = CanvasDocument(
        baseImageSize: CGSize(width: 600, height: 400),
        baseScaleFactor: 2.0,
        redactionCandidates: [candidate]
    )

    // Strip `redactionScanState` to simulate a legacy archive persisted before PR #2.
    let encoded = try JSONEncoder().encode(modernDoc)
    var jsonObject = try #require(
        try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    )
    jsonObject.removeValue(forKey: "redactionScanState")
    let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)

    let decoded = try JSONDecoder().decode(CanvasDocument.self, from: legacyData)
    #expect(decoded.id == modernDoc.id)
    #expect(decoded.redactionCandidates == [candidate])
    #expect(decoded.redactionScanState == .unverified)
    #expect(decoded.evaluateRedactionExportGuard(guardEnabled: true) == .block(.scanUnverified))
}

@Test func mergedCandidateWithOffsetMemberRectsRequiresEveryOriginalMemberToMeetCoverageThreshold() throws {
    let memberA = CGRect(x: 100, y: 1580, width: 100, height: 20) // [100, 200)
    let memberB = CGRect(x: 145, y: 1580, width: 100, height: 20) // [145, 245)
    let merged = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Secret",
        matchedText: "merged_offset_secret",
        pixelRect: memberA.union(memberB), // [100, 245), width 145
        severity: .high,
        memberRects: [memberA, memberB]
    )

    // Codable round-trip preserves `memberRects`, while legacy JSON without `memberRects` falls back cleanly.
    let encoded = try JSONEncoder().encode(merged)
    let decoded = try JSONDecoder().decode(RedactionCandidate.self, from: encoded)
    #expect(decoded == merged)
    #expect(decoded.requiredCoverageRects == [memberA, memberB])

    var rawDict = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    rawDict.removeValue(forKey: "memberRects")
    let legacyData = try JSONSerialization.data(withJSONObject: rawDict)
    let legacyDecoded = try JSONDecoder().decode(RedactionCandidate.self, from: legacyData)
    #expect(legacyDecoded.memberRects.isEmpty)
    #expect(legacyDecoded.requiredCoverageRects == [merged.pixelRect])

    // Masking ONLY memberA `[100, 200)` covers union `[100, 245)` at 100/145 = 68.97% (>= 60%),
    // yet covers memberB `[145, 245)` at only 55/100 = 55% (< 60%) -> guard MUST strictly block.
    let docID = UUID()
    var doc = CanvasDocument(
        id: docID,
        baseImageSize: CGSize(width: 600, height: 2000),
        baseScaleFactor: 2.0,
        items: [
            AnnotationItem(
                payload: .redaction(
                    rect: memberA,
                    style: .smartFill,
                    source: .manual,
                    severity: nil
                )
            )
        ],
        redactionCandidates: [merged],
        redactionScanState: .succeeded(documentID: docID, generation: 1)
    )
    #expect(doc.coverageRatio(ofRect: merged.pixelRect) >= 0.68)
    #expect(abs(doc.coverageRatio(of: merged) - 0.55) < 1e-6)
    #expect(doc.isCandidateCovered(merged) == false)
    #expect(doc.evaluateRedactionExportGuard(guardEnabled: true) == .block(.uncoveredHighRisk(count: 1)))

    // Expanding mask to `[100, 206)` brings memberB to 61/100 = 61% (>= 60%) -> guard allows.
    doc.items = [
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 100, y: 1580, width: 106, height: 20),
                style: .smartFill,
                source: .manual,
                severity: nil
            )
        )
    ]
    #expect(doc.isCandidateCovered(merged) == true)
    #expect(doc.evaluateRedactionExportGuard(guardEnabled: true) == .allow)

    // One-click applyRedactionCandidates still masks the full union box, achieving 100% on both members.
    doc.items = []
    #expect(doc.applyRedactionCandidates(style: .smartFill) == 1)
    #expect(doc.coverageRatio(ofRect: memberA) >= 0.999)
    #expect(doc.coverageRatio(ofRect: memberB) >= 0.999)
    #expect(doc.evaluateRedactionExportGuard(guardEnabled: true) == .allow)
}
