import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation
import os
import RedactionCore
import ScrollCaptureCore
import Testing
@testable import CanvasRender

private func makeSolidBackingStore(
    width: Int = 240,
    height: Int = 180,
    scaleFactor: CGFloat = 2.0,
    rgba: (UInt8, UInt8, UInt8, UInt8) = (0xF2, 0xF4, 0xF8, 0xFF)
) -> ImageBackingStore {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for i in stride(from: 0, to: bytes.count, by: 4) {
        bytes[i] = rgba.0
        bytes[i + 1] = rgba.1
        bytes[i + 2] = rgba.2
        bytes[i + 3] = rgba.3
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

private func makeCandidate(
    ruleID: String,
    label: String,
    matchedText: String,
    pixelRect: CGRect,
    severity: RedactionSeverity
) -> RedactionCandidate {
    RedactionCandidate(
        ruleID: ruleID,
        label: label,
        matchedText: matchedText,
        pixelRect: pixelRect,
        severity: severity
    )
}

private func makeKeyEvent(
    characters: String,
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags = []
) throws -> NSEvent {
    try #require(
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )
    )
}

@MainActor
private final class RecordingSmartCanvasDelegate: AnnotationCanvasViewDelegate {
    var updatedDocuments: [CanvasDocument] = []
    var toolbarStates: [AnnotationToolbarState] = []
    var copyCount = 0
    var saveCount = 0
    var pinCount = 0
    var finishCount = 0
    var ocrCount = 0

    func annotationCanvas(_ view: AnnotationCanvasView, didUpdateDocument document: CanvasDocument) {
        updatedDocuments.append(document)
    }

    func annotationCanvas(_ view: AnnotationCanvasView, didChangeToolbarState state: AnnotationToolbarState) {
        toolbarStates.append(state)
    }

    func annotationCanvasDidRequestCopy(_ view: AnnotationCanvasView) {
        copyCount += 1
    }

    func annotationCanvasDidRequestSave(_ view: AnnotationCanvasView) {
        saveCount += 1
    }

    func annotationCanvasDidRequestPin(_ view: AnnotationCanvasView) {
        pinCount += 1
    }

    func annotationCanvasDidRequestFinish(_ view: AnnotationCanvasView) {
        finishCount += 1
    }

    func annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView) {
        ocrCount += 1
    }
}

@MainActor
private final class RecordingOverlayOCRDelegate: CaptureOverlayViewDelegate {
    var copiedBackings: [ImageBackingStore] = []
    var savedBackings: [ImageBackingStore] = []
    var ocrBackings: [ImageBackingStore] = []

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
    func overlayViewDidCancel(_ view: CaptureOverlayView) {}
}

// MARK: - 1. Background Vision Redaction Scan (Zero Undo Pollution)

@MainActor
@Test func backgroundScanPopulatesCandidatesAndToolbarCountsWithoutUndoPollution() async throws {
    let store = makeSolidBackingStore()
    let doc = CanvasDocument(baseImageSize: store.pixelSize, baseScaleFactor: store.scaleFactor)
    let highCandidate = makeCandidate(
        ruleID: "openai-key",
        label: "OpenAI Key",
        matchedText: "\("sk-")proj-1234567890abcdef",
        pixelRect: CGRect(x: 20, y: 20, width: 120, height: 24),
        severity: .high
    )
    let mediumCandidate = makeCandidate(
        ruleID: "email",
        label: "Email",
        matchedText: "ops@snapseal.dev",
        pixelRect: CGRect(x: 20, y: 70, width: 110, height: 24),
        severity: .medium
    )

    let config = RedactionConfig(defaultStyle: .pixelate, enableHighRiskCopyGuard: true)
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: doc,
        mode: .captureSelection,
        redactionConfigProvider: { config },
        redactionScanner: { _, _ in
            try await Task.sleep(nanoseconds: 15_000_000)
            return [highCandidate, mediumCandidate]
        },
        autoStartRedactionScan: true
    )
    let delegate = RecordingSmartCanvasDelegate()
    canvas.delegate = delegate

    #expect(canvas.toolbarState.isScanningRedactions == true)
    #expect(canvas.toolbarState.redactionStyle == .pixelate)
    #expect(canvas.canUndo == false)

    for _ in 0..<50 where canvas.toolbarState.isScanningRedactions {
        try await Task.sleep(nanoseconds: 10_000_000)
    }

    #expect(canvas.toolbarState.isScanningRedactions == false)
    #expect(canvas.document.redactionCandidates == [highCandidate, mediumCandidate])
    #expect(canvas.toolbarState.uncoveredRedactionCount == 2)
    #expect(canvas.toolbarState.uncoveredHighRiskCount == 1)
    #expect(canvas.canUndo == false)
    #expect(canvas.canRedo == false)
    #expect(delegate.updatedDocuments.last?.redactionCandidates.count == 2)

    canvas.teardown()
}

// MARK: - 2. Smart Redaction Shortcut (R), Highlight Toggle, and Undo Preservation

