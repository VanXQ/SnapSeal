import AppKit
import CanvasModel
import CoreGraphics
import Foundation
import Testing
@testable import CanvasRender

private func makeSolidBackingStore(
    width: Int = 200,
    height: Int = 160,
    scaleFactor: CGFloat = 2.0,
    rgba: (UInt8, UInt8, UInt8, UInt8) = (0xF0, 0xF0, 0xF0, 0xFF)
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

@MainActor
private final class RecordingCanvasDelegate: AnnotationCanvasViewDelegate {
    var updatedDocuments: [CanvasDocument] = []
    var toolbarStates: [AnnotationToolbarState] = []
    var copyCount = 0
    var saveCount = 0
    var pinCount = 0
    var finishCount = 0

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

// MARK: - FloatingToolbarPanel Anchored Positioning Tests

@Test func toolbarAnchorsCenteredBelowAnchorWhenSpaceIsAvailable() {
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let anchor = CGRect(x: 500, y: 300, width: 400, height: 240)
    let panelSize = CGSize(width: 600, height: 40)

    let frame = FloatingToolbarPanel.computeAnchoredFrame(
        panelSize: panelSize,
        anchorGlobalRect: anchor,
        screenVisibleFrame: screen
    )

    // Centered horizontally under anchor (midX = 700 -> x = 400) and 10pt below minY = 300 -> y = 250
    #expect(frame == CGRect(x: 400, y: 250, width: 600, height: 40))
}

@Test func toolbarFlipsAboveAnchorWhenBottomWouldClipVisibleScreen() {
    let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let anchor = CGRect(x: 400, y: 40, width: 300, height: 200)
    let panelSize = CGSize(width: 500, height: 40)

    let frame = FloatingToolbarPanel.computeAnchoredFrame(
        panelSize: panelSize,
        anchorGlobalRect: anchor,
        screenVisibleFrame: screen
    )

    // belowY = 40 - 10 - 40 = -10 < 25 + 8 -> flips to anchor.maxY + 10 = 250
    #expect(frame.origin.y == 250)
    #expect(frame.origin.x == 300)
    #expect(frame.size == panelSize)
}

@Test func toolbarClampsHorizontallyOnNegativeOriginSecondaryDisplay() {
    let leftDisplay = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
    let panelSize = CGSize(width: 640, height: 40)

    // Anchor near far-left edge of negative-origin secondary monitor
    let leftEdgeAnchor = CGRect(x: -1900, y: 400, width: 80, height: 120)
    let leftFrame = FloatingToolbarPanel.computeAnchoredFrame(
        panelSize: panelSize,
        anchorGlobalRect: leftEdgeAnchor,
        screenVisibleFrame: leftDisplay
    )
    #expect(leftFrame.minX == leftDisplay.minX + FloatingToolbarPanel.screenEdgeMargin)
    #expect(leftFrame.minY == 400 - FloatingToolbarPanel.defaultAnchorGap - panelSize.height)

    // Anchor near right edge (x = -40) of negative-origin secondary monitor
    let rightEdgeAnchor = CGRect(x: -80, y: 400, width: 80, height: 120)
    let rightFrame = FloatingToolbarPanel.computeAnchoredFrame(
        panelSize: panelSize,
        anchorGlobalRect: rightEdgeAnchor,
        screenVisibleFrame: leftDisplay
    )
    #expect(rightFrame.maxX == leftDisplay.maxX - FloatingToolbarPanel.screenEdgeMargin)
    #expect(rightFrame.minX >= leftDisplay.minX)
}

@Test func toolbarStaysInsideScreenWhenAnchorCoversEntireVisibleFrame() {
    let screen = CGRect(x: 0, y: 40, width: 1280, height: 760)
    let fullScreenAnchor = screen
    let panelSize = CGSize(width: 600, height: 40)

    let frame = FloatingToolbarPanel.computeAnchoredFrame(
        panelSize: panelSize,
        anchorGlobalRect: fullScreenAnchor,
        screenVisibleFrame: screen
    )

    #expect(frame.minX >= screen.minX + FloatingToolbarPanel.screenEdgeMargin)
    #expect(frame.maxX <= screen.maxX - FloatingToolbarPanel.screenEdgeMargin)
    #expect(frame.minY >= screen.minY + FloatingToolbarPanel.screenEdgeMargin)
    #expect(frame.maxY <= screen.maxY - FloatingToolbarPanel.screenEdgeMargin)
}

// MARK: - AnnotationCanvasView Headless State & Style Sync Tests

@MainActor
@Test func canvasStyleMutationsSyncSelectedRectangleAndSupportUndoRedo() {
    let store = makeSolidBackingStore(width: 200, height: 160, scaleFactor: 2.0)
    let rectItem = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 20, y: 20, width: 80, height: 60), cornerRadius: 0),
        style: AnnotationStyle(strokeColor: .accentRed, lineWidth: 4.0, filled: false)
    )
    let doc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: store.scaleFactor,
        items: [rectItem],
        selectedItemID: rectItem.id
    )
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 100, height: 80),
        backingStore: store,
        document: doc,
        mode: .captureSelection
    )
    let delegate = RecordingCanvasDelegate()
    canvas.delegate = delegate

    #expect(!canvas.canUndo)
    #expect(!canvas.canRedo)
    #expect(canvas.toolbarState.strokeColor == .accentRed)
    #expect(!canvas.toolbarState.filled)

    canvas.setColor(.accentBlue)
    #expect(canvas.document.items[0].style.strokeColor == .accentBlue)
    #expect(canvas.toolbarState.strokeColor == .accentBlue)
    #expect(canvas.canUndo)

    canvas.setLineWidth(7.0)
    #expect(canvas.document.items[0].style.lineWidth == 7.0)
    #expect(canvas.toolbarState.lineWidth == 7.0)

    canvas.toggleFilled()
    #expect(canvas.document.items[0].style.filled == true)
    #expect(canvas.toolbarState.filled == true)

    // Undo fill -> lineWidth -> color
    canvas.undo()
    #expect(canvas.document.items[0].style.filled == false)
    #expect(canvas.canRedo)

    canvas.undo()
    #expect(canvas.document.items[0].style.lineWidth == 4.0)

    canvas.undo()
    #expect(canvas.document.items[0].style.strokeColor == .accentRed)
    #expect(!canvas.canUndo)

    // Redo color
    canvas.redo()
    #expect(canvas.document.items[0].style.strokeColor == .accentBlue)
    #expect(delegate.updatedDocuments.count >= 4)

    canvas.teardown()
    #expect(canvas.delegate == nil)
}

