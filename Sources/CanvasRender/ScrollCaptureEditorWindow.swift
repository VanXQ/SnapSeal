import AppKit
import CanvasModel
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

@MainActor
internal protocol ScrollCaptureEditorWindowDelegate: AnyObject {
    func scrollEditor(_ window: ScrollCaptureEditorWindow, didCopyImage backing: ImageBackingStore)
    func scrollEditor(_ window: ScrollCaptureEditorWindow, didSaveImage backing: ImageBackingStore)
    func scrollEditor(
        _ window: ScrollCaptureEditorWindow,
        didPinImage backing: ImageBackingStore,
        document: CanvasDocument,
        preferredGlobalFrame: CGRect
    )
    func scrollEditor(_ window: ScrollCaptureEditorWindow, didRequestOCR backing: ImageBackingStore)
    func scrollEditorDidClose(_ window: ScrollCaptureEditorWindow)
}

@MainActor
private final class ScrollEditorDocumentContainerView: NSView {
    let canvasView: AnnotationCanvasView

    override var isFlipped: Bool { true }

    init(canvasView: AnnotationCanvasView, minimumSize: CGSize) {
        self.canvasView = canvasView
        let width = max(minimumSize.width, canvasView.frame.width + 32)
        let height = max(minimumSize.height, canvasView.frame.height + 32)
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: width, height: height)))
        wantsLayer = true
        addSubview(canvasView)
        recenterCanvas()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func updateMinimumContainerSize(_ minSize: CGSize) {
        let targetW = max(minSize.width, canvasView.frame.width + 32)
        let targetH = max(minSize.height, canvasView.frame.height + 32)
        if abs(frame.width - targetW) > 0.5 || abs(frame.height - targetH) > 0.5 {
            setFrameSize(CGSize(width: targetW, height: targetH))
        }
        recenterCanvas()
    }

    private func recenterCanvas() {
        let x = max(16.0, ((bounds.width - canvasView.frame.width) * 0.5).rounded())
        let y: CGFloat = 16.0
        canvasView.frame = CGRect(origin: CGPoint(x: x, y: y), size: canvasView.frame.size)
    }
}

/// Pure AppKit scrollable editor window for stitched long screenshots.
/// Reuses `AnnotationCanvasView` (with tiled vertical layers for tall images) and
/// `FloatingToolbarPanel`, preserving 100% of vector tools, Smart Redaction, and High-Risk Guard.
@MainActor
internal final class ScrollCaptureEditorWindow: NSWindow, NSWindowDelegate, AnnotationCanvasViewDelegate, FloatingToolbarPanelDelegate {
    weak var editorDelegate: (any ScrollCaptureEditorWindowDelegate)?

    let canvasView: AnnotationCanvasView
    private let scrollView = NSScrollView()
    private let documentContainer: ScrollEditorDocumentContainerView
    private var toolbarPanel: FloatingToolbarPanel?
    private var isClosed = false