@MainActor
@Test func smartRedactShortcutAppliesInOneCommitTogglesHighlightAndUndoKeepsCandidates() throws {
    let store = makeSolidBackingStore()
    let highCandidate = makeCandidate(
        ruleID: "github-pat",
        label: "GitHub PAT",
        matchedText: "\("ghp_")1234567890abcdefghijklmnop",
        pixelRect: CGRect(x: 16, y: 16, width: 120, height: 22),
        severity: .high
    )
    let mediumCandidate = makeCandidate(
        ruleID: "ipv4",
        label: "IPv4",
        matchedText: "10.0.42.9",
        pixelRect: CGRect(x: 16, y: 64, width: 80, height: 22),
        severity: .medium
    )
    let doc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: store.scaleFactor,
        redactionCandidates: [highCandidate, mediumCandidate]
    )

    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: doc,
        mode: .captureSelection,
        redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
        autoStartRedactionScan: false
    )

    #expect(canvas.toolbarState.uncoveredRedactionCount == 2)
    #expect(canvas.toolbarState.uncoveredHighRiskCount == 1)
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)
    #expect(canvas.canUndo == false)

    // First R press applies all uncovered candidates in ONE undoable commit
    canvas.keyDown(with: try makeKeyEvent(characters: "r", keyCode: 15))
    #expect(canvas.canUndo == true)
    #expect(canvas.document.items.count == 2)
    #expect(canvas.toolbarState.uncoveredRedactionCount == 0)
    #expect(canvas.toolbarState.uncoveredHighRiskCount == 0)
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)

    // Undo reverts auto-redaction in a single step while preserving detected candidates
    canvas.undo()
    #expect(canvas.document.items.isEmpty)
    #expect(canvas.canUndo == false)
    #expect(canvas.document.redactionCandidates.count == 2)
    #expect(canvas.toolbarState.uncoveredRedactionCount == 2)
    #expect(canvas.toolbarState.uncoveredHighRiskCount == 1)

    // Re-apply via handleSmartRedactShortcut()
    canvas.handleSmartRedactShortcut()
    #expect(canvas.document.items.count == 2)
    #expect(canvas.toolbarState.uncoveredRedactionCount == 0)

    // Delete 1 auto-redacted item -> 1 uncovered candidate remains alongside 1 auto-redacted item
    let firstItemID = canvas.document.items[0].id
    canvas.selectTool(.select)
    let firstViewCenter = CGPoint(x: 38, y: 90 - 13.5)
    let downEvent = try #require(
        NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: firstViewCenter,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )
    )
    canvas.mouseDown(with: downEvent)
    #expect(canvas.document.selectedItemID == firstItemID)

    canvas.deleteSelectedItem()
    #expect(canvas.document.items.count == 1)
    #expect(canvas.toolbarState.uncoveredRedactionCount == 1)

    // Pressing R again while another auto-redaction remains toggles highlight ON, then OFF
    canvas.handleSmartRedactShortcut()
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == true)
    #expect(canvas.document.items.count == 1)

    canvas.handleSmartRedactShortcut()
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)
    #expect(canvas.document.items.count == 1)

    // Undo restores the deleted redaction -> 0 uncovered candidates -> pressing R keeps highlight OFF
    canvas.handleSmartRedactShortcut()
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == true)
    canvas.undo()
    #expect(canvas.toolbarState.uncoveredRedactionCount == 0)
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)

    canvas.handleSmartRedactShortcut()
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)

    // With 1 existing auto-redaction + 1 uncovered high-risk secret + active high-risk guard prompt,
    // pressing R immediately redacts remaining uncovered candidates and clears the guard prompt.
    canvas.redo()
    #expect(canvas.toolbarState.uncoveredHighRiskCount == 1)
    canvas.requestGuardedCopy()
    #expect(canvas.toolbarState.highRiskGuardPrompt == HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .copy))
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == true)

    canvas.keyDown(with: try makeKeyEvent(characters: "r", keyCode: 15))
    #expect(canvas.toolbarState.uncoveredRedactionCount == 0)
    #expect(canvas.toolbarState.uncoveredHighRiskCount == 0)
    #expect(canvas.toolbarState.highRiskGuardPrompt == nil)
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)

    canvas.teardown()
}

// MARK: - 3. High-Risk Copy & Save Guard Flows