@MainActor
@Test func canvasStyleMutationsSyncHighlighterWidthTextCapsuleAndRedactionStyle() {
    let store = makeSolidBackingStore(width: 240, height: 180, scaleFactor: 2.0)

    // 1. Highlighter width syncs payload.width via unified formula max(12, width * 4) * scaleFactor
    let highlighter = AnnotationItem(
        payload: .highlighter(points: [CGPoint(x: 10, y: 20), CGPoint(x: 120, y: 20)], width: 32),
        style: AnnotationStyle(strokeColor: .accentYellow, lineWidth: 4.0, filled: false)
    )
    let hlDoc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: 2.0,
        items: [highlighter],
        selectedItemID: highlighter.id
    )
    let hlCanvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: hlDoc,
        mode: .pinEditing
    )
    hlCanvas.setLineWidth(7.0)
    if case .highlighter(_, let width) = hlCanvas.document.items[0].payload {
        #expect(width == 56.0)
    } else {
        Issue.record("Expected highlighter payload")
    }
    #expect(hlCanvas.document.items[0].style.lineWidth == 7.0)
    hlCanvas.teardown()

    // 2. Text capsule toggle updates selected text item
    let textItem = AnnotationItem(
        payload: .text(origin: CGPoint(x: 20, y: 20), content: "Hello", fontSize: 36, capsuleBackground: false),
        style: .defaultAnnotation
    )
    let textDoc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: 2.0,
        items: [textItem],
        selectedItemID: textItem.id
    )
    let textCanvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: textDoc,
        mode: .pinEditing
    )
    textCanvas.toggleTextCapsule()
    if case .text(_, _, _, let capsule) = textCanvas.document.items[0].payload {
        #expect(capsule == true)
    } else {
        Issue.record("Expected text payload")
    }
    #expect(textCanvas.toolbarState.textCapsuleBackground == true)
    textCanvas.teardown()

    // 3. Redaction style updates selected redaction item
    let redaction = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 20, y: 20, width: 80, height: 40),
            style: .smartFill,
            source: .manual,
            severity: .user
        ),
        style: .defaultAnnotation
    )
    let redactionDoc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: 2.0,
        items: [redaction],
        selectedItemID: redaction.id
    )
    let redactionCanvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: redactionDoc,
        mode: .captureSelection
    )
    redactionCanvas.setRedactionStyle(.pixelate)
    if case .redaction(_, let style, _, _) = redactionCanvas.document.items[0].payload {
        #expect(style == .pixelate)
    } else {
        Issue.record("Expected redaction payload")
    }
    #expect(redactionCanvas.toolbarState.redactionStyle == .pixelate)
    redactionCanvas.teardown()
}

