import AppKit
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import CanvasModel
@testable import CanvasRender
@testable import PinBoard
@testable import RedactionCore

// MARK: - Test Helpers

private func renderSyntheticTextBacking(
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

private func makeSolidBacking(width: Int = 200, height: Int = 120) -> ImageBackingStore {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )!
    ctx.setFillColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ImageBackingStore(cgImage: ctx.makeImage()!, scaleFactor: 2.0)
}

// MARK: - 1. PinBoardStore preserves redactionCandidates across lifecycle

@Test func pinBoardStorePreservesRedactionCandidatesAcrossLifecycle() throws {
    var store = PinBoardStore()
    let backing = makeSolidBacking(width: 400, height: 240)

    let initialCandidate = RedactionCandidate(
        ruleID: "github-token",
        label: "GitHub Token",
        matchedText: "\("gho_")aBcDeFgH1234567890abcd",
        pixelRect: CGRect(x: 40, y: 30, width: 220, height: 34),
        severity: .high
    )
    let emailCandidate = RedactionCandidate(
        ruleID: "email",
        label: "Email",
        matchedText: "alice@corp.io",
        pixelRect: CGRect(x: 40, y: 90, width: 150, height: 30),
        severity: .medium
    )

    var initialDoc = CanvasDocument(
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor
    )
    initialDoc.redactionCandidates = [initialCandidate]

    let added = store.addPin(
        backingStore: backing,
        document: initialDoc,
        initialOrigin: CGPoint(x: 100, y: 120)
    )
    #expect(added.document.redactionCandidates == [initialCandidate])

    // updateDocument preserves newly scanned candidates and applied redactions.
    var updatedDoc = added.document
    updatedDoc.redactionCandidates = [initialCandidate, emailCandidate]
    let applied = updatedDoc.applyRedactionCandidates(style: .smartFill)
    #expect(applied == 2)

    let maybeUpdated = store.updateDocument(id: added.id, document: updatedDoc)
    let updated = try #require(maybeUpdated)
    #expect(updated.document.redactionCandidates == [initialCandidate, emailCandidate])
    #expect(updated.document.items.count == 2)
    #expect(updated.document.uncoveredCandidates().isEmpty)

    // closePin + reopenLastClosed preserves redactionCandidates and applied redactions.
    let maybeClosed = store.closePin(id: added.id)
    let closed = try #require(maybeClosed)
    #expect(closed.document.redactionCandidates == [initialCandidate, emailCandidate])
    #expect(store.pin(for: added.id) == nil)

    let maybeReopened = store.reopenLastClosed()
    let reopened = try #require(maybeReopened)
    #expect(reopened.id == added.id)
    #expect(reopened.document.redactionCandidates == [initialCandidate, emailCandidate])
    #expect(reopened.document.items == updatedDoc.items)
    #expect(reopened.document.uncoveredCandidates().isEmpty)
}

// MARK: - 2. PinBoardController.copyTextToPasteboard writes UTF-8 text cleanly

@MainActor
@Test func copyTextToPasteboardWritesUTF8TextToIsolatedPasteboard() throws {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("SnapSeal.PinOCRTest.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }

    let sample = "Authorization: Bearer redacted\n中文 OCR 文本 — #3366FF"
    PinBoardController.copyTextToPasteboard(sample, pasteboard: pasteboard)

    let stored = try #require(pasteboard.string(forType: .string))
    #expect(stored == sample)

    // Overwriting with new text replaces previous contents cleanly.
    let updated = "Second OCR copy"
    PinBoardController.copyTextToPasteboard(updated, pasteboard: pasteboard)
    #expect(pasteboard.string(forType: .string) == updated)
}

// MARK: - 3. End-to-end extractTextForPin never leaks redacted secrets

@Test func extractTextForPinOmitsRedactedSecretsWhileKeepingContext() async throws {
    let secret = "\("gho_")aBcDeFgH1234567890abcd"
    let backing = try renderSyntheticTextBacking(
        width: 1400,
        height: 360,
        lines: [
            ("Authorization: Bearer \(secret)", 60, 230),
            ("Contact: alice@corp.io", 60, 100)
        ],
        fontName: "Menlo",
        fontSize: 36,
        scaleFactor: 1.0
    )

    let baseDoc = CanvasDocument(
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor
    )
    var item = PinItem(
        backingStore: backing,
        document: baseDoc,
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 1400, height: 360)
    )

    // Unredacted pin extracts the secret token, email, and surrounding context.
    let unredactedResult = try await PinBoardController.extractTextForPin(item: item)
    #expect(unredactedResult.fullText.contains("Authorization"))
    #expect(unredactedResult.fullText.contains("gho_"))
    #expect(unredactedResult.fullText.contains("alice@corp.io"))

    // Scan candidates and apply non-destructive smart-fill redaction.
    let candidates = try await VisionOCRService.scanRedactionCandidates(in: backing, config: .default)
    let tokenCandidate = try #require(candidates.first { $0.severity == .high })
    let emailCandidate = try #require(candidates.first { $0.ruleID == "email-address" })
    #expect(unredactedResult.fullText.contains(tokenCandidate.matchedText))
    #expect(unredactedResult.fullText.contains(emailCandidate.matchedText))

    item.document.redactionCandidates = candidates
    let addedCount = item.document.applyRedactionCandidates(style: .smartFill)
    #expect(addedCount >= 2)

    // OCR on the composited pin must not leak the redacted secret or email while keeping unredacted text.
    let redactedResult = try await PinBoardController.extractTextForPin(item: item)
    #expect(redactedResult.fullText.contains("Authorization"))
    #expect(!redactedResult.fullText.contains(secret))
    #expect(!redactedResult.fullText.contains(tokenCandidate.matchedText))
    #expect(!redactedResult.fullText.contains("gho_"))
    #expect(!redactedResult.fullText.contains("alice@corp.io"))
}

// MARK: - 4. RedactionConfigStore.updateSettings round-trip persists and hot-reloads

@Test func redactionConfigStoreUpdateSettingsPersistsAndHotReloads() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealRedactionSettingsTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let configURL = tempDir.appendingPathComponent("redact-rules.json", isDirectory: false)
    let store = RedactionConfigStore(configURL: configURL)

    // Defaults when file does not exist yet.
    let initial = store.currentResult()
    #expect(initial.fileExists == false)
    #expect(initial.config.defaultStyle == .smartFill)
    #expect(initial.config.enableHighRiskCopyGuard == true)

    // Persist both style and copy-guard settings to disk.
    let updated = try store.updateSettings(
        defaultStyle: .pixelate,
        enableHighRiskCopyGuard: false
    )
    #expect(updated.fileExists == true)
    #expect(updated.warnings.isEmpty)
    #expect(updated.config.defaultStyle == .pixelate)
    #expect(updated.config.enableHighRiskCopyGuard == false)

    // A fresh store pointing at the same file reads the persisted values.
    let secondStore = RedactionConfigStore(configURL: configURL)
    let reloaded = secondStore.currentResult()
    #expect(reloaded.fileExists == true)
    #expect(reloaded.warnings.isEmpty)
    #expect(reloaded.config.defaultStyle == .pixelate)
    #expect(reloaded.config.enableHighRiskCopyGuard == false)

    // Updating one setting via secondStore hot-reloads cleanly in the first store via currentResult().
    _ = try secondStore.updateSettings(defaultStyle: .blur)
    let hotReloaded = store.currentResult()
    #expect(hotReloaded.config.defaultStyle == .blur)
    #expect(hotReloaded.config.enableHighRiskCopyGuard == false)
    #expect(hotReloaded.warnings.isEmpty)
}