@MainActor
@Test func highRiskCopyGuardPromptsAndSupportsRedactProceedProceedAnywayAndCancel() throws {
    let store = makeSolidBackingStore()
    let highCandidate = makeCandidate(
        ruleID: "aws-secret",
        label: "AWS Secret",
        matchedText: "\("AKIA")IOSFODNN7EXAMPLE",
        pixelRect: CGRect(x: 20, y: 20, width: 120, height: 24),
        severity: .high
    )
    let baseDoc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: store.scaleFactor,
        redactionCandidates: [highCandidate]
    )

    // Case A: Redact & Copy (via confirmRedactAndProceed / Return)
    do {
        let canvas = AnnotationCanvasView(
            frame: CGRect(x: 0, y: 0, width: 120, height: 90),
            backingStore: store,
            document: baseDoc,
            mode: .captureSelection,
            redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
            autoStartRedactionScan: false
        )
        let delegate = RecordingSmartCanvasDelegate()
        canvas.delegate = delegate

        canvas.requestGuardedCopy()
        #expect(delegate.copyCount == 0)
        #expect(canvas.toolbarState.highRiskGuardPrompt == HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .copy))
        #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == true)

        // Pressing Return confirms Redact & Copy
        canvas.keyDown(with: try makeKeyEvent(characters: "\r", keyCode: 36))
        #expect(delegate.copyCount == 1)
        #expect(canvas.toolbarState.highRiskGuardPrompt == nil)
        #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)
        #expect(canvas.document.items.count == 1)
        #expect(canvas.toolbarState.uncoveredHighRiskCount == 0)
        let composited = try canvas.compositedBackingStore()
        #expect(composited.cgImage !== store.cgImage)
        canvas.teardown()
    }

    // Case B: Copy Anyway (via Shift+Return / confirmProceedWithoutRedacting)
    do {
        let canvas = AnnotationCanvasView(
            frame: CGRect(x: 0, y: 0, width: 120, height: 90),
            backingStore: store,
            document: baseDoc,
            mode: .captureSelection,
            redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
            autoStartRedactionScan: false
        )
        let delegate = RecordingSmartCanvasDelegate()
        canvas.delegate = delegate

        canvas.requestGuardedCopy()
        #expect(delegate.copyCount == 0)
        #expect(canvas.toolbarState.highRiskGuardPrompt == HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .copy))

        canvas.keyDown(with: try makeKeyEvent(characters: "\r", keyCode: 36, modifiers: .shift))
        #expect(delegate.copyCount == 1)
        #expect(canvas.toolbarState.highRiskGuardPrompt == nil)
        #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)
        #expect(canvas.document.items.isEmpty)
        canvas.teardown()
    }

    // Case C: Cancel Guard (via Esc / cancelHighRiskGuard)
    do {
        let canvas = AnnotationCanvasView(
            frame: CGRect(x: 0, y: 0, width: 120, height: 90),
            backingStore: store,
            document: baseDoc,
            mode: .captureSelection,
            redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
            autoStartRedactionScan: false
        )
        let delegate = RecordingSmartCanvasDelegate()
        canvas.delegate = delegate

        canvas.requestGuardedCopy()
        #expect(canvas.toolbarState.highRiskGuardPrompt != nil)

        canvas.keyDown(with: try makeKeyEvent(characters: "\u{1B}", keyCode: 53))
        #expect(delegate.copyCount == 0)
        #expect(delegate.finishCount == 0)
        #expect(canvas.toolbarState.highRiskGuardPrompt == nil)
        #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)
        canvas.teardown()
    }

    // Case D: Save guard works identically with pendingAction == .save
    do {
        let canvas = AnnotationCanvasView(
            frame: CGRect(x: 0, y: 0, width: 120, height: 90),
            backingStore: store,
            document: baseDoc,
            mode: .captureSelection,
            redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
            autoStartRedactionScan: false
        )
        let delegate = RecordingSmartCanvasDelegate()
        canvas.delegate = delegate

        canvas.requestGuardedSave()
        #expect(delegate.saveCount == 0)
        #expect(canvas.toolbarState.highRiskGuardPrompt == HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .save))

        canvas.confirmRedactAndProceed()
        #expect(delegate.saveCount == 1)
        #expect(canvas.toolbarState.highRiskGuardPrompt == nil)
        #expect(canvas.document.items.count == 1)
        canvas.teardown()
    }
}

@MainActor
@Test func highRiskGuardSkipsPromptForMediumOnlyCandidatesOrDisabledSetting() {
    let store = makeSolidBackingStore()
    let mediumOnly = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: store.scaleFactor,
        redactionCandidates: [
            makeCandidate(
                ruleID: "email",
                label: "Email",
                matchedText: "dev@example.org",
                pixelRect: CGRect(x: 10, y: 10, width: 100, height: 20),
                severity: .medium
            )
        ]
    )

    let mediumCanvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: mediumOnly,
        mode: .captureSelection,
        redactionConfigProvider: { RedactionConfig(enableHighRiskCopyGuard: true) },
        autoStartRedactionScan: false
    )
    let mediumDelegate = RecordingSmartCanvasDelegate()
    mediumCanvas.delegate = mediumDelegate

    mediumCanvas.requestGuardedCopy()
    #expect(mediumDelegate.copyCount == 1)
    #expect(mediumCanvas.toolbarState.highRiskGuardPrompt == nil)
    mediumCanvas.teardown()

    // High-risk candidate with guard disabled -> immediate export
    let highDoc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: store.scaleFactor,
        redactionCandidates: [
            makeCandidate(
                ruleID: "stripe-key",
                label: "Stripe Secret",
                matchedText: "sk_live_51abcdef1234567890",
                pixelRect: CGRect(x: 10, y: 10, width: 120, height: 22),
                severity: .high
            )
        ]
    )
    let disabledGuardCanvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: highDoc,
        mode: .captureSelection,
        redactionConfigProvider: { RedactionConfig(enableHighRiskCopyGuard: false) },
        autoStartRedactionScan: false
    )
    let disabledDelegate = RecordingSmartCanvasDelegate()
    disabledGuardCanvas.delegate = disabledDelegate

    disabledGuardCanvas.requestGuardedCopy()
    #expect(disabledDelegate.copyCount == 1)
    #expect(disabledGuardCanvas.toolbarState.highRiskGuardPrompt == nil)
    disabledGuardCanvas.teardown()
}

