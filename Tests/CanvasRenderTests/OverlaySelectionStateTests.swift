import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import RedactionCore
import Testing
@testable import CanvasRender

@Test func clickOnHoveredWindowLocksSelectionWhileDragSwitchesToFreeform() {
    let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var state = OverlaySelectionState(displayBounds: display)
    #expect(state.phase == .hovering)
    #expect(state.granularity == .window)
    #expect(state.selectionRect == nil)

    let hoveredWindow = CGRect(x: 100, y: 120, width: 400, height: 300)
    state.updateHover(point: CGPoint(x: 200, y: 200), snappedRect: hoveredWindow)
    #expect(state.hoveredRect == hoveredWindow)
    #expect(state.activeHighlightRect == hoveredWindow)

    // Single click (< 4 pt drag) locks hovered window
    state.beginPointerDown(at: CGPoint(x: 200, y: 200))
    #expect(state.phase == .draggingFreeform)
    #expect(state.activeHighlightRect == hoveredWindow)
    state.continuePointerDrag(to: CGPoint(x: 202, y: 201))
    state.endPointerUp(at: CGPoint(x: 202, y: 201))
    #expect(state.phase == .selected)
    #expect(state.selectionRect == hoveredWindow)
    #expect(state.activeHighlightRect == hoveredWindow)

    // Fresh state: click-drag (>= 4 pt) switches to freeform box
    var dragState = OverlaySelectionState(displayBounds: display)
    dragState.updateHover(point: CGPoint(x: 200, y: 200), snappedRect: hoveredWindow)
    dragState.beginPointerDown(at: CGPoint(x: 200, y: 200))
    dragState.continuePointerDrag(to: CGPoint(x: 340, y: 310))
    #expect(dragState.phase == .draggingFreeform)
    #expect(dragState.selectionRect == CGRect(x: 200, y: 200, width: 140, height: 110))
    dragState.endPointerUp(at: CGPoint(x: 340, y: 310))
    #expect(dragState.phase == .selected)
    #expect(dragState.selectionRect == CGRect(x: 200, y: 200, width: 140, height: 110))

    // Dragging up-left produces standardized positive rect
    var reverseDrag = OverlaySelectionState(displayBounds: display)
    reverseDrag.beginPointerDown(at: CGPoint(x: 300, y: 300))
    reverseDrag.continuePointerDrag(to: CGPoint(x: 220, y: 240))
    reverseDrag.endPointerUp(at: CGPoint(x: 220, y: 240))
    #expect(reverseDrag.phase == .selected)
    #expect(reverseDrag.selectionRect == CGRect(x: 220, y: 240, width: 80, height: 60))
}

@Test func arrowNudgeMovesSelectionBy1Or10PointsClampedToDisplay() {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 600)
    var state = OverlaySelectionState(displayBounds: display)

    // Nudge while hovering is a no-op
    state.nudgeSelection(dx: 10, dy: 10)
    #expect(state.selectionRect == nil)
    #expect(state.phase == .hovering)

    state.setSelectedRect(CGRect(x: 10, y: 20, width: 200, height: 100))
    state.nudgeSelection(dx: 1, dy: -1)
    #expect(state.selectionRect == CGRect(x: 11, y: 19, width: 200, height: 100))

    state.nudgeSelection(dx: 10, dy: 10)
    #expect(state.selectionRect == CGRect(x: 21, y: 29, width: 200, height: 100))

    // Clamp to bottom-left origin preserving size
    state.nudgeSelection(dx: -500, dy: -500)
    #expect(state.selectionRect == CGRect(x: 0, y: 0, width: 200, height: 100))

    // Clamp to top-right boundary preserving size
    state.nudgeSelection(dx: 5000, dy: 5000)
    #expect(state.selectionRect == CGRect(x: 800, y: 500, width: 200, height: 100))

    // Non-finite nudge is ignored
    state.nudgeSelection(dx: .nan, dy: .infinity)
    #expect(state.selectionRect == CGRect(x: 800, y: 500, width: 200, height: 100))
}

