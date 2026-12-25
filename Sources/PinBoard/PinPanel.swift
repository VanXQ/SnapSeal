import AppKit
import CanvasModel
import CanvasRender
import CoreGraphics
import Foundation

@MainActor
protocol PinPanelDelegate: AnyObject {
    func pinPanelDidMove(_ panel: PinPanel, to frame: CGRect)
    func pinPanel(_ panel: PinPanel, didScrollZoomBy factor: CGFloat, anchorGlobalPoint: CGPoint)
    func pinPanel(_ panel: PinPanel, didAdjustOpacityBy delta: CGFloat)
    func pinPanelDidToggleCollapse(_ panel: PinPanel)
    func pinPanelDidToggleClickThrough(_ panel: PinPanel)
    func pinPanelDidToggleEditing(_ panel: PinPanel)
    func pinPanel(_ panel: PinPanel, didUpdateDocument document: CanvasDocument)
    func pinPanelDidRequestCopy(_ panel: PinPanel)
    func pinPanelDidRequestSave(_ panel: PinPanel)
    func pinPanelDidRequestOCR(_ panel: PinPanel)
    func pinPanelDidRequestClose(_ panel: PinPanel)
}

/// Non-activating floating borderless panel that displays a pinned image across Spaces and full-screen apps.
@MainActor
final class PinPanel: NSPanel, AnnotationCanvasViewDelegate, FloatingToolbarPanelDelegate {
    let pinID: UUID
    weak var pinDelegate: (any PinPanelDelegate)?

    private let pinContentView: PinContentView
    private var annotationCanvasView: AnnotationCanvasView?
    private var toolbarPanel: FloatingToolbarPanel?
    private var lastLogicalSize: CGSize
    nonisolated(unsafe) private var backingObserver: (any NSObjectProtocol)?