// MARK: - 4. OCR Shortcut (O) Routing in Canvas & Overlay

@MainActor
@Test func ocrShortcutDispatchesFromAnnotationCanvasAndOverlayView() throws {
    let store = makeSolidBackingStore()
    let doc = CanvasDocument(baseImageSize: store.pixelSize, baseScaleFactor: store.scaleFactor)
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: doc,
        mode: .captureSelection,
        autoStartRedactionScan: false
    )
    let canvasDelegate = RecordingSmartCanvasDelegate()
    canvas.delegate = canvasDelegate

    canvas.keyDown(with: try makeKeyEvent(characters: "o", keyCode: 31))
    #expect(canvasDelegate.ocrCount == 1)
    canvas.teardown()

    // Overlay view: both editing and non-editing O shortcut
    let geometry = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 400, height: 300),
        scaleFactor: 2.0,
        primaryDisplayHeight: 300
    )
    let frameData = CapturedDisplayFrame(
        geometry: geometry,
        backingStore: makeSolidBackingStore(width: 800, height: 600, scaleFactor: 2.0)
    )
    let overlay = CaptureOverlayView(
        frameData: frameData,
        snapEngine: WindowSnapEngine(
            windows: [
                WindowCandidate(
                    windowID: 42,
                    ownerPID: 100,
                    ownerName: "TestApp",
                    title: "Window",
                    cgBounds: CGRect(x: 40, y: 180, width: 120, height: 80),
                    layer: 0,
                    alpha: 1.0
                )
            ],
            excludedWindowIDs: []
        ),
        accessibilityEnabled: false,
        autoCopyOnSelection: false
    )
    let overlayDelegate = RecordingOverlayOCRDelegate()
    overlay.delegate = overlayDelegate

    // Non-editing hovered window OCR via O
    overlay.setActive(true, initialGlobalMouseLocation: CGPoint(x: 100, y: 80))
    overlay.keyDown(with: try makeKeyEvent(characters: "o", keyCode: 31))
    #expect(overlayDelegate.ocrBackings.count == 1)

    // Editing mode OCR via toolbar action
    overlay.enterAnnotationEditing(for: CGRect(x: 40, y: 40, width: 120, height: 80))
    overlay.toolbarDidRequestOCR()
    #expect(overlayDelegate.ocrBackings.count == 2)
    overlay.teardown()
}

@MainActor
@Test func overlayToolbarCopyAndSaveRouteThroughHighRiskGuard() throws {
    let geometry = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 400, height: 300),
        scaleFactor: 2.0,
        primaryDisplayHeight: 300
    )
    let frameData = CapturedDisplayFrame(
        geometry: geometry,
        backingStore: makeSolidBackingStore(width: 800, height: 600, scaleFactor: 2.0)
    )
    let overlay = CaptureOverlayView(
        frameData: frameData,
        snapEngine: WindowSnapEngine(windows: [], excludedWindowIDs: []),
        accessibilityEnabled: false,
        autoCopyOnSelection: false
    )
    let overlayDelegate = RecordingOverlayOCRDelegate()
    overlay.delegate = overlayDelegate

    let highCandidate = makeCandidate(
        ruleID: "openai-key",
        label: "OpenAI Key",
        matchedText: "\("sk-")proj-1234567890abcdef",
        pixelRect: CGRect(x: 20, y: 20, width: 120, height: 24),
        severity: .high
    )
    overlay.enterAnnotationEditing(
        for: CGRect(x: 40, y: 40, width: 120, height: 90),
        initialCandidates: [highCandidate],
        redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
        autoStartRedactionScan: false
    )

    let canvas = try #require(overlay.annotationCanvasView)

    // 1. Toolbar Copy triggers guard instead of copying unredacted secret
    overlay.toolbarDidRequestCopy()
    #expect(overlayDelegate.copiedBackings.isEmpty)
    #expect(canvas.toolbarState.highRiskGuardPrompt == HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .copy))
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == true)

    // 2. Toolbar Cancel dismisses guard without copying
    overlay.toolbarDidCancelHighRiskGuard()
    #expect(overlayDelegate.copiedBackings.isEmpty)
    #expect(canvas.toolbarState.highRiskGuardPrompt == nil)
    #expect(canvas.toolbarState.isHighlightingUncoveredCandidates == false)

    // 3. Toolbar Save triggers save guard, and Confirm Proceed Without Redacting saves unredacted
    overlay.toolbarDidRequestSave()
    #expect(overlayDelegate.savedBackings.isEmpty)
    #expect(canvas.toolbarState.highRiskGuardPrompt == HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .save))

    overlay.toolbarDidConfirmProceedWithoutRedacting()
    #expect(overlayDelegate.savedBackings.count == 1)
    #expect(canvas.document.items.isEmpty)
    #expect(canvas.toolbarState.highRiskGuardPrompt == nil)

    // 4. Toolbar Copy -> Confirm Redact & Proceed applies redaction then copies composited backing
    overlay.toolbarDidRequestCopy()
    #expect(overlayDelegate.copiedBackings.isEmpty)
    #expect(canvas.toolbarState.highRiskGuardPrompt == HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .copy))

    overlay.toolbarDidConfirmRedactAndProceed()
    #expect(overlayDelegate.copiedBackings.count == 1)
    #expect(canvas.document.items.count == 1)
    #expect(canvas.toolbarState.uncoveredHighRiskCount == 0)
    #expect(canvas.toolbarState.highRiskGuardPrompt == nil)

    overlay.teardown()
}