@Test func handleResizeUpdatesSelectionWithoutInvertingBelowMinimum() {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let initial = CGRect(x: 100, y: 100, width: 200, height: 150)

    // Test corner handle: topLeft
    var state = OverlaySelectionState(displayBounds: display)
    state.setSelectedRect(initial)
    let topLeftCenter = state.handleCenter(for: .topLeft, in: initial)
    #expect(topLeftCenter == CGPoint(x: 100, y: 250))
    #expect(state.hitTestHandle(at: CGPoint(x: 103, y: 248)) == .topLeft)

    state.beginPointerDown(at: topLeftCenter)
    #expect(state.phase == .resizingHandle(.topLeft))
    state.continuePointerDrag(to: CGPoint(x: 140, y: 300))
    #expect(state.selectionRect == CGRect(x: 140, y: 100, width: 160, height: 200))

    // Drag past opposite corner -> clamps cleanly to 4x4 without inverting
    state.continuePointerDrag(to: CGPoint(x: 500, y: 20))
    #expect(state.selectionRect == CGRect(x: 296, y: 100, width: 4, height: 4))
    state.endPointerUp(at: CGPoint(x: 500, y: 20))
    #expect(state.phase == .selected)
    #expect(state.selectionRect == CGRect(x: 296, y: 100, width: 4, height: 4))

    // Test opposite corner handle: bottomRight dragged past topLeft
    state.setSelectedRect(initial)
    let bottomRightCenter = state.handleCenter(for: .bottomRight, in: initial)
    #expect(bottomRightCenter == CGPoint(x: 300, y: 100))
    state.beginPointerDown(at: bottomRightCenter)
    #expect(state.phase == .resizingHandle(.bottomRight))
    state.continuePointerDrag(to: CGPoint(x: 50, y: 400))
    #expect(state.selectionRect == CGRect(x: 100, y: 246, width: 4, height: 4))
    state.endPointerUp(at: CGPoint(x: 50, y: 400))
    #expect(state.phase == .selected)

    // Test edge handles: middleLeft, middleRight, topCenter, bottomCenter
    state.setSelectedRect(initial)
    state.beginPointerDown(at: state.handleCenter(for: .middleRight, in: initial))
    #expect(state.phase == .resizingHandle(.middleRight))
    state.continuePointerDrag(to: CGPoint(x: 1200, y: 175))
    #expect(state.selectionRect == CGRect(x: 100, y: 100, width: 900, height: 150))
    state.continuePointerDrag(to: CGPoint(x: 20, y: 175))
    #expect(state.selectionRect == CGRect(x: 100, y: 100, width: 4, height: 150))
    state.endPointerUp(at: CGPoint(x: 20, y: 175))

    state.setSelectedRect(initial)
    state.beginPointerDown(at: state.handleCenter(for: .bottomCenter, in: initial))
    #expect(state.phase == .resizingHandle(.bottomCenter))
    state.continuePointerDrag(to: CGPoint(x: 200, y: 500))
    #expect(state.selectionRect == CGRect(x: 100, y: 246, width: 200, height: 4))
    state.endPointerUp(at: CGPoint(x: 200, y: 500))

    state.setSelectedRect(initial)
    state.beginPointerDown(at: state.handleCenter(for: .topCenter, in: initial))
    #expect(state.phase == .resizingHandle(.topCenter))
    state.continuePointerDrag(to: CGPoint(x: 200, y: -50))
    #expect(state.selectionRect == CGRect(x: 100, y: 100, width: 200, height: 4))
    state.endPointerUp(at: CGPoint(x: 200, y: -50))

    state.setSelectedRect(initial)
    state.beginPointerDown(at: state.handleCenter(for: .middleLeft, in: initial))
    #expect(state.phase == .resizingHandle(.middleLeft))
    state.continuePointerDrag(to: CGPoint(x: 500, y: 175))
    #expect(state.selectionRect == CGRect(x: 296, y: 100, width: 4, height: 150))
    state.endPointerUp(at: CGPoint(x: 500, y: 175))

    // Verify all 8 handles are distinct and hit-testable
    state.setSelectedRect(initial)
    for handle in SelectionHandle.allCases {
        let center = state.handleCenter(for: handle, in: initial)
        #expect(state.hitTestHandle(at: center) == handle)
    }
}