    init(item: PinItem) {
        self.pinID = item.id
        self.lastLogicalSize = item.lastFrameOnScreen.standardized.size
        self.pinContentView = PinContentView(item: item)

        super.init(
            contentRect: item.lastFrameOnScreen.standardized,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        animationBehavior = .none
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true

        contentView = pinContentView
        apply(item: item)

        backingObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeBackingPropertiesNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleBackingPropertiesDidChange()
            }
        }
    }

    deinit {
        if let observer = backingObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var isCurrentlyEditing: Bool {
        annotationCanvasView != nil
    }

    func commitActiveInlineTextIfNeeded() {
        guard let canvasView = annotationCanvasView else { return }
        canvasView.commitActiveTextIfNeeded()
        pinDelegate?.pinPanel(self, didUpdateDocument: canvasView.document)
    }

    func restoreEditingFocusIfNeeded() {
        guard let canvasView = annotationCanvasView else { return }
        if !(firstResponder is NSTextView) {
            makeFirstResponder(canvasView)
        }
    }

    func requestCopyFromMenu() {
        if let canvasView = annotationCanvasView {
            canvasView.requestGuardedCopy()
        } else {
            pinDelegate?.pinPanelDidRequestCopy(self)
        }
    }

    func requestSaveFromMenu() {
        if let canvasView = annotationCanvasView {
            canvasView.requestGuardedSave()
        } else {
            pinDelegate?.pinPanelDidRequestSave(self)
        }
    }

    func requestOCRFromMenu() {
        commitActiveInlineTextIfNeeded()
        pinDelegate?.pinPanelDidRequestOCR(self)
    }

    func apply(item: PinItem) {
        var effectiveItem = item

        let targetFrame = item.lastFrameOnScreen.standardized
        if targetFrame.width.isFinite, targetFrame.height.isFinite,
           targetFrame.width > 0, targetFrame.height > 0 {
            lastLogicalSize = targetFrame.size
            setFrame(targetFrame, display: true)
        }
        alphaValue = item.opacity
        ignoresMouseEvents = item.isClickThrough

        if effectiveItem.isEditing {
            pinContentView.update(item: effectiveItem)
            if annotationCanvasView == nil {
                enterEditMode(with: effectiveItem)
            } else {
                toolbarPanel?.position(near: frame)
            }
        } else {
            if let finalDocument = exitEditMode(commitAndSync: true) {
                effectiveItem.document = finalDocument
            }
            pinContentView.update(item: effectiveItem)
        }
        invalidateShadow()
    }

    func invalidate() {
        exitEditMode(commitAndSync: false)
        if let observer = backingObserver {
            NotificationCenter.default.removeObserver(observer)
            backingObserver = nil
        }
        pinDelegate = nil
    }

    private func enterEditMode(with item: PinItem) {
        let canvasView = AnnotationCanvasView(
            frame: pinContentView.bounds,
            backingStore: item.backingStore,
            document: item.document,
            mode: .pinEditing
        )
        canvasView.autoresizingMask = [.width, .height]
        canvasView.layer?.cornerRadius = 4.0
        canvasView.layer?.masksToBounds = true
        canvasView.layer?.borderWidth = 1.5
        canvasView.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        canvasView.delegate = self

        pinContentView.addSubview(canvasView)
        annotationCanvasView = canvasView

        let toolbar = FloatingToolbarPanel(mode: .pinEditing, initialState: canvasView.toolbarState)
        toolbar.toolbarDelegate = self
        toolbar.position(near: frame)
        toolbar.orderFrontRegardless()
        toolbarPanel = toolbar

        makeKeyAndOrderFront(nil)
        makeFirstResponder(canvasView)
    }

    @discardableResult
    private func exitEditMode(commitAndSync: Bool) -> CanvasDocument? {
        var finalDocument: CanvasDocument?

        if let canvasView = annotationCanvasView {
            if commitAndSync {
                canvasView.commitActiveTextIfNeeded()
                finalDocument = canvasView.document
            }
            canvasView.teardown()
            canvasView.removeFromSuperview()
            annotationCanvasView = nil
        }

        if let toolbar = toolbarPanel {
            toolbar.dismiss()
            toolbarPanel = nil
        }

        if let finalDocument, commitAndSync {
            pinDelegate?.pinPanel(self, didUpdateDocument: finalDocument)
        }

        if commitAndSync {
            makeFirstResponder(pinContentView)
        }

        return finalDocument
    }

    private func handleBackingPropertiesDidChange() {
        if lastLogicalSize.width.isFinite,
           lastLogicalSize.height.isFinite,
           lastLogicalSize.width > 0,
           lastLogicalSize.height > 0 {
            let currentFrame = frame
            if abs(currentFrame.width - lastLogicalSize.width) > 0.5
                || abs(currentFrame.height - lastLogicalSize.height) > 0.5 {
                let preservedFrame = CGRect(origin: currentFrame.origin, size: lastLogicalSize)
                setFrame(preservedFrame, display: true)
                pinDelegate?.pinPanelDidMove(self, to: preservedFrame)
            }
        }
        toolbarPanel?.position(near: frame)
        pinContentView.needsDisplay = true
        invalidateShadow()
    }

    // MARK: - AnnotationCanvasViewDelegate

    func annotationCanvas(_ view: AnnotationCanvasView, didUpdateDocument document: CanvasDocument) {
        pinDelegate?.pinPanel(self, didUpdateDocument: document)
    }

    func annotationCanvas(_ view: AnnotationCanvasView, didChangeToolbarState state: AnnotationToolbarState) {
        toolbarPanel?.update(state: state)
    }

    func annotationCanvasDidRequestCopy(_ view: AnnotationCanvasView) {
        pinDelegate?.pinPanel(self, didUpdateDocument: view.document)
        pinDelegate?.pinPanelDidRequestCopy(self)
    }

    func annotationCanvasDidRequestSave(_ view: AnnotationCanvasView) {
        pinDelegate?.pinPanel(self, didUpdateDocument: view.document)
        pinDelegate?.pinPanelDidRequestSave(self)
    }

    func annotationCanvasDidRequestPin(_ view: AnnotationCanvasView) {
        // Already floating as a desktop pin.
    }

    func annotationCanvasDidRequestFinish(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        pinDelegate?.pinPanelDidToggleEditing(self)
    }

    func annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        view.commitActiveTextIfNeeded()
        pinDelegate?.pinPanel(self, didUpdateDocument: view.document)
        pinDelegate?.pinPanelDidRequestOCR(self)
    }

    // MARK: - FloatingToolbarPanelDelegate

    func toolbarDidSelectTool(_ tool: AnnotationTool) {
        annotationCanvasView?.selectTool(tool)
    }

    func toolbarDidSelectColor(_ color: RGBAColor) {
        annotationCanvasView?.setColor(color)
    }

    func toolbarDidSelectLineWidth(_ width: CGFloat) {
        annotationCanvasView?.setLineWidth(width)
    }

    func toolbarDidToggleFilled() {
        annotationCanvasView?.toggleFilled()
    }

    func toolbarDidToggleTextCapsule() {
        annotationCanvasView?.toggleTextCapsule()
    }

    func toolbarDidSelectRedactionStyle(_ style: RedactionStyle) {
        annotationCanvasView?.setRedactionStyle(style)
    }

    func toolbarDidRequestUndo() {
        annotationCanvasView?.undo()
    }

    func toolbarDidRequestRedo() {
        annotationCanvasView?.redo()
    }

    func toolbarDidRequestSmartRedact() {
        guard let canvasView = annotationCanvasView else { return }
        if !canvasView.document.uncoveredCandidates().isEmpty {
            _ = canvasView.applySmartRedaction(forceApply: true)
        } else {
            canvasView.handleSmartRedactShortcut()
        }
    }

    func toolbarDidRequestOCR() {
        if let view = annotationCanvasView {
            annotationCanvasDidRequestOCR(view)
        }
    }

    func toolbarDidConfirmRedactAndProceed() {
        annotationCanvasView?.confirmRedactAndProceed()
    }

    func toolbarDidConfirmProceedWithoutRedacting() {
        annotationCanvasView?.confirmProceedWithoutRedacting()
    }

    func toolbarDidCancelHighRiskGuard() {
        annotationCanvasView?.cancelHighRiskGuard()
    }

    func toolbarDidRequestPin() {
        // Already floating as a desktop pin.
    }

    func toolbarDidRequestSave() {
        requestSaveFromMenu()
    }

    func toolbarDidRequestCopy() {
        requestCopyFromMenu()
    }

    func toolbarDidRequestFinish() {
        guard annotationCanvasView != nil else { return }
        pinDelegate?.pinPanelDidToggleEditing(self)
    }
}