// MARK: - 5. Guard-Expanded Toolbar & HUD Toast Clamping

@Test func hudToastComputesTopCenterFrameAndIsSafeHeadless() async {
    let primary = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let toastSize = CGSize(width: 220, height: 34)
    let primaryFrame = HUDToastController.computeToastFrame(
        panelSize: toastSize,
        screenVisibleFrame: primary
    )
    #expect(primaryFrame.width == 220)
    #expect(primaryFrame.height == 34)
    #expect(primaryFrame.midX == primary.midX)
    #expect(primaryFrame.maxY == primary.maxY - HUDToastController.defaultTopInset)

    let secondary = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
    let secondaryFrame = HUDToastController.computeToastFrame(
        panelSize: toastSize,
        screenVisibleFrame: secondary
    )
    #expect(secondaryFrame.minX >= secondary.minX + HUDToastController.defaultEdgeMargin)
    #expect(secondaryFrame.maxX <= secondary.maxX - HUDToastController.defaultEdgeMargin)

    await MainActor.run {
        HUDToastController.shared.show(message: "Copied text", symbol: "doc.on.doc", duration: 0.1)
        HUDToastController.shared.dismiss()
    }
}

@Test func guardExpandedToolbarHeightClampsCleanlyOnPrimaryAndNegativeOriginScreens() {
    let expandedSize = CGSize(width: 720, height: 82)

    // Primary screen near bottom edge -> flips cleanly above anchor
    let primary = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let lowAnchor = CGRect(x: 400, y: 60, width: 320, height: 200)
    let primaryFrame = FloatingToolbarPanel.computeAnchoredFrame(
        panelSize: expandedSize,
        anchorGlobalRect: lowAnchor,
        screenVisibleFrame: primary
    )
    #expect(primaryFrame.height == 82)
    #expect(primaryFrame.minY == lowAnchor.maxY + FloatingToolbarPanel.defaultAnchorGap)
    #expect(primaryFrame.minX >= primary.minX + FloatingToolbarPanel.screenEdgeMargin)
    #expect(primaryFrame.maxX <= primary.maxX - FloatingToolbarPanel.screenEdgeMargin)
    #expect(primaryFrame.maxY <= primary.maxY - FloatingToolbarPanel.screenEdgeMargin)

    // Negative-origin left secondary display near far-left bottom corner
    let secondary = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
    let secondaryAnchor = CGRect(x: -1900, y: 30, width: 100, height: 120)
    let secondaryFrame = FloatingToolbarPanel.computeAnchoredFrame(
        panelSize: expandedSize,
        anchorGlobalRect: secondaryAnchor,
        screenVisibleFrame: secondary
    )
    #expect(secondaryFrame.size == expandedSize)
    #expect(secondaryFrame.minX == secondary.minX + FloatingToolbarPanel.screenEdgeMargin)
    #expect(secondaryFrame.minY == secondaryAnchor.maxY + FloatingToolbarPanel.defaultAnchorGap)
    #expect(secondaryFrame.maxY <= secondary.maxY - FloatingToolbarPanel.screenEdgeMargin)
}

// MARK: - 6. Fail-Closed Redaction Scan Failure Guard, Tiled Tall Layers & Scroll Capture Toolbar Entry

