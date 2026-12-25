import AppKit
import CaptureCore
import Foundation

@MainActor
final class CaptureOverlayWindow: NSWindow {
    let overlayView: CaptureOverlayView

    init(
        frameData: CapturedDisplayFrame,
        snapEngine: WindowSnapEngine,
        accessibilityEnabled: Bool
    ) {
        let screenFrame = frameData.geometry.appKitFrame
        self.overlayView = CaptureOverlayView(
            frameData: frameData,
            snapEngine: snapEngine,
            accessibilityEnabled: accessibilityEnabled
        )

        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        acceptsMouseMovedEvents = true
        contentView = overlayView
        setFrame(screenFrame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}