@MainActor
@Test func canvasDeleteSelectedItemRenumbersStepBadgesAndUndoRestores() throws {
    let store = makeSolidBackingStore(width: 240, height: 180, scaleFactor: 2.0)
    var doc = CanvasDocument(baseImageSize: store.pixelSize, baseScaleFactor: 2.0)
    doc.appendStepBadge(center: CGPoint(x: 40, y: 40), style: .defaultAnnotation)
    let middleBadge = doc.appendStepBadge(center: CGPoint(x: 100, y: 40), style: .defaultAnnotation)
    doc.appendStepBadge(center: CGPoint(x: 160, y: 40), style: .defaultAnnotation)
    doc.selectedItemID = middleBadge.id

    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: doc,
        mode: .pinEditing
    )

    canvas.deleteSelectedItem()
    #expect(canvas.document.selectedItemID == nil)
    #expect(canvas.document.stepBadgeNumbers() == [1, 2])
    #expect(canvas.canUndo)

    canvas.undo()
    #expect(canvas.document.stepBadgeNumbers() == [1, 2, 3])
    #expect(canvas.document.selectedItemID == middleBadge.id)

    let composited = try canvas.compositedBackingStore()
    #expect(composited.pixelSize == store.pixelSize)
    #expect(composited !== store)
    canvas.teardown()
}

@MainActor
@Test func canvasKeyboardShortcutsDispatchToolsAndModeSpecificActions() throws {
    let store = makeSolidBackingStore(width: 200, height: 160, scaleFactor: 2.0)
    let docID = UUID()
    let emptyDoc = CanvasDocument(
        id: docID,
        baseImageSize: store.pixelSize,
        baseScaleFactor: 2.0,
        redactionScanState: .succeeded(documentID: docID, generation: 1)
    )

    // Capture selection mode: 1-9 (including 8 toggle), Return -> copy, T -> pin, ⌘S -> save, Esc -> finish
    let captureCanvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 100, height: 80),
        backingStore: store,
        document: emptyDoc,
        mode: .captureSelection
    )
    let captureDelegate = RecordingCanvasDelegate()
    captureCanvas.delegate = captureDelegate

    captureCanvas.keyDown(with: try makeKeyEvent(characters: "8", keyCode: 28))
    #expect(captureCanvas.toolbarState.activeTool == .spotlight)
    captureCanvas.keyDown(with: try makeKeyEvent(characters: "8", keyCode: 28))
    #expect(captureCanvas.toolbarState.activeTool == .loupe)
    captureCanvas.keyDown(with: try makeKeyEvent(characters: "4", keyCode: 21))
    #expect(captureCanvas.toolbarState.activeTool == .arrow)

    captureCanvas.keyDown(with: try makeKeyEvent(characters: "\r", keyCode: 36))
    #expect(captureDelegate.copyCount == 1)
    captureCanvas.keyDown(with: try makeKeyEvent(characters: "t", keyCode: 17))
    #expect(captureDelegate.pinCount == 1)
    captureCanvas.keyDown(with: try makeKeyEvent(characters: "s", keyCode: 1, modifiers: .command))
    #expect(captureDelegate.saveCount == 1)
    captureCanvas.keyDown(with: try makeKeyEvent(characters: "\u{1B}", keyCode: 53))
    #expect(captureDelegate.finishCount == 1)
    captureCanvas.teardown()

    // Pin editing mode: Return and E -> finish, ⌘C -> copy
    let pinCanvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 100, height: 80),
        backingStore: store,
        document: emptyDoc,
        mode: .pinEditing
    )
    let pinDelegate = RecordingCanvasDelegate()
    pinCanvas.delegate = pinDelegate

    pinCanvas.keyDown(with: try makeKeyEvent(characters: "\r", keyCode: 36))
    #expect(pinDelegate.finishCount == 1)
    #expect(pinDelegate.copyCount == 0)

    pinCanvas.keyDown(with: try makeKeyEvent(characters: "e", keyCode: 14))
    #expect(pinDelegate.finishCount == 2)

    pinCanvas.keyDown(with: try makeKeyEvent(characters: "c", keyCode: 8, modifiers: .command))
    #expect(pinDelegate.copyCount == 1)
    pinCanvas.teardown()
}

