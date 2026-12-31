import AppKit
import CoreGraphics
import CoreText
import Foundation
import os
import Testing
import VisionEngine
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
    VisionEngineBootstrap.registerInProcessBackend()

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

// MARK: - 5. Fail-Closed Redaction Compositing Blocks Clipboard, Export File, and OCR (P0 #01)

private func makeSyntheticColorBlockBacking(width: Int = 160, height: Int = 100) -> ImageBackingStore {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let offset = (y * width + x) * 4
            if x >= 30 && x < 130 && y >= 25 && y < 75 {
                // Distinct bright crimson secret patch
                bytes[offset] = 0xE6
                bytes[offset + 1] = 0x19
                bytes[offset + 2] = 0x4B
                bytes[offset + 3] = 0xFF
            } else {
                // Dark neutral surround
                bytes[offset] = 0x1E
                bytes[offset + 1] = 0x22
                bytes[offset + 2] = 0x2A
                bytes[offset + 3] = 0xFF
            }
        }
    }
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let image = bytes.withUnsafeMutableBytes { raw -> CGImage in
        let ctx = CGContext(
            data: raw.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: bitmapInfo
        )!
        return ctx.makeImage()!
    }
    return ImageBackingStore(cgImage: image, scaleFactor: 2.0)
}

@MainActor
@Test func pinBoardBlocksClipboardExportFileAndOCRWithZeroLeakAcrossAllCompositorFailurePaths() async throws {
    let backing = makeSyntheticColorBlockBacking(width: 160, height: 100)
    let redactionRect = CGRect(x: 30, y: 25, width: 100, height: 50)

    func makeRedactedPin(style: RedactionStyle) -> PinItem {
        let item = AnnotationItem(
            payload: .redaction(
                rect: redactionRect,
                style: style,
                source: .auto(ruleID: "synthetic-color-block"),
                severity: .high
            ),
            style: .defaultAnnotation
        )
        let docID = UUID()
        let doc = CanvasDocument(
            id: docID,
            baseImageSize: backing.pixelSize,
            baseScaleFactor: backing.scaleFactor,
            items: [item],
            redactionScanState: .succeeded(documentID: docID, generation: 1)
        )
        return PinItem(
            backingStore: backing,
            document: doc,
            lastFrameOnScreen: CGRect(x: 0, y: 0, width: 80, height: 50)
        )
    }

    var contextFail = CanvasCompositor.RenderHooks.live
    contextFail.makeContext = { _, _ in nil }

    var smartFillFail = CanvasCompositor.RenderHooks.live
    smartFillFail.makeSmartFillColor = { _, _ in nil }

    var mosaicFail = CanvasCompositor.RenderHooks.live
    mosaicFail.makePixelatedImage = { _, _ in nil }

    var blurFail = CanvasCompositor.RenderHooks.live
    blurFail.makeBlurredImage = { _, _ in nil }

    var outputFail = CanvasCompositor.RenderHooks.live
    outputFail.makeOutputImage = { _ in nil }

    let scenarios: [(
        label: String,
        style: RedactionStyle,
        hooks: CanvasCompositor.RenderHooks,
        expectedError: CanvasCompositorError
    )] = [
        ("context-failure", .smartFill, contextFail, .contextCreationFailed),
        ("smartFill-filter-failure", .smartFill, smartFillFail, .redactionFilterFailed(style: .smartFill)),
        ("mosaic-filter-failure", .pixelate, mosaicFail, .redactionFilterFailed(style: .pixelate)),
        ("blur-filter-failure", .blur, blurFail, .redactionFilterFailed(style: .blur)),
        ("output-image-failure", .pixelate, outputFail, .outputImageCreationFailed)
    ]

    for scenario in scenarios {
        let pin = makeRedactedPin(style: scenario.style)
        let hooks = scenario.hooks
        let failingCompositor: PinBoardController.ImageCompositor = { document, backingStore in
            try CanvasCompositor.render(
                document: document,
                backingStore: backingStore,
                redactionCache: nil,
                hooks: hooks
            )
        }

        var hudMessages: [(String, String?)] = []
        let controller = PinBoardController(compositor: failingCompositor)
        controller.onShowHUDMessage = { message, symbol in
            hudMessages.append((message, symbol))
        }

        // 1. Clipboard copy MUST be blocked with zero image leaked to pasteboard.
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            PinBoardController.pasteboardPromiseController.cancelPending(for: pasteboard)
            pasteboard.releaseGlobally()
        }
        let sentinelText = "sentinel-before-\(scenario.label)"
        pasteboard.clearContents()
        pasteboard.setString(sentinelText, forType: .string)

        let copied = controller.copyCompositedPin(pin, pasteboard: pasteboard)
        #expect(copied == false, "Expected copy blocked for \(scenario.label)")
        #expect(pasteboard.data(forType: .png) == nil)
        #expect(pasteboard.data(forType: .tiff) == nil)
        #expect(pasteboard.string(forType: .string) == sentinelText)
        #expect(PinBoardController.pasteboardPromiseController.hasPendingEntry(for: pasteboard) == false)
        #expect(hudMessages.count == 1)
        #expect(hudMessages.last?.1 == "exclamationmark.triangle")

        // 2. File export MUST be blocked with zero files written to disk.
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapSealFailClosedExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDir) }

        let savedURL: URL? = await withCheckedContinuation { continuation in
            controller.saveCompositedPin(pin, directory: exportDir) { url in
                continuation.resume(returning: url)
            }
        }
        #expect(savedURL == nil, "Expected file export blocked for \(scenario.label)")
        let writtenFiles = try FileManager.default.contentsOfDirectory(
            at: exportDir,
            includingPropertiesForKeys: nil
        )
        #expect(writtenFiles.isEmpty, "Zero files may be written on compositing failure (\(scenario.label))")
        #expect(hudMessages.count == 2)

        // 3a. Direct static OCR helper MUST throw exact CanvasCompositorError and NEVER call OCR recognizer.
        final class CounterBox: @unchecked Sendable {
            var count = 0
        }
        let staticOCRCalls = CounterBox()
        do {
            _ = try await PinBoardController.extractTextForPin(
                item: pin,
                compositor: failingCompositor,
                ocrRecognizer: { _ in
                    staticOCRCalls.count += 1
                    return OCRResult(fullText: "LEAKED_SECRET", lines: [])
                }
            )
            Issue.record("Expected extractTextForPin to throw for \(scenario.label)")
        } catch let error as CanvasCompositorError {
            #expect(error == scenario.expectedError)
        } catch {
            Issue.record("Unexpected OCR error for \(scenario.label): \(error)")
        }
        #expect(staticOCRCalls.count == 0)

        // 3b. Controller OCR pipeline MUST block before calling Vision OCR and leave pasteboard untouched.
        let controllerOCRCalls = CounterBox()
        let ocrSucceeded: Bool = await withCheckedContinuation { continuation in
            controller.runOCRForPin(
                pin,
                pasteboard: pasteboard,
                ocrRecognizer: { _ in
                    controllerOCRCalls.count += 1
                    return OCRResult(fullText: "LEAKED_SECRET", lines: [])
                },
                onComplete: { success in
                    continuation.resume(returning: success)
                }
            )
        }
        #expect(ocrSucceeded == false, "Expected OCR blocked for \(scenario.label)")
        #expect(controllerOCRCalls.count == 0)
        #expect(pasteboard.string(forType: .string) == sentinelText)
        #expect(hudMessages.count == 3)
    }
}