@Test func movingSelectionClampsToDisplayBounds() {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 600)
    var state = OverlaySelectionState(displayBounds: display)
    state.setSelectedRect(CGRect(x: 200, y: 200, width: 300, height: 200))

    // Drag inside selection starts move
    state.beginPointerDown(at: CGPoint(x: 350, y: 300))
    #expect(state.phase == .movingSelection)

    state.continuePointerDrag(to: CGPoint(x: 450, y: 350))
    #expect(state.selectionRect == CGRect(x: 300, y: 250, width: 300, height: 200))

    // Drag beyond display top-right clamps without shrinking size
    state.continuePointerDrag(to: CGPoint(x: 1500, y: 1500))
    #expect(state.selectionRect == CGRect(x: 700, y: 400, width: 300, height: 200))

    // Drag beyond display bottom-left clamps to origin
    state.continuePointerDrag(to: CGPoint(x: -500, y: -500))
    #expect(state.selectionRect == CGRect(x: 0, y: 0, width: 300, height: 200))

    state.endPointerUp(at: CGPoint(x: -500, y: -500))
    #expect(state.phase == .selected)
    #expect(state.selectionRect == CGRect(x: 0, y: 0, width: 300, height: 200))
}

@Test func clickingOutsideSelectedRectStartsNewFreeformDrag() {
    let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var state = OverlaySelectionState(displayBounds: display)
    let oldHovered = CGRect(x: 50, y: 50, width: 200, height: 150)
    state.updateHover(point: CGPoint(x: 100, y: 100), snappedRect: oldHovered)
    state.setSelectedRect(CGRect(x: 400, y: 400, width: 200, height: 150))

    // Tiny accidental click outside existing selection returns cleanly to .hovering (NOT oldHovered)
    state.beginPointerDown(at: CGPoint(x: 800, y: 700))
    #expect(state.phase == .draggingFreeform)
    #expect(state.selectionRect == nil)
    #expect(state.activeHighlightRect == nil)
    state.endPointerUp(at: CGPoint(x: 801, y: 701))
    #expect(state.phase == .hovering)
    #expect(state.selectionRect == nil)
    #expect(state.activeHighlightRect == nil)

    // Dragging outside existing selection creates a new freeform selection
    state.setSelectedRect(CGRect(x: 400, y: 400, width: 200, height: 150))
    state.beginPointerDown(at: CGPoint(x: 700, y: 500))
    state.continuePointerDrag(to: CGPoint(x: 850, y: 620))
    #expect(state.phase == .draggingFreeform)
    #expect(state.selectionRect == CGRect(x: 700, y: 500, width: 150, height: 120))
    state.endPointerUp(at: CGPoint(x: 850, y: 620))
    #expect(state.phase == .selected)
    #expect(state.selectionRect == CGRect(x: 700, y: 500, width: 150, height: 120))
}

@Test func cycleGranularityRespectsAccessibilityFlag() {
    var state = OverlaySelectionState(displayBounds: CGRect(x: 0, y: 0, width: 1000, height: 600))
    #expect(state.granularity == .window)

    state.cycleGranularity(accessibilityEnabled: false)
    #expect(state.granularity == .fullDisplay)
    state.cycleGranularity(accessibilityEnabled: false)
    #expect(state.granularity == .window)

    state.cycleGranularity(accessibilityEnabled: true)
    #expect(state.granularity == .element)
    state.cycleGranularity(accessibilityEnabled: true)
    #expect(state.granularity == .fullDisplay)
    state.cycleGranularity(accessibilityEnabled: true)
    #expect(state.granularity == .window)
}