@Test func toolbarWindowLevelSitsOneAboveHostWindowLevel() {
    #expect(
        FloatingToolbarPanel.windowLevel(for: .captureSelection).rawValue
            == NSWindow.Level.screenSaver.rawValue + 1
    )
    #expect(
        FloatingToolbarPanel.windowLevel(for: .pinEditing).rawValue
            == NSWindow.Level.floating.rawValue + 1
    )
}

@MainActor
@Test func canvasSelectModeExposesSelectedPayloadKindForContextualToolbar() {
    let store = makeSolidBackingStore(width: 240, height: 180, scaleFactor: 2.0)
    let redaction = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 20, y: 20, width: 80, height: 40),
            style: .smartFill,
            source: .manual,
            severity: .user
        ),
        style: .defaultAnnotation
    )
    let textItem = AnnotationItem(
        payload: .text(origin: CGPoint(x: 20, y: 80), content: "Note", fontSize: 36, capsuleBackground: false),
        style: .defaultAnnotation
    )
    let doc = CanvasDocument(
        baseImageSize: store.pixelSize,
        baseScaleFactor: 2.0,
        items: [redaction, textItem],
        selectedItemID: redaction.id
    )
    let canvas = AnnotationCanvasView(
        frame: CGRect(x: 0, y: 0, width: 120, height: 90),
        backingStore: store,
        document: doc,
        mode: .pinEditing
    )

    // Non-empty document starts in .select with selectedPayloadKind matching the selected redaction.
    #expect(canvas.toolbarState.activeTool == .select)
    #expect(canvas.toolbarState.selectedPayloadKind == .redaction)

    // Switching to an explicit drawing tool clears selectedPayloadKind so the active tool drives contextual UI.
    canvas.selectTool(.rectangle)
    #expect(canvas.toolbarState.selectedPayloadKind == nil)

    // Returning to .select exposes selectedPayloadKind again.
    canvas.selectTool(.select)
    #expect(canvas.toolbarState.selectedPayloadKind == .redaction)

    // Deleting selected item clears selectedPayloadKind; undo restores it.
    canvas.deleteSelectedItem()
    #expect(canvas.toolbarState.selectedPayloadKind == nil)

    canvas.undo()
    #expect(canvas.toolbarState.selectedPayloadKind == .redaction)
    canvas.teardown()
}

// MARK: - Pure AppKit Toolbar & HUD Content Sizing Tests