@MainActor
final class PinContentView: NSView {
    private static let chordModifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    private var item: PinItem
    private var cachedCompositeImage: CGImage?
    private var cachedRenderedItems: [AnnotationItem]?
    private var dragStartMouseLocation: CGPoint?
    private var dragStartWindowOrigin: CGPoint?
    private var hoverTrackingArea: NSTrackingArea?

    private var pinPanel: PinPanel? {
        window as? PinPanel
    }

    init(item: PinItem) {
        self.item = item
        super.init(frame: CGRect(origin: .zero, size: item.lastFrameOnScreen.standardized.size))
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    func update(item: PinItem) {
        self.item = item
        if item.isEditing || item.document.items.isEmpty || cachedRenderedItems != item.document.items {
            cachedCompositeImage = nil
            cachedRenderedItems = nil
        }
        needsDisplay = true
    }

    private func resolvedDisplayImage() -> CGImage {
        let items = item.document.items
        if items.isEmpty {
            cachedCompositeImage = nil
            cachedRenderedItems = nil
            return item.backingStore.cgImage
        }
        if let cached = cachedCompositeImage, cachedRenderedItems == items {
            return cached
        }
        let rendered = CanvasCompositor.render(
            document: item.document,
            backingStore: item.backingStore
        )
        cachedCompositeImage = rendered.cgImage
        cachedRenderedItems = items
        return rendered.cgImage
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let bounds = self.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        ctx.clear(bounds)
        if item.isEditing {
            return
        }

        let cornerRadius: CGFloat = item.isCollapsed ? 10.0 : 4.0

        let clipPath = CGPath(
            roundedRect: bounds,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.interpolationQuality = .high

        let cgImage = resolvedDisplayImage()
        if item.isCollapsed {
            let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
            let drawRect = Self.aspectFillRect(for: imageSize, in: bounds)
            ctx.draw(cgImage, in: drawRect)
        } else {
            ctx.draw(cgImage, in: bounds)
        }
        ctx.restoreGState()

        ctx.saveGState()
        if item.isClickThrough {
            let borderInset: CGFloat = 1.0
            let borderRect = bounds.insetBy(dx: borderInset, dy: borderInset)
            let borderRadius = max(0, cornerRadius - borderInset)
            let borderPath = CGPath(
                roundedRect: borderRect,
                cornerWidth: borderRadius,
                cornerHeight: borderRadius,
                transform: nil
            )
            ctx.addPath(borderPath)
            ctx.setStrokeColor(NSColor.systemOrange.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(2.0)
            ctx.setLineDash(phase: 0, lengths: [6.0, 4.0])
            ctx.strokePath()
        } else {
            let borderInset: CGFloat = 0.5
            let borderRect = bounds.insetBy(dx: borderInset, dy: borderInset)
            let borderRadius = max(0, cornerRadius - borderInset)
            let borderPath = CGPath(
                roundedRect: borderRect,
                cornerWidth: borderRadius,
                cornerHeight: borderRadius,
                transform: nil
            )
            ctx.addPath(borderPath)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor)
            ctx.setLineWidth(1.0)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // MARK: - Mouse & Scroll Events

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        let app: NSApplication? = NSApp
        guard !item.isClickThrough,
              !item.isEditing,
              let panel = pinPanel,
              let app,
              (app.keyWindow as? PinPanel)?.isCurrentlyEditing != true,
              app.isActive || app.keyWindow is PinPanel else {
            return
        }
        panel.makeKey()
        panel.makeFirstResponder(self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel = pinPanel else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(self)

        if event.modifierFlags.intersection(Self.chordModifierMask).contains(.control) {
            super.mouseDown(with: event)
            return
        }

        if event.clickCount == 2 {
            dragStartMouseLocation = nil
            dragStartWindowOrigin = nil
            panel.pinDelegate?.pinPanelDidToggleCollapse(panel)
            return
        }

        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = panel.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panel = pinPanel,
              let startMouse = dragStartMouseLocation,
              let startOrigin = dragStartWindowOrigin else {
            return
        }
        let currentMouse = NSEvent.mouseLocation
        let nextOrigin = CGPoint(
            x: startOrigin.x + (currentMouse.x - startMouse.x),
            y: startOrigin.y + (currentMouse.y - startMouse.y)
        )
        panel.setFrameOrigin(nextOrigin)
        panel.pinDelegate?.pinPanelDidMove(panel, to: panel.frame)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard !item.isEditing, let panel = pinPanel else { return }

        if event.hasPreciseScrollingDeltas, !event.momentumPhase.isEmpty {
            return
        }

        let modifiers = event.modifierFlags.intersection(Self.chordModifierMask)
        let isOpacityGesture = modifiers.contains(.command) || modifiers.contains(.shift)
        // macOS converts Shift + vertical mouse wheel into horizontal scrollingDeltaX.
        let delta: CGFloat
        if isOpacityGesture && abs(event.scrollingDeltaY) <= 0.01 {
            delta = event.scrollingDeltaX
        } else {
            delta = event.scrollingDeltaY
        }
        guard abs(delta) > 0.01 else { return }

        if event.hasPreciseScrollingDeltas {
            let clampedDelta = min(40.0, max(-40.0, delta))
            if isOpacityGesture {
                let opacityDelta = clampedDelta * 0.004
                panel.pinDelegate?.pinPanel(panel, didAdjustOpacityBy: opacityDelta)
            } else {
                let zoomFactor = CGFloat(exp(Double(clampedDelta) * 0.008))
                panel.pinDelegate?.pinPanel(
                    panel,
                    didScrollZoomBy: zoomFactor,
                    anchorGlobalPoint: NSEvent.mouseLocation
                )
            }
        } else {
            if isOpacityGesture {
                let opacityDelta: CGFloat = delta > 0 ? 0.05 : -0.05
                panel.pinDelegate?.pinPanel(panel, didAdjustOpacityBy: opacityDelta)
            } else {
                let zoomFactor: CGFloat = delta > 0 ? 1.08 : (1.0 / 1.08)
                panel.pinDelegate?.pinPanel(
                    panel,
                    didScrollZoomBy: zoomFactor,
                    anchorGlobalPoint: NSEvent.mouseLocation
                )
            }
        }
    }

    // MARK: - Keyboard Events

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !item.isEditing,
              let panel = pinPanel,
              panel.isKeyWindow,
              event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection(Self.chordModifierMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command {
            if chars == "c" {
                panel.pinDelegate?.pinPanelDidRequestCopy(panel)
                return true
            }
            if chars == "s" {
                panel.pinDelegate?.pinPanelDidRequestSave(panel)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let panel = pinPanel else {
            super.keyDown(with: event)
            return
        }
        let modifiers = event.modifierFlags.intersection(Self.chordModifierMask)

        if event.keyCode == 53, modifiers.isEmpty {
            panel.pinDelegate?.pinPanelDidRequestClose(panel)
            return
        }

        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command {
            if chars == "c" {
                panel.pinDelegate?.pinPanelDidRequestCopy(panel)
                return
            }
            if chars == "s" {
                panel.pinDelegate?.pinPanelDidRequestSave(panel)
                return
            }
        } else if modifiers.isEmpty, chars == "e" {
            panel.pinDelegate?.pinPanelDidToggleEditing(panel)
            return
        } else if modifiers.isEmpty, chars == "o" {
            panel.pinDelegate?.pinPanelDidRequestOCR(panel)
            return
        } else if modifiers.isEmpty, chars == "x" {
            panel.pinDelegate?.pinPanelDidToggleClickThrough(panel)
            return
        }

        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidRequestClose(panel)
    }

    // MARK: - Context Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        if let panel = pinPanel {
            panel.makeKeyAndOrderFront(nil)
            if !item.isEditing {
                panel.makeFirstResponder(self)
            }
        }
        return buildContextMenu()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let panel = pinPanel else { return }
        panel.makeKeyAndOrderFront(nil)
        if !item.isEditing {
            panel.makeFirstResponder(self)
        }
        NSMenu.popUpContextMenu(buildContextMenu(), with: event, for: self)
        if item.isEditing {
            panel.restoreEditingFocusIfNeeded()
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: "Pin Actions")

        let editItem = NSMenuItem(
            title: item.isEditing ? "Finish Editing (E)" : "Edit Annotations (E)",
            action: #selector(handleToggleEditingMenuAction(_:)),
            keyEquivalent: "e"
        )
        editItem.keyEquivalentModifierMask = []
        editItem.target = self
        menu.addItem(editItem)

        let ocrItem = NSMenuItem(
            title: "Extract Text (OCR) (O)",
            action: #selector(handleOCRMenuAction(_:)),
            keyEquivalent: "o"
        )
        ocrItem.keyEquivalentModifierMask = []
        ocrItem.target = self
        menu.addItem(ocrItem)

        menu.addItem(.separator())

        let copyItem = NSMenuItem(
            title: "Copy Image",
            action: #selector(handleCopyMenuAction(_:)),
            keyEquivalent: "c"
        )
        copyItem.keyEquivalentModifierMask = [.command]
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(
            title: "Save PNG",
            action: #selector(handleSaveMenuAction(_:)),
            keyEquivalent: "s"
        )
        saveItem.keyEquivalentModifierMask = [.command]
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let collapseItem = NSMenuItem(
            title: item.isCollapsed ? "Expand" : "Collapse",
            action: #selector(handleToggleCollapseMenuAction(_:)),
            keyEquivalent: ""
        )
        collapseItem.target = self
        menu.addItem(collapseItem)

        let clickThroughItem = NSMenuItem(
            title: item.isClickThrough ? "Disable Click-Through" : "Enable Click-Through",
            action: #selector(handleToggleClickThroughMenuAction(_:)),
            keyEquivalent: "x"
        )
        clickThroughItem.keyEquivalentModifierMask = []
        clickThroughItem.target = self
        menu.addItem(clickThroughItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(
            title: "Close Pin",
            action: #selector(handleCloseMenuAction(_:)),
            keyEquivalent: "\u{1b}"
        )
        closeItem.keyEquivalentModifierMask = []
        closeItem.target = self
        menu.addItem(closeItem)

        return menu
    }

    @objc private func handleToggleEditingMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidToggleEditing(panel)
    }

    @objc private func handleOCRMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.requestOCRFromMenu()
    }

    @objc private func handleCopyMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.requestCopyFromMenu()
    }

    @objc private func handleSaveMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.requestSaveFromMenu()
    }

    @objc private func handleToggleCollapseMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidToggleCollapse(panel)
    }

    @objc private func handleToggleClickThroughMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidToggleClickThrough(panel)
    }

    @objc private func handleCloseMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidRequestClose(panel)
    }

    // MARK: - Helpers

    private static func aspectFillRect(for imageSize: CGSize, in targetBounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              targetBounds.width > 0, targetBounds.height > 0 else {
            return targetBounds
        }
        let scale = max(targetBounds.width / imageSize.width, targetBounds.height / imageSize.height)
        let scaledWidth = imageSize.width * scale
        let scaledHeight = imageSize.height * scale
        return CGRect(
            x: targetBounds.midX - scaledWidth * 0.5,
            y: targetBounds.midY - scaledHeight * 0.5,
            width: scaledWidth,
            height: scaledHeight
        )
    }
}