@Test func draggingBackBelowMinimumCancelsWithoutSnappingToHoveredRect() {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 600)
    var state = OverlaySelectionState(displayBounds: display)
    let hovered = CGRect(x: 50, y: 50, width: 300, height: 200)
    state.updateHover(point: CGPoint(x: 150, y: 150), snappedRect: hovered)

    // Cross drag threshold then return to anchor -> empty rect yields nil activeHighlightRect and cancels to .hovering
    state.beginPointerDown(at: CGPoint(x: 150, y: 150))
    state.continuePointerDrag(to: CGPoint(x: 260, y: 260))
    #expect(state.selectionRect == CGRect(x: 150, y: 150, width: 110, height: 110))
    state.continuePointerDrag(to: CGPoint(x: 150, y: 260))
    #expect(state.activeHighlightRect == nil)
    state.continuePointerDrag(to: CGPoint(x: 151, y: 151))
    state.endPointerUp(at: CGPoint(x: 151, y: 151))

    #expect(state.phase == .hovering)
    #expect(state.selectionRect == nil)
}

@Test func nonFiniteInputsAreSafelyIgnoredWithoutCorruptingState() {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 600)
    var state = OverlaySelectionState(displayBounds: display)
    let validSelection = CGRect(x: 100, y: 100, width: 200, height: 150)
    state.setSelectedRect(validSelection)

    state.setSelectedRect(CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100))
    state.setSelectedRect(CGRect(x: 2000, y: 2000, width: 100, height: 100))
    state.updateHover(point: CGPoint(x: CGFloat.nan, y: 10), snappedRect: .null)
    state.beginPointerDown(at: CGPoint(x: CGFloat.infinity, y: 10))
    state.continuePointerDrag(to: CGPoint(x: 10, y: -CGFloat.infinity))
    state.endPointerUp(at: CGPoint(x: CGFloat.nan, y: CGFloat.nan))

    #expect(state.phase == .selected)
    #expect(state.selectionRect == validSelection)
    #expect(state.hitTestHandle(at: CGPoint(x: CGFloat.nan, y: 100)) == nil)
    #expect(state.hitTestHandle(at: CGPoint(x: 100, y: 100), tolerance: -1) == nil)
}

@MainActor
@Test func captureCoordinatorDefaultsToAutoCopyOnSelection() {
    let coordinator = CaptureSessionCoordinator()
    #expect(coordinator.autoCopyOnSelection == true)
    #expect(coordinator.isCapturing == false)
}

@Test func shouldAutoCopyOnReleaseHonorsCommandOverrideAndPhase() {
    // Auto-copy ON + normal release after creating selection -> true
    #expect(
        CaptureOverlayView.shouldAutoCopyOnRelease(
            autoCopyOnSelection: true,
            wasCreatingSelection: true,
            phaseAfterUp: .selected,
            modifierFlags: []
        ) == true
    )

    // Auto-copy ON + holding Command on release -> false (enters vector edit mode)
    #expect(
        CaptureOverlayView.shouldAutoCopyOnRelease(
            autoCopyOnSelection: true,
            wasCreatingSelection: true,
            phaseAfterUp: .selected,
            modifierFlags: [.command]
        ) == false
    )
    #expect(
        CaptureOverlayView.shouldAutoCopyOnRelease(
            autoCopyOnSelection: true,
            wasCreatingSelection: true,
            phaseAfterUp: .selected,
            modifierFlags: [.command, .shift]
        ) == false
    )

    // Auto-copy OFF + normal release -> false
    #expect(
        CaptureOverlayView.shouldAutoCopyOnRelease(
            autoCopyOnSelection: false,
            wasCreatingSelection: true,
            phaseAfterUp: .selected,
            modifierFlags: []
        ) == false
    )

    // Hovering / cancelled drag -> false
    #expect(
        CaptureOverlayView.shouldAutoCopyOnRelease(
            autoCopyOnSelection: true,
            wasCreatingSelection: true,
            phaseAfterUp: .hovering,
            modifierFlags: []
        ) == false
    )

    // Moving or resizing existing selection (wasCreatingSelection == false) -> false
    #expect(
        CaptureOverlayView.shouldAutoCopyOnRelease(
            autoCopyOnSelection: true,
            wasCreatingSelection: false,
            phaseAfterUp: .selected,
            modifierFlags: []
        ) == false
    )
}