@MainActor
@Test func failedRedactionScanTriggersHighRiskGuardRetryAndTiledBaseLayersActivateForTallImages() async throws {
    struct SimulatedScanFailure: Error {}

    let scanAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)

    let tallStore = makeSolidBackingStore(width: 400, height: 5000, scaleFactor: 2.0)
    let tallDoc = CanvasDocument(baseImageSize: tallStore.pixelSize, baseScaleFactor: tallStore.scaleFactor)
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 200, height: 2500),
        backingStore: tallStore,
        document: tallDoc,
        mode: .captureSelection,
        allowsScrollCapture: true,
        redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
        redactionScanner: { _, _ in
            let attempt: Int = scanAttempts.withLock { count in
                count += 1
                return count
            }
            if attempt == 1 {
                throw SimulatedScanFailure()
            }
            return []
        },
        autoStartRedactionScan: true
    )
    let delegate = RecordingSmartCanvasDelegate()
    canvas.delegate = delegate

    // Tall image (> 4096 px) splits into 2 vertical GPU tile sublayers (4096 + 904).
    #expect(canvas.baseTileLayerCountForTesting == 2)
    #expect(canvas.toolbarState.allowsScrollCapture == true)

    // Verify toolbar shows Scroll Capture button strictly when allowsScrollCapture is enabled.
    let toolbarWithScroll = FloatingToolbarContentView(initialState: canvas.toolbarState)
    #expect(toolbarWithScroll.isScrollCaptureButtonVisible == true)
    let toolbarWithoutScroll = FloatingToolbarContentView(
        initialState: AnnotationToolbarState(mode: .captureSelection, allowsScrollCapture: false)
    )
    #expect(toolbarWithoutScroll.isScrollCaptureButtonVisible == false)

    // Wait briefly for initial failing background scan task to finish.
    for _ in 0..<40 where canvas.isScanningRedactions {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(canvas.didRedactionScanFail == true)
    #expect(canvas.toolbarState.didRedactionScanFail == true)

    // Attempting copy while scan failed MUST fail closed and surface scanFailed guard prompt.
    canvas.requestGuardedCopy()
    #expect(delegate.copyCount == 0)
    #expect(
        canvas.toolbarState.highRiskGuardPrompt
            == HighRiskGuardPrompt(uncoveredHighRiskCount: 0, pendingAction: .copy, reason: .scanFailed)
    )

    // Confirming primary guard button retries the scan instead of silently copying unverified pixels.
    canvas.confirmRedactAndProceed()
    #expect(delegate.copyCount == 0)
    for _ in 0..<40 where canvas.isScanningRedactions {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(canvas.didRedactionScanFail == false)
    #expect(canvas.toolbarState.highRiskGuardPrompt == nil)

    // Once retry succeeds with 0 uncovered high-risk secrets, copy proceeds cleanly.
    canvas.requestGuardedCopy()
    #expect(delegate.copyCount == 1)

    canvas.teardown()
}