// MARK: - 6. Unified Fail-Closed Redaction Guard on Non-Editing Pins & Close/Reopen (S2)

@MainActor
@Test func pinExportEnforcesUnifiedFailClosedGuardAcrossPendingFailedUncoveredAndReopenLifecycles() async throws {
    let backing = makeSolidBacking(width: 320, height: 200)
    let highCandidate = RedactionCandidate(
        ruleID: "github-token",
        label: "GitHub Token",
        matchedText: "\("ghp_")PinGuardSecret1234567890abcd",
        pixelRect: CGRect(x: 20, y: 20, width: 180, height: 28),
        severity: .high
    )

    let controller = PinBoardController(
        compositor: { document, backingStore in
            try CanvasCompositor.render(document: document, backingStore: backingStore)
        },
        redactionConfigProvider: {
            RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true)
        }
    )

    let pasteboard = NSPasteboard.withUniqueName()
    let exportDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealPinGuardExport-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
    defer {
        PinBoardController.pasteboardPromiseController.cancelPending(for: pasteboard)
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: exportDir)
    }

    func assertCopyAndSaveBlocked(_ item: PinItem, label: String, allowConfirmedUncovered: Bool = false) async throws {
        let sentinel = "sentinel-\(label)"
        pasteboard.clearContents()
        pasteboard.setString(sentinel, forType: .string)

        let copied = controller.copyCompositedPin(
            item,
            pasteboard: pasteboard,
            allowConfirmedUncoveredSecrets: allowConfirmedUncovered
        )
        #expect(copied == false, "Expected copy blocked for \(label)")
        #expect(pasteboard.data(forType: .png) == nil)
        #expect(pasteboard.string(forType: .string) == sentinel)

        let savedURL: URL? = await withCheckedContinuation { continuation in
            controller.saveCompositedPin(
                item,
                directory: exportDir,
                allowConfirmedUncoveredSecrets: allowConfirmedUncovered
            ) { url in
                continuation.resume(returning: url)
            }
        }
        #expect(savedURL == nil, "Expected save blocked for \(label)")
        let files = try FileManager.default.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil)
        #expect(files.isEmpty, "Expected 0 files written for \(label)")
    }

    // 1. Pinned mid-scan (`.pending`): immediate copy & save strictly blocked (even with allowConfirmedUncovered=true).
    let pendingDocID = UUID()
    let pendingDoc = CanvasDocument(
        id: pendingDocID,
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor,
        redactionScanState: .pending(documentID: pendingDocID, generation: 1)
    )
    let pendingPin = PinItem(
        backingStore: backing,
        document: pendingDoc,
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 160, height: 100)
    )
    try await assertCopyAndSaveBlocked(pendingPin, label: "pending-scan", allowConfirmedUncovered: true)

    // 2. Pinned with failed scan (`.failed`): immediate copy & save strictly blocked (even with allowConfirmedUncovered=true).
    let failedDocID = UUID()
    let failedDoc = CanvasDocument(
        id: failedDocID,
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor,
        redactionScanState: .failed(documentID: failedDocID, generation: 1, reason: "Vision worker error")
    )
    let failedPin = PinItem(
        backingStore: backing,
        document: failedDoc,
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 160, height: 100)
    )
    try await assertCopyAndSaveBlocked(failedPin, label: "failed-scan", allowConfirmedUncovered: true)

    // 3. Pinned with succeeded scan + uncovered high-risk secret: non-editing copy & save blocked.
    let uncoveredDocID = UUID()
    let uncoveredDoc = CanvasDocument(
        id: uncoveredDocID,
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor,
        redactionCandidates: [highCandidate],
        redactionScanState: .succeeded(documentID: uncoveredDocID, generation: 1)
    )
    let uncoveredPin = PinItem(
        backingStore: backing,
        document: uncoveredDoc,
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 160, height: 100)
    )
    try await assertCopyAndSaveBlocked(uncoveredPin, label: "uncovered-high-risk", allowConfirmedUncovered: false)

    // 4. Close and reopen (both in-memory PinBoardStore and on-disk ClosedPinArchiveStore) preserves
    //    scan state and continues to enforce the fail-closed export guard!
    var memoryStore = PinBoardStore()
    let addedFailed = memoryStore.addPin(
        backingStore: backing,
        document: failedDoc,
        initialOrigin: CGPoint(x: 20, y: 20)
    )
    _ = memoryStore.closePin(id: addedFailed.id)
    let maybeReopenedMemory = memoryStore.reopenLastClosed()
    let reopenedMemoryFailed = try #require(maybeReopenedMemory)
    #expect(reopenedMemoryFailed.document.redactionScanState == failedDoc.redactionScanState)
    try await assertCopyAndSaveBlocked(reopenedMemoryFailed, label: "reopened-memory-failed", allowConfirmedUncovered: true)

    let archiveDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealPinGuardArchive-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: archiveDir) }
    let archiveStore = ClosedPinArchiveStore(directoryURL: archiveDir)
    let compressedRecord = try #require(ClosedPinRecord.compress(from: uncoveredPin))
    archiveStore.push(compressedRecord)
    let poppedRecord = try #require(archiveStore.popLatest())
    let reopenedDiskUncovered = try #require(poppedRecord.materializePinItem())
    #expect(reopenedDiskUncovered.document.redactionScanState == uncoveredDoc.redactionScanState)
    #expect(reopenedDiskUncovered.document.redactionCandidates == [highCandidate])
    try await assertCopyAndSaveBlocked(reopenedDiskUncovered, label: "reopened-disk-uncovered", allowConfirmedUncovered: false)

    // 5. Once redacted on verified `.succeeded` scan, copy & save succeed cleanly!
    var redactedDoc = reopenedDiskUncovered.document
    #expect(redactedDoc.applyRedactionCandidates(style: .smartFill) == 1)
    let redactedPin = PinItem(
        backingStore: backing,
        document: redactedDoc,
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 160, height: 100)
    )
    #expect(controller.copyCompositedPin(redactedPin, pasteboard: pasteboard) == true)
    #expect(PinBoardController.pasteboardPromiseController.hasPendingEntry(for: pasteboard) == true)
    // Cancel the promise synchronously before awaiting async disk save so concurrent `@MainActor`
    // tests checking `hasInFlightBackgroundWork` never observe a transient shared pasteboard promise.
    PinBoardController.pasteboardPromiseController.cancelPending(for: pasteboard)
    let savedURL: URL? = await withCheckedContinuation { continuation in
        controller.saveCompositedPin(redactedPin, directory: exportDir) { url in
            continuation.resume(returning: url)
        }
    }
    #expect(savedURL != nil)
    if let savedURL {
        #expect(FileManager.default.fileExists(atPath: savedURL.path))
    }
}