@MainActor
private final class RecordingOverlayDelegate: CaptureOverlayViewDelegate {
    var copiedBackings: [ImageBackingStore] = []
    var savedBackings: [ImageBackingStore] = []
    var pinnedResults: [(ImageBackingStore, CanvasDocument, CGRect)] = []
    var cancelCount = 0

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
    ) {
        pinnedResults.append((backing, document, globalFrame))
    }
    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String) {}
    func overlayViewDidCancel(_ view: CaptureOverlayView) {
        cancelCount += 1
    }
}

private func makeSolidDisplayBacking(width: Int, height: Int, scaleFactor: CGFloat = 2.0) -> ImageBackingStore {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for i in stride(from: 0, to: bytes.count, by: 4) {
        bytes[i] = 0xE8
        bytes[i + 1] = 0xEC
        bytes[i + 2] = 0xF2
        bytes[i + 3] = 0xFF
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

private func makeMouseEvent(type: NSEvent.EventType, location: CGPoint) throws -> NSEvent {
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
            pressure: type == .leftMouseUp ? 0 : 1
        )
    )
}

@MainActor
@Test func captureOverlayHandsOffUnflattenedCanvasDocumentOnPinAndCompositesOnCopy() throws {
    let geometry = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 400, height: 300),
        scaleFactor: 2.0,
        primaryDisplayHeight: 300
    )
    let frameData = CapturedDisplayFrame(
        geometry: geometry,
        backingStore: makeSolidDisplayBacking(width: 800, height: 600, scaleFactor: 2.0)
    )
    let overlay = CaptureOverlayView(
        frameData: frameData,
        snapEngine: WindowSnapEngine(windows: [], excludedWindowIDs: []),
        accessibilityEnabled: false,
        autoCopyOnSelection: false
    )
    let delegate = RecordingOverlayDelegate()
    overlay.delegate = delegate

    let selectionRect = CGRect(x: 50, y: 40, width: 120, height: 80)
    overlay.enterAnnotationEditing(
        for: selectionRect,
        redactionConfigProvider: { RedactionConfig(enableHighRiskCopyGuard: false) },
        autoStartRedactionScan: false
    )

    let canvas = try #require(overlay.annotationCanvasView)
    #expect(canvas.mode == .captureSelection)
    #expect(canvas.frame == selectionRect)

    // Draw a rectangle directly in the embedded AnnotationCanvasView
    canvas.selectTool(.rectangle)
    canvas.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, location: CGPoint(x: 60, y: 50)))
    canvas.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, location: CGPoint(x: 140, y: 100)))
    canvas.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, location: CGPoint(x: 140, y: 100)))
    #expect(canvas.document.items.count == 1)

    // Hotkey ⌥V path: currentCroppedSelectionWithDocument preserves unflattened vector items + clean base backing
    let (hotkeyBacking, hotkeyDocument, hotkeyGlobalFrame) = try #require(
        overlay.currentCroppedSelectionWithDocument()
    )
    #expect(hotkeyDocument.items.count == 1)
    #expect(hotkeyDocument == canvas.document)
    #expect(hotkeyBacking.cgImage === canvas.backingStore.cgImage)
    #expect(hotkeyGlobalFrame == selectionRect)

    // Toolbar / T-key Pin path: delivers unflattened CanvasDocument + base backing to delegate
    overlay.toolbarDidRequestPin()
    #expect(delegate.pinnedResults.count == 1)
    #expect(delegate.pinnedResults[0].1 == canvas.document)
    #expect(delegate.pinnedResults[0].0.cgImage === canvas.backingStore.cgImage)
    #expect(delegate.pinnedResults[0].2 == selectionRect)

    // Toolbar Copy path: composites vector annotations into exported backing store
    overlay.toolbarDidRequestCopy()
    #expect(delegate.copiedBackings.count == 1)
    #expect(delegate.copiedBackings[0].cgImage !== canvas.backingStore.cgImage)
    #expect(delegate.copiedBackings[0].pixelSize == canvas.backingStore.pixelSize)

    // Teardown cleanly detaches annotation canvas
    overlay.teardown()
    #expect(overlay.annotationCanvasView == nil)
}