@MainActor
@Test func pureAppKitToolbarTogglesContextualControlsAndResizesForHighRiskGuard() {
    var state = AnnotationToolbarState(
        activeTool: .arrow,
        mode: .captureSelection
    )
    let toolbarView = FloatingToolbarContentView(initialState: state)

    // Base captureSelection mode: Pin shown, Done hidden, no contextual controls, no guard row
    #expect(toolbarView.isPinButtonVisible)
    #expect(!toolbarView.isDoneButtonVisible)
    #expect(!toolbarView.isFillToggleVisible)
    #expect(!toolbarView.isCapsuleToggleVisible)
    #expect(!toolbarView.isRedactionStylePickerVisible)
    #expect(!toolbarView.isHighRiskGuardVisible)
    #expect(!toolbarView.isUndoEnabled)
    #expect(!toolbarView.isRedoEnabled)

    let arrowSize = toolbarView.computeFittingSize()
    #expect(arrowSize.width > 400)
    #expect(arrowSize.height >= 34 && arrowSize.height <= 46)

    // Rectangle shows fill toggle
    state.activeTool = .rectangle
    toolbarView.apply(state: state)
    #expect(toolbarView.isFillToggleVisible)
    #expect(!toolbarView.isCapsuleToggleVisible)
    #expect(!toolbarView.isRedactionStylePickerVisible)

    // Text shows capsule toggle
    state.activeTool = .text
    toolbarView.apply(state: state)
    #expect(!toolbarView.isFillToggleVisible)
    #expect(toolbarView.isCapsuleToggleVisible)
    #expect(!toolbarView.isRedactionStylePickerVisible)

    // Redaction shows 3-pill style picker and widens the toolbar
    state.activeTool = .redaction
    toolbarView.apply(state: state)
    #expect(!toolbarView.isFillToggleVisible)
    #expect(!toolbarView.isCapsuleToggleVisible)
    #expect(toolbarView.isRedactionStylePickerVisible)
    let redactionSize = toolbarView.computeFittingSize()
    #expect(redactionSize.width > arrowSize.width)

    // Pin editing mode swaps Pin -> Done
    state.mode = .pinEditing
    state.canUndo = true
    state.canRedo = true
    toolbarView.apply(state: state)
    #expect(!toolbarView.isPinButtonVisible)
    #expect(toolbarView.isDoneButtonVisible)
    #expect(toolbarView.isUndoEnabled)
    #expect(toolbarView.isRedoEnabled)

    // High-risk guard prompt expands toolbar vertically and collapses cleanly when dismissed
    state.highRiskGuardPrompt = HighRiskGuardPrompt(uncoveredHighRiskCount: 2, pendingAction: .copy)
    toolbarView.apply(state: state)
    #expect(toolbarView.isHighRiskGuardVisible)
    let guardSize = toolbarView.computeFittingSize()
    #expect(guardSize.height > redactionSize.height + 16)

    state.highRiskGuardPrompt = nil
    toolbarView.apply(state: state)
    #expect(!toolbarView.isHighRiskGuardVisible)
    let collapsedSize = toolbarView.computeFittingSize()
    #expect(collapsedSize.height == redactionSize.height)

    // Spotlight/Loupe button click dispatches shortcut digit 8 toggle
    var selectedTools: [AnnotationTool] = []
    toolbarView.onSelectTool = { selectedTools.append($0) }
    state.activeTool = .spotlight
    toolbarView.apply(state: state)
    toolbarView.simulateSpotlightLoupeClick()
    #expect(selectedTools == [.loupe])

    // First-mouse behavior works without activating panel
    let button = FirstMouseToolbarButton(frame: NSRect(x: 0, y: 0, width: 26, height: 26))
    #expect(button.acceptsFirstMouse(for: nil))
}

@MainActor
@Test func pureAppKitHUDToastContentSizesCleanlyWithAndWithoutSymbol() {
    let toastView = HUDToastContentView(frame: .zero)

    toastView.update(message: "Copied", symbol: nil)
    #expect(!toastView.isIconVisible)
    #expect(toastView.displayedMessage == "Copied")
    let shortNoIcon = toastView.computeFittingSize()
    #expect(shortNoIcon.width >= 50)
    #expect(shortNoIcon.height >= 28 && shortNoIcon.height <= 44)

    toastView.update(message: "Copied", symbol: "doc.on.doc")
    #expect(toastView.isIconVisible)
    let shortWithIcon = toastView.computeFittingSize()
    #expect(shortWithIcon.width > shortNoIcon.width)

    toastView.update(message: "Detected 3 sensitive credentials — redacted safely", symbol: "lock.shield.fill")
    let longWithIcon = toastView.computeFittingSize()
    #expect(longWithIcon.width > shortWithIcon.width + 80)
    #expect(abs(longWithIcon.height - shortWithIcon.height) <= 2)
}