@MainActor
@Test func failClosedScanStateMachineBlocksCopyAndSaveAcrossPendingFailedRetryAndCancelledScenarios() async throws {
    struct SimulatedBandFailure: Error {}

    final class ControlledScanner: @unchecked Sendable {
        enum Mode {
            case suspend
            case fail
            case succeed([RedactionCandidate])
        }

        private let lock = OSAllocatedUnfairLock<(mode: Mode, waiters: [CheckedContinuation<[RedactionCandidate], Error>])>(
            initialState: (.suspend, [])
        )

        func setMode(_ mode: Mode) {
            lock.withLock { $0.mode = mode }
        }

        func scan() async throws -> [RedactionCandidate] {
            let currentMode = lock.withLock { $0.mode }
            switch currentMode {
            case .fail:
                throw SimulatedBandFailure()
            case .succeed(let candidates):
                return candidates
            case .suspend:
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        lock.withLock { $0.waiters.append(continuation) }
                    }
                } onCancel: {
                    let waiters = lock.withLock { state -> [CheckedContinuation<[RedactionCandidate], Error>] in
                        let w = state.waiters
                        state.waiters.removeAll()
                        return w
                    }
                    for waiter in waiters {
                        waiter.resume(throwing: CancellationError())
                    }
                }
            }
        }
    }

    let scanner = ControlledScanner()
    let store = makeSolidBackingStore(width: 400, height: 300, scaleFactor: 2.0)

    // Seed with a stale prior candidate AND an unverified/pending scan state to verify
    // stale candidates NEVER downgrade `.pending` / `.failed` / `.cancelled` guards.
    let staleCandidate = makeCandidate(
        ruleID: "github-token",
        label: "GitHub Token",
        matchedText: "\("ghp_")StaleCandidate1234567890abcd",
        pixelRect: CGRect(x: 20, y: 20, width: 160, height: 24),
        severity: .high
    )
    let doc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: store.scaleFactor,
        redactionCandidates: [staleCandidate],
        redactionScanState: .unverified
    )

    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 200, height: 150),
        backingStore: store,
        document: doc,
        mode: .captureSelection,
        redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
        redactionScanner: { _, _ in
            try await scanner.scan()
        },
        autoStartRedactionScan: true
    )
    let delegate = RecordingSmartCanvasDelegate()
    canvas.delegate = delegate

    // 1. In-flight initial scan (e.g., second tile suspended): copy, save, Return, Shift+Return ALL blocked.
    #expect(canvas.isScanningRedactions == true)
    #expect(canvas.redactionScanState.isPending == true)
    canvas.requestGuardedCopy()
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanPending)
    canvas.confirmRedactAndProceed()
    canvas.confirmProceedWithoutRedacting() // Shift+Return must NOT bypass pending scan
    canvas.requestGuardedSave()
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanPending)
    canvas.confirmProceedWithoutRedacting()
    #expect(delegate.copyCount == 0)
    #expect(delegate.saveCount == 0)

    // 2. Scan cancelled: copy, save, and Shift+Return ALL blocked (must NOT downgrade to stale candidates).
    canvas.cancelBackgroundRedactionScan()
    #expect(canvas.redactionScanState.isCancelled == true)
    canvas.requestGuardedCopy()
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanCancelled)
    canvas.confirmProceedWithoutRedacting()
    canvas.requestGuardedSave()
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanCancelled)
    canvas.confirmProceedWithoutRedacting()
    #expect(delegate.copyCount == 0)
    #expect(delegate.saveCount == 0)

    // 3. Scan fails (with stale prior high-risk candidate still present): MUST surface `.scanFailed`
    // and strictly block copy, save, and Shift+Return.
    scanner.setMode(.fail)
    canvas.startBackgroundRedactionScan()
    for _ in 0..<40 where canvas.isScanningRedactions {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(canvas.redactionScanState.isFailed == true)
    canvas.requestGuardedCopy()
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanFailed)
    canvas.confirmProceedWithoutRedacting()
    canvas.requestGuardedSave()
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanFailed)
    canvas.confirmProceedWithoutRedacting()
    #expect(delegate.copyCount == 0)
    #expect(delegate.saveCount == 0)

    // 4. Retry in progress (suspended again): copy, save, and Shift+Return remain strictly blocked.
    scanner.setMode(.suspend)
    canvas.confirmRedactAndProceed() // Triggers retry scan -> `.pending`
    #expect(canvas.redactionScanState.isPending == true)
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanPending)
    canvas.requestGuardedCopy()
    canvas.confirmProceedWithoutRedacting()
    canvas.requestGuardedSave()
    canvas.confirmProceedWithoutRedacting()
    #expect(delegate.copyCount == 0)
    #expect(delegate.saveCount == 0)

    // 5. Final retry succeeds cleanly with 0 high-risk secrets -> copy & save now allowed!
    scanner.setMode(.succeed([]))
    canvas.startBackgroundRedactionScan()
    for _ in 0..<40 where canvas.isScanningRedactions {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(canvas.redactionScanState.isVerifiedSucceeded(forDocumentID: canvas.document.id) == true)
    canvas.requestGuardedCopy()
    canvas.requestGuardedSave()
    #expect(delegate.copyCount == 1)
    #expect(delegate.saveCount == 1)

    canvas.teardown()
}

@MainActor
@Test func scrollCoordinatorOverloadDropAlertBypassesThrottleAndRemainsStickyDuringHighFrequencyUpdates() {
    let virtualClock = OSAllocatedUnfairLock<CFAbsoluteTime>(initialState: 100.0)
    let coordinator = ScrollCaptureCoordinator(
        limits: .default,
        nowProvider: { virtualClock.withLock { $0 } }
    )

    var observedAlerts: [ScrollCaptureHUDAlert] = []
    coordinator.onChromeUpdatedForTesting = { _, alert in
        observedAlerts.append(alert)
    }

    let initialProgress = ScrollStitchProgress(
        widthPx: 800,
        totalHeightPx: 600,
        maxHeightPx: 16_384,
        framesAccepted: 1,
        topStickyPx: 0,
        bottomStickyPx: 0,
        reachedLimit: false,
        isNearLimit: false
    )
    let token = coordinator.beginTestingCaptureSession(initialProgress: initialProgress)

    // 1. Regular append at t = 100.000 updates HUD and arms the 50 ms throttle window.
    let progress2 = ScrollStitchProgress(
        widthPx: 800,
        totalHeightPx: 720,
        maxHeightPx: 16_384,
        framesAccepted: 2,
        topStickyPx: 0,
        bottomStickyPx: 0,
        reachedLimit: false,
        isNearLimit: false
    )
    coordinator.handleFrameOutcome(
        .appended(deltaY: 120, totalHeightPx: 720, reachedLimit: false),
        progress: progress2,
        token: token
    )
    #expect(observedAlerts == [.none])

    // 2. Backpressure drop arrives ONLY 10 ms later (deep inside the 50 ms regular throttle window):
    //    MUST bypass throttle and immediately emit `.tooFast`!
    virtualClock.withLock { $0 = 100.010 }
    coordinator.handleBackpressureOverload(token: token)
    #expect(observedAlerts == [.none, .tooFast])

    // 3. Subsequent normal append at t = 100.080 (past 50 ms throttle, still inside sticky window):
    //    MUST keep `.tooFast` sticky rather than immediately clearing it back to `.none`.
    virtualClock.withLock { $0 = 100.080 }
    let progress3 = ScrollStitchProgress(
        widthPx: 800,
        totalHeightPx: 840,
        maxHeightPx: 16_384,
        framesAccepted: 3,
        topStickyPx: 0,
        bottomStickyPx: 0,
        reachedLimit: false,
        isNearLimit: false
    )
    coordinator.handleFrameOutcome(
        .appended(deltaY: 120, totalHeightPx: 840, reachedLimit: false),
        progress: progress3,
        token: token
    )
    #expect(observedAlerts == [.none, .tooFast, .tooFast])

    // 4. Once sticky window expires (t = 101.500), regular append cleanly clears alert to `.none`.
    virtualClock.withLock { $0 = 101.500 }
    coordinator.handleFrameOutcome(
        .appended(deltaY: 120, totalHeightPx: 960, reachedLimit: false),
        progress: progress3,
        token: token
    )
    #expect(observedAlerts == [.none, .tooFast, .tooFast, .none])

    coordinator.cancelActiveSession(restorePreviousApp: false)
}