    init(
        backingStore: ImageBackingStore,
        targetScreenFrame: CGRect
    ) {
        let logicalSize = backingStore.logicalSize
        let screenVisible = targetScreenFrame.width > 0 && targetScreenFrame.height > 0
            ? targetScreenFrame
            : ((NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900))

        // Fit comfortably inside the display while keeping text readable for annotation & review.
        let maxContentW = max(420, screenVisible.width * 0.82)
        let maxContentH = max(360, screenVisible.height * 0.78)
        let fitScaleX = logicalSize.width > (maxContentW - 48)
            ? ((maxContentW - 48) / max(1, logicalSize.width))
            : 1.0
        let displayScale = min(1.0, max(0.25, fitScaleX))

        let canvasSize = CGSize(
            width: max(64, (logicalSize.width * displayScale).rounded()),
            height: max(64, (logicalSize.height * displayScale).rounded())
        )
        let windowContentSize = CGSize(
            width: min(maxContentW, max(480, canvasSize.width + 48)),
            height: min(maxContentH, max(360, canvasSize.height + 48))
        )

        let document = CanvasDocument(
            baseImageSize: backingStore.pixelSize,
            baseScaleFactor: backingStore.scaleFactor
        )
        let canvas = AnnotationCanvasView(
            frame: CGRect(origin: .zero, size: canvasSize),
            backingStore: backingStore,
            document: document,
            mode: .captureSelection,
            allowsScrollCapture: false,
            autoStartRedactionScan: true
        )
        canvas.layer?.borderWidth = 1.0
        canvas.layer?.borderColor = NSColor.separatorColor.cgColor

        self.canvasView = canvas
        self.documentContainer = ScrollEditorDocumentContainerView(
            canvasView: canvas,
            minimumSize: windowContentSize
        )

        let originX = (screenVisible.midX - windowContentSize.width * 0.5).rounded()
        let originY = (screenVisible.midY - windowContentSize.height * 0.5 + 24).rounded()
        let clampedOriginY = min(
            screenVisible.maxY - windowContentSize.height - 12,
            max(screenVisible.minY + 64, originY)
        )

        super.init(
            contentRect: CGRect(
                x: originX,
                y: clampedOriginY,
                width: windowContentSize.width,
                height: windowContentSize.height
            ),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        title = "SnapSeal — Scrolling Capture (\(backingStore.cgImage.width) × \(backingStore.cgImage.height))"
        isReleasedWhenClosed = false
        minSize = CGSize(width: 420, height: 300)
        level = .floating
        delegate = self
        canvasView.delegate = self

        scrollView.frame = CGRect(origin: .zero, size: windowContentSize)
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor.windowBackgroundColor
        scrollView.documentView = documentContainer
        contentView = scrollView

        // Start scrolled cleanly at the very top of the stitched document.
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func showAndFocus() {
        UIFeedbackRuntime.activateApp()
        UIFeedbackRuntime.makeKeyAndOrderFront(self)
        makeFirstResponder(canvasView)

        if toolbarPanel == nil, NSApp != nil {
            let toolbar = FloatingToolbarPanel(
                mode: .captureSelection,
                initialState: canvasView.toolbarState
            )
            toolbar.hidesOnDeactivate = true
            toolbar.toolbarDelegate = self
            toolbar.position(near: frame)
            UIFeedbackRuntime.orderFrontRegardless(toolbar)
            toolbarPanel = toolbar
        } else if let toolbar = toolbarPanel {
            toolbar.position(near: frame)
            UIFeedbackRuntime.orderFrontRegardless(toolbar)
        }
    }

    func pinCurrentDocument() {
        canvasView.commitActiveTextIfNeeded()
        let backing = canvasView.backingStore
        var doc = canvasView.document
        // If tearing down the editor interrupts an in-flight scan, preserve a non-succeeded state
        // so desktop pin exports stay fail-closed until a verified scan finishes.
        if doc.redactionScanState.isPending {
            doc.redactionScanState = .pending(
                documentID: doc.id,
                generation: doc.redactionScanState.generation
            )
        }
        let preferredFrame = frame
        let delegateRef = editorDelegate
        closeAndTeardown(notifyDelegate: false)
        delegateRef?.scrollEditor(self, didPinImage: backing, document: doc, preferredGlobalFrame: preferredFrame)
        delegateRef?.scrollEditorDidClose(self)
    }

    func closeAndTeardown(notifyDelegate: Bool = true) {
        guard !isClosed else { return }
        isClosed = true

        let delegateRef = editorDelegate
        editorDelegate = nil
        delegate = nil

        toolbarPanel?.dismiss()
        toolbarPanel = nil

        canvasView.teardown()
        scrollView.documentView = nil
        contentView = nil
        orderOut(nil)
        close()

        CATransaction.flush()
        malloc_zone_pressure_relief(nil, 0)

        if notifyDelegate {
            delegateRef?.scrollEditorDidClose(self)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isKeyWindow, event.type == .keyDown, !canvasView.isEditingText else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == .command && key == "w" {
            closeAndTeardown(notifyDelegate: true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        documentContainer.updateMinimumContainerSize(scrollView.contentSize)
        toolbarPanel?.position(near: frame)
    }

    func windowDidMove(_ notification: Notification) {
        toolbarPanel?.position(near: frame)
    }

    func windowWillClose(_ notification: Notification) {
        closeAndTeardown(notifyDelegate: true)
    }

    // MARK: - Export Helpers

    private func completeCopy() {
        do {
            let composited = try canvasView.compositedBackingStore()
            let delegateRef = editorDelegate
            closeAndTeardown(notifyDelegate: false)
            delegateRef?.scrollEditor(self, didCopyImage: composited)
            delegateRef?.scrollEditorDidClose(self)
        } catch {
            handleCompositingFailure(error, action: "copy")
        }
    }

    private func completeSave() {
        do {
            let composited = try canvasView.compositedBackingStore()
            let delegateRef = editorDelegate
            closeAndTeardown(notifyDelegate: false)
            delegateRef?.scrollEditor(self, didSaveImage: composited)
            delegateRef?.scrollEditorDidClose(self)
        } catch {
            handleCompositingFailure(error, action: "save")
        }
    }

    private func handleCompositingFailure(_ error: any Error, action: String) {
        let detail = (error as? LocalizedError)?.errorDescription
            ?? "Compositing failed; \(action) blocked."
        HUDToastController.shared.show(message: detail, symbol: "exclamationmark.triangle", duration: 2.5)
        UIFeedbackRuntime.beep()
    }

    // MARK: - AnnotationCanvasViewDelegate

    func annotationCanvas(_ view: AnnotationCanvasView, didUpdateDocument document: CanvasDocument) {}

    func annotationCanvas(_ view: AnnotationCanvasView, didChangeToolbarState state: AnnotationToolbarState) {
        toolbarPanel?.update(state: state)
    }

    func annotationCanvasDidRequestCopy(_ view: AnnotationCanvasView) {
        completeCopy()
    }

    func annotationCanvasDidRequestSave(_ view: AnnotationCanvasView) {
        completeSave()
    }

    func annotationCanvasDidRequestPin(_ view: AnnotationCanvasView) {
        pinCurrentDocument()
    }

    func annotationCanvasDidRequestFinish(_ view: AnnotationCanvasView) {
        closeAndTeardown(notifyDelegate: true)
    }

    func annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView) {
        do {
            let composited = try view.compositedBackingStore()
            editorDelegate?.scrollEditor(self, didRequestOCR: composited)
        } catch {
            handleCompositingFailure(error, action: "OCR")
        }
    }

    // MARK: - FloatingToolbarPanelDelegate

    func toolbarDidSelectTool(_ tool: AnnotationTool) {
        canvasView.selectTool(tool)
    }

    func toolbarDidSelectColor(_ color: RGBAColor) {
        canvasView.setColor(color)
    }

    func toolbarDidSelectLineWidth(_ width: CGFloat) {
        canvasView.setLineWidth(width)
    }

    func toolbarDidToggleFilled() {
        canvasView.toggleFilled()
    }

    func toolbarDidToggleTextCapsule() {
        canvasView.toggleTextCapsule()
    }

    func toolbarDidSelectRedactionStyle(_ style: RedactionStyle) {
        canvasView.setRedactionStyle(style)
    }

    func toolbarDidRequestUndo() {
        canvasView.undo()
    }

    func toolbarDidRequestRedo() {
        canvasView.redo()
    }

    func toolbarDidRequestSmartRedact() {
        if !canvasView.redactionScanState.isVerifiedSucceeded(forDocumentID: canvasView.document.id) {
            canvasView.handleSmartRedactShortcut()
        } else if !canvasView.document.uncoveredCandidates().isEmpty {
            _ = canvasView.applySmartRedaction(forceApply: true)
        } else {
            canvasView.handleSmartRedactShortcut()
        }
    }

    func toolbarDidRequestOCR() {
        annotationCanvasDidRequestOCR(canvasView)
    }

    func toolbarDidConfirmRedactAndProceed() {
        canvasView.confirmRedactAndProceed()
    }

    func toolbarDidConfirmProceedWithoutRedacting() {
        canvasView.confirmProceedWithoutRedacting()
    }

    func toolbarDidCancelHighRiskGuard() {
        canvasView.cancelHighRiskGuard()
    }

    func toolbarDidRequestPin() {
        pinCurrentDocument()
    }

    func toolbarDidRequestSave() {
        canvasView.requestGuardedSave()
    }

    func toolbarDidRequestCopy() {
        canvasView.requestGuardedCopy()
    }

    func toolbarDidRequestFinish() {
        closeAndTeardown(notifyDelegate: true)
    }
}