@MainActor
@Test func legacyDiskArchiveWithoutScanStateReopensAsUnverifiedAndBlocksExportUntilScanned() async throws {
    let backing = makeSolidBacking(width: 320, height: 200)
    let legacyCandidate = RedactionCandidate(
        ruleID: "github-token",
        label: "GitHub Token",
        matchedText: "\("ghp_")LegacyDiskArchiveSecret1234",
        pixelRect: CGRect(x: 20, y: 20, width: 180, height: 28),
        severity: .high
    )
    let originalDoc = CanvasDocument(
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor,
        redactionCandidates: [legacyCandidate]
    )
    let pin = PinItem(
        backingStore: backing,
        document: originalDoc,
        lastFrameOnScreen: CGRect(x: 10, y: 10, width: 160, height: 100)
    )

    let archiveDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealLegacyArchiveDecode-\(UUID().uuidString)", isDirectory: true)
    let exportDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealLegacyArchiveExport-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
        PinBoardController.pasteboardPromiseController.cancelPending(for: pasteboard)
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: archiveDir)
        try? FileManager.default.removeItem(at: exportDir)
    }

    let archiveStore = ClosedPinArchiveStore(directoryURL: archiveDir)
    let record = try #require(ClosedPinRecord.compress(from: pin))
    archiveStore.push(record)

    // Strip `redactionScanState` from the persisted metadata JSON to simulate a legacy archive.
    let entries = try FileManager.default.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil)
    let jsonURL = try #require(entries.first { $0.pathExtension == "json" })
    let rawJSON = try Data(contentsOf: jsonURL)
    var rootObj = try #require(try JSONSerialization.jsonObject(with: rawJSON) as? [String: Any])
    var docObj = try #require(rootObj["document"] as? [String: Any])
    docObj.removeValue(forKey: "redactionScanState")
    rootObj["document"] = docObj
    let strippedJSON = try JSONSerialization.data(withJSONObject: rootObj)
    try strippedJSON.write(to: jsonURL, options: .atomic)

    // Reopen through ClosedPinArchiveStore -> MUST decode as `.unverified` (NOT `.succeeded`)!
    let popped = try #require(archiveStore.popLatest())
    let reopened = try #require(popped.materializePinItem())
    #expect(reopened.document.redactionCandidates == [legacyCandidate])
    #expect(reopened.document.redactionScanState == .unverified)

    let controller = PinBoardController(
        compositor: { document, backingStore in
            try CanvasCompositor.render(document: document, backingStore: backingStore)
        },
        redactionConfigProvider: {
            RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true)
        }
    )

    // Immediate copy & save on reopened legacy pin MUST be strictly blocked (even with allowConfirmedUncovered=true).
    #expect(
        controller.copyCompositedPin(
            reopened,
            pasteboard: pasteboard,
            allowConfirmedUncoveredSecrets: true
        ) == false
    )
    let savedURL: URL? = await withCheckedContinuation { continuation in
        controller.saveCompositedPin(
            reopened,
            directory: exportDir,
            allowConfirmedUncoveredSecrets: true
        ) { url in
            continuation.resume(returning: url)
        }
    }
    #expect(savedURL == nil)

    // Opening the reopened legacy pin in `AnnotationCanvasView` MUST automatically trigger a full scan.
    let scanCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 160, height: 100),
        backingStore: reopened.backingStore,
        document: reopened.document,
        mode: .pinEditing,
        redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
        redactionScanner: { _, _ in
            scanCount.withLock { $0 += 1 }
            return [legacyCandidate]
        },
        autoStartRedactionScan: true
    )
    for _ in 0..<40 where canvas.isScanningRedactions {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(scanCount.withLock { $0 } == 1)
    #expect(canvas.redactionScanState.isVerifiedSucceeded(forDocumentID: reopened.document.id) == true)
    canvas.teardown()
}