@MainActor
@Test func uiFeedbackRuntimeDefaultsToSilentHeadlessUnderTestHarnessAndRecordsInjectedBeepCount() {
    #expect(UIFeedbackRuntime.isRunningUnderTestHarness == true)

    // Verify default test-harness window presentation does not flash windows onto the desktop.
    let probeWindow = NSWindow(
        contentRect: CGRect(x: 20, y: 20, width: 120, height: 80),
        styleMask: [.borderless],
        backing: .buffered,
        defer: true
    )
    probeWindow.isReleasedWhenClosed = false
    let beforePresentations = UIFeedbackRuntime.totalWindowPresentationCount
    UIFeedbackRuntime.orderFrontRegardless(probeWindow)
    UIFeedbackRuntime.makeKeyAndOrderFront(probeWindow)
    #expect(UIFeedbackRuntime.totalWindowPresentationCount >= beforePresentations + 2)
    #expect(probeWindow.isVisible == false)
    probeWindow.close()

    // Verify AnnotationCanvasView routes alert beeps through injectable feedbackBeep deterministically.
    var beepCount = 0
    let backing = makeSolidBackingStore(width: 240, height: 160)
    let doc = CanvasDocument(baseImageSize: backing.pixelSize, baseScaleFactor: backing.scaleFactor)
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 80),
        backingStore: backing,
        document: doc,
        mode: .captureSelection,
        redactionConfigProvider: { RedactionConfig(defaultStyle: .smartFill, enableHighRiskCopyGuard: true) },
        redactionScanner: { _, _ in
            try await Task.sleep(for: .seconds(60))
            return []
        },
        feedbackBeep: { beepCount += 1 },
        autoStartRedactionScan: true
    )

    canvas.requestGuardedCopy()
    #expect(canvas.toolbarState.highRiskGuardPrompt?.reason == .scanPending)
    canvas.confirmRedactAndProceed()
    canvas.confirmProceedWithoutRedacting()
    #expect(beepCount == 2)
    canvas.teardown()
}

@MainActor
@Test func uiFeedbackRuntimeRequiresLoadedTestHostEvidenceAndIgnoresBareInheritedEnvVars() {
    // Production SnapSealSession with NO loaded test frameworks/bundles/images MUST use live
    // presentation and alert audio even if the shell/parent environment carried XCTest* variables.
    let shouldSilenceProduction = UIFeedbackRuntime.shouldUseSilentHeadlessByDefault(
        processName: "SnapSealSession",
        hasXCTestCaseClass: false,
        loadedBundlePaths: ["/Applications/SnapSeal.app"],
        loadedImagePaths: [
            "/Applications/SnapSeal.app/Contents/Helpers/SnapSealSession",
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"
        ]
    )
    #expect(shouldSilenceProduction == false)

    // Genuine test host evidence (loaded XCTestCase, .xctest bundle, or Testing.framework image) enables silent mode.
    #expect(
        UIFeedbackRuntime.shouldUseSilentHeadlessByDefault(
            processName: "SnapSealSession",
            hasXCTestCaseClass: true,
            loadedBundlePaths: [],
            loadedImagePaths: []
        ) == true
    )
    #expect(
        UIFeedbackRuntime.shouldUseSilentHeadlessByDefault(
            processName: "swiftpm-testing-helper",
            hasXCTestCaseClass: false,
            loadedBundlePaths: [],
            loadedImagePaths: []
        ) == true
    )
    #expect(
        UIFeedbackRuntime.shouldUseSilentHeadlessByDefault(
            processName: "custom-runner",
            hasXCTestCaseClass: false,
            loadedBundlePaths: ["/tmp/CanvasRenderTests.xctest"],
            loadedImagePaths: []
        ) == true
    )
    #expect(
        UIFeedbackRuntime.shouldUseSilentHeadlessByDefault(
            processName: "custom-runner",
            hasXCTestCaseClass: false,
            loadedBundlePaths: [],
            loadedImagePaths: ["/Library/Frameworks/Testing.framework/Versions/A/Testing"]
        ) == true
    )
}