@MainActor
@Test func pinBoardControllerInjectedBeepAndSilentPresentationLeaveDesktopCleanUnderTests() async throws {
    #expect(UIFeedbackRuntime.isRunningUnderTestHarness == true)

    let backing = makeSolidBacking(width: 240, height: 160)
    let unverifiedDoc = CanvasDocument(
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor
    )
    let unverifiedPin = PinItem(
        backingStore: backing,
        document: unverifiedDoc,
        lastFrameOnScreen: CGRect(x: 40, y: 40, width: 120, height: 80)
    )

    var beepCount = 0
    let controller = PinBoardController(
        compositor: { document, backingStore in
            try CanvasCompositor.render(document: document, backingStore: backingStore)
        },
        redactionConfigProvider: {
            RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true)
        },
        feedbackBeep: {
            beepCount += 1
        }
    )

    // Pinning under test harness MUST NOT flash any visible PinPanel onto the user's desktop.
    let pinID = controller.pin(backingStore: backing, document: unverifiedDoc)
    #expect(controller.activePinCount == 1)
    let visiblePanels = (NSApp?.windows ?? []).filter { $0.isVisible && ($0 is PinPanel) }
    #expect(visiblePanels.isEmpty)
    _ = controller.closePin(id: pinID)

    // Blocked copy & save MUST increment injected beepCount without emitting real system audio.
    let pasteboard = NSPasteboard.withUniqueName()
    let exportDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealSilentBeepExport-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
    defer {
        PinBoardController.pasteboardPromiseController.cancelPending(for: pasteboard)
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: exportDir)
    }

    #expect(controller.copyCompositedPin(unverifiedPin, pasteboard: pasteboard) == false)
    let savedURL: URL? = await withCheckedContinuation { continuation in
        controller.saveCompositedPin(unverifiedPin, directory: exportDir) { url in
            continuation.resume(returning: url)
        }
    }
    #expect(savedURL == nil)
    #expect(beepCount == 2)
}
