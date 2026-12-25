import AppKit
import CanvasModel
import CanvasRender
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import RedactionCore
import UniformTypeIdentifiers

/// Manages floating desktop pins, clipboard pinning/copying, Retina PNG export, and recently-closed reopen.
@MainActor
public final class PinBoardController: NSObject, PinPanelDelegate {
    public var onShowHUDMessage: (@MainActor (String, String?) -> Void)?

    private var store: PinBoardStore
    private var panelsByID: [UUID: PinPanel] = [:]
    private var previousFrontmostAppBeforeEditing: NSRunningApplication?
    private var ocrTask: Task<Void, Never>?
    private var ocrToken: UInt64 = 0

    private var hasEditingPin: Bool {
        store.activePins.contains { $0.isEditing }
    }

    public var activePinCount: Int {
        store.activePins.count
    }

    public var canReopenClosedPin: Bool {
        store.closedHistoryCount > 0
    }

    public var clickThroughPinCount: Int {
        store.activePins.reduce(0) { $0 + ($1.isClickThrough ? 1 : 0) }
    }

    public init(maxClosedHistory: Int = 10) {
        self.store = PinBoardStore(maxClosedHistory: maxClosedHistory)
        super.init()
    }

    @discardableResult
    public func pin(
        backingStore: ImageBackingStore,
        document: CanvasDocument? = nil,
        atGlobalFrame globalFrame: CGRect? = nil
    ) -> UUID {
        let resolvedLogicalSize = Self.resolvedLogicalSize(backingStore: backingStore, document: document)
        let initialOrigin = Self.resolveInitialOrigin(
            requestedFrame: globalFrame,
            logicalSize: resolvedLogicalSize
        )

        let item = store.addPin(
            backingStore: backingStore,
            document: document,
            initialOrigin: initialOrigin
        )
        presentPanel(for: item)
        return item.id
    }

    @discardableResult
    public func pinFromPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        if let backing = Self.extractImageBacking(from: pasteboard) {
            pin(backingStore: backing)
            return true
        }

        if let text = pasteboard.string(forType: .string) {
            let isDark = Self.isDarkAppearance()
            if let backing = ClipboardContentRenderer.renderTextOrColorCard(text, darkMode: isDark) {
                pin(backingStore: backing)
                return true
            }
        }

        return false
    }

    @discardableResult
    public func reopenLastClosed() -> Bool {
        guard var reopened = store.reopenLastClosed() else {
            return false
        }

        let screens = NSScreen.screens
        if !screens.isEmpty {
            let currentFrame = reopened.lastFrameOnScreen.standardized
            let isOnAnyScreen = screens.contains { $0.visibleFrame.intersects(currentFrame) }
            if !isOnAnyScreen, let fallbackScreen = NSScreen.main ?? screens.first {
                let recentered = Self.recenteredFrame(currentFrame, in: fallbackScreen.visibleFrame)
                if let updated = store.updateFrame(id: reopened.id, frame: recentered) {
                    reopened = updated
                }
            }
        }

        presentPanel(for: reopened)
        return true
    }

    public func restoreAllClickThrough() {
        let restoredIDs = store.restoreAllClickThrough()
        for id in restoredIDs {
            if let item = store.pin(for: id) {
                panelsByID[id]?.apply(item: item)
            }
        }
    }

    public func invalidateAll() {
        ocrToken &+= 1
        ocrTask?.cancel()
        ocrTask = nil

        let panels = Array(panelsByID.values)
        panelsByID.removeAll()
        previousFrontmostAppBeforeEditing = nil
        for panel in panels {
            panel.pinDelegate = nil
            panel.invalidate()
            panel.orderOut(nil)
            panel.close()
        }
    }

    // MARK: - Pasteboard & Export Helpers

    public nonisolated static func compositedBackingStore(for item: PinItem) -> ImageBackingStore {
        CanvasCompositor.render(document: item.document, backingStore: item.backingStore)
    }

    public nonisolated static func extractTextForPin(item: PinItem) async throws -> OCRResult {
        let composited = compositedBackingStore(for: item)
        return try await VisionOCRService.recognizeText(in: composited)
    }

    public static let pasteboardPromiseController = PasteboardImagePromiseController()

    public static func copyTextToPasteboard(
        _ text: String,
        pasteboard: NSPasteboard = .general
    ) {
        pasteboardPromiseController.cancelPending(for: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    public static func copyImageToPasteboard(
        _ backing: ImageBackingStore,
        pasteboard: NSPasteboard = .general
    ) {
        pasteboardPromiseController.cancelPending(for: pasteboard)
        guard let pngData = encodePNG(backing.cgImage, scaleFactor: backing.scaleFactor) else {
            return
        }
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)
    }

    public static func copyImageToPasteboardDeferred(
        _ backing: ImageBackingStore,
        pasteboard: NSPasteboard = .general
    ) {
        pasteboardPromiseController.copyImageDeferred(backing, pasteboard: pasteboard)
    }

    public static func flushPendingPasteboardIfNeeded(
        pasteboard: NSPasteboard = .general
    ) {
        pasteboardPromiseController.flushPendingIfNeeded(pasteboard: pasteboard)
    }

    @discardableResult
    public nonisolated static func saveImageToDesktopPNG(
        _ backing: ImageBackingStore,
        directory: URL? = nil,
        date: Date = Date()
    ) -> URL? {
        guard let pngData = encodePNG(backing.cgImage, scaleFactor: backing.scaleFactor) else {
            return nil
        }

        let fileManager = FileManager.default
        let targetDirectory = directory
            ?? fileManager.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)

        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: targetDirectory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                return nil
            }
        } else {
            do {
                try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }

        let tempURL = targetDirectory.appendingPathComponent(
            ".SnapSeal-\(UUID().uuidString).tmp",
            isDirectory: false
        )
        do {
            try pngData.write(to: tempURL, options: .withoutOverwriting)
        } catch {
            return nil
        }

        let timestamp = formatTimestamp(date)
        let baseName = "SnapSeal_\(timestamp)"
        let maxAttempts = 10_000

        for attempt in 1...maxAttempts {
            let fileName = attempt == 1 ? "\(baseName).png" : "\(baseName)-\(attempt).png"
            let candidateURL = targetDirectory.appendingPathComponent(fileName, isDirectory: false)
            let renameStatus: Int32 = tempURL.withUnsafeFileSystemRepresentation { tempPath in
                guard let tempPath else {
                    errno = EINVAL
                    return -1
                }
                return candidateURL.withUnsafeFileSystemRepresentation { destPath in
                    guard let destPath else {
                        errno = EINVAL
                        return -1
                    }
                    return renamex_np(tempPath, destPath, UInt32(RENAME_EXCL))
                }
            }

            if renameStatus == 0 {
                return candidateURL
            }
            if errno == EEXIST {
                continue
            }
            break
        }

        tempURL.withUnsafeFileSystemRepresentation { tempPath in
            if let tempPath {
                _ = unlink(tempPath)
            }
        }
        return nil
    }

    public static func saveImageToDesktopPNGAsync(
        _ backing: ImageBackingStore,
        directory: URL? = nil,
        date: Date = Date(),
        onComplete: (@MainActor @Sendable (URL?) -> Void)? = nil
    ) {
        Task.detached(priority: .userInitiated) {
            let savedURL = saveImageToDesktopPNG(backing, directory: directory, date: date)
            if let onComplete {
                await MainActor.run {
                    onComplete(savedURL)
                }
            }
        }
    }

    public nonisolated static func encodePNG(_ cgImage: CGImage, scaleFactor: CGFloat = 1.0) -> Data? {
        let safeScale = (scaleFactor.isFinite && scaleFactor >= 1.0) ? scaleFactor : 1.0
        let dpi = 72.0 * Double(safeScale)

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyPNGCompressionFilter: IMAGEIO_PNG_FILTER_SUB
            ]
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    public nonisolated static func encodeUncompressedTIFF(_ cgImage: CGImage, scaleFactor: CGFloat = 1.0) -> Data? {
        let safeScale = (scaleFactor.isFinite && scaleFactor >= 1.0) ? scaleFactor : 1.0
        let dpi = 72.0 * Double(safeScale)

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.tiff.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFCompression: 1
            ]
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    internal static func extractImageBacking(from pasteboard: NSPasteboard) -> ImageBackingStore? {
        if let pngData = pasteboard.data(forType: .png),
           let backing = decodeImageBacking(from: pngData) {
            return backing
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let backing = decodeImageBacking(from: tiffData) {
            return backing
        }
        return nil
    }

    internal static func makeUniqueScreenshotURL(
        in directory: URL,
        date: Date,
        fileManager: FileManager = .default
    ) -> URL {
        let timestamp = formatTimestamp(date)
        let baseName = "SnapSeal_\(timestamp)"
        let initialCandidate = directory.appendingPathComponent("\(baseName).png", isDirectory: false)
        if !fileManager.fileExists(atPath: initialCandidate.path) {
            return initialCandidate
        }

        var suffix = 2
        while true {
            let candidate = directory.appendingPathComponent("\(baseName)-\(suffix).png", isDirectory: false)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            suffix += 1
        }
    }

    // MARK: - PinPanelDelegate

    func pinPanelDidMove(_ panel: PinPanel, to frame: CGRect) {
        store.updateFrame(id: panel.pinID, frame: frame)
    }

    func pinPanel(_ panel: PinPanel, didScrollZoomBy factor: CGFloat, anchorGlobalPoint: CGPoint) {
        if let updated = store.adjustZoom(
            id: panel.pinID,
            factor: factor,
            anchorGlobalPoint: anchorGlobalPoint
        ) {
            panel.apply(item: updated)
        }
    }

    func pinPanel(_ panel: PinPanel, didAdjustOpacityBy delta: CGFloat) {
        if let updated = store.adjustOpacity(id: panel.pinID, delta: delta) {
            panel.apply(item: updated)
        }
    }

    func pinPanelDidToggleCollapse(_ panel: PinPanel) {
        let wasEditing = hasEditingPin
        if let updated = store.toggleCollapse(id: panel.pinID) {
            panel.apply(item: updated)
        }
        syncAppActivationForEditingTransition(wasEditing: wasEditing)
    }

    func pinPanelDidToggleClickThrough(_ panel: PinPanel) {
        let wasEditing = hasEditingPin
        if let updated = store.toggleClickThrough(id: panel.pinID) {
            panel.apply(item: updated)
        }
        syncAppActivationForEditingTransition(wasEditing: wasEditing)
    }

    func pinPanelDidToggleEditing(_ panel: PinPanel) {
        guard let current = store.pin(for: panel.pinID) else { return }
        let wasEditing = hasEditingPin
        if !current.isEditing {
            let otherEditingIDs = store.activePins
                .filter { $0.id != panel.pinID && $0.isEditing }
                .map(\.id)
            for otherID in otherEditingIDs {
                if let exited = store.setEditing(id: otherID, isEditing: false) {
                    panelsByID[otherID]?.apply(item: exited)
                }
            }
        }
        if let updated = store.toggleEditing(id: panel.pinID) {
            if !wasEditing && updated.isEditing {
                syncAppActivationForEditingTransition(wasEditing: false)
            }
            panel.apply(item: updated)
            if wasEditing && !hasEditingPin {
                syncAppActivationForEditingTransition(wasEditing: true)
            }
        }
    }

    func pinPanel(_ panel: PinPanel, didUpdateDocument document: CanvasDocument) {
        store.updateDocument(id: panel.pinID, document: document)
    }

    func pinPanelDidRequestCopy(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        Self.copyImageToPasteboardDeferred(Self.compositedBackingStore(for: item))
    }

    func pinPanelDidRequestSave(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        let composited = Self.compositedBackingStore(for: item)
        Self.saveImageToDesktopPNGAsync(composited) { savedURL in
            if savedURL == nil {
                NSSound.beep()
            }
        }
    }

    func pinPanelDidRequestOCR(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        ocrTask?.cancel()
        ocrToken &+= 1
        let token = ocrToken

        ocrTask = Task { @MainActor [weak self] in
            do {
                let result = try await Self.extractTextForPin(item: item)
                guard let self, !Task.isCancelled, self.ocrToken == token else { return }
                self.ocrTask = nil
                if !result.fullText.isEmpty {
                    Self.copyTextToPasteboard(result.fullText)
                    self.onShowHUDMessage?(
                        "Copied OCR text (\(result.fullText.count) chars)",
                        "text.viewfinder"
                    )
                } else {
                    self.onShowHUDMessage?("No text detected", "text.viewfinder")
                }
            } catch is CancellationError {
                // Superseded or cancelled OCR request.
            } catch {
                guard let self, !Task.isCancelled, self.ocrToken == token else { return }
                self.ocrTask = nil
                self.onShowHUDMessage?("OCR failed", "exclamationmark.triangle")
                NSSound.beep()
            }
        }
    }

    func pinPanelDidRequestClose(_ panel: PinPanel) {
        let wasEditing = hasEditingPin
        panel.commitActiveInlineTextIfNeeded()
        panelsByID.removeValue(forKey: panel.pinID)
        panel.pinDelegate = nil
        panel.invalidate()
        panel.orderOut(nil)
        panel.close()
        store.closePin(id: panel.pinID)
        syncAppActivationForEditingTransition(wasEditing: wasEditing)
    }

    // MARK: - Private Helpers

    private func syncAppActivationForEditingTransition(wasEditing: Bool) {
        let isNowEditing = hasEditingPin
        if !wasEditing && isNowEditing {
            if previousFrontmostAppBeforeEditing == nil,
               let frontmost = NSWorkspace.shared.frontmostApplication,
               frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousFrontmostAppBeforeEditing = frontmost
            }
            NSApp?.activate(ignoringOtherApps: true)
        } else if wasEditing && !isNowEditing {
            restorePreviousFrontmostAppAfterEditing()
        }
    }

    private func restorePreviousFrontmostAppAfterEditing() {
        guard let app = previousFrontmostAppBeforeEditing else { return }
        previousFrontmostAppBeforeEditing = nil
        if !app.isTerminated {
            _ = app.activate()
        }
    }

    private func presentPanel(for item: PinItem) {
        let panel = PinPanel(item: item)
        panel.pinDelegate = self
        panelsByID[item.id] = panel
        panel.orderFrontRegardless()
    }

    private static func isDarkAppearance() -> Bool {
        let app: NSApplication? = NSApp
        guard let effectiveAppearance = app?.effectiveAppearance else {
            return false
        }
        return effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private static func resolvedLogicalSize(
        backingStore: ImageBackingStore,
        document: CanvasDocument?
    ) -> CGSize {
        if let docSize = document?.logicalSize,
           docSize.width.isFinite, docSize.height.isFinite,
           docSize.width > 0, docSize.height > 0 {
            return docSize
        }
        return backingStore.logicalSize
    }

    private static func resolveInitialOrigin(
        requestedFrame: CGRect?,
        logicalSize: CGSize
    ) -> CGPoint {
        if let requestedFrame {
            let standardized = requestedFrame.standardized
            return CGPoint(
                x: standardized.origin.x.isFinite ? standardized.origin.x : 0,
                y: standardized.origin.y.isFinite ? standardized.origin.y : 0
            )
        }

        let mouse = NSEvent.mouseLocation
        let safeMouseX = mouse.x.isFinite ? mouse.x : 0
        let safeMouseY = mouse.y.isFinite ? mouse.y : 0
        let safeWidth = (logicalSize.width.isFinite && logicalSize.width > 0) ? logicalSize.width : 1
        let safeHeight = (logicalSize.height.isFinite && logicalSize.height > 0) ? logicalSize.height : 1

        var origin = CGPoint(
            x: safeMouseX - safeWidth * 0.5,
            y: safeMouseY - safeHeight * 0.5
        )

        let mousePoint = CGPoint(x: safeMouseX, y: safeMouseY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mousePoint) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            if visible.width >= safeWidth {
                origin.x = min(max(origin.x, visible.minX), visible.maxX - safeWidth)
            } else {
                origin.x = visible.minX
            }
            if visible.height >= safeHeight {
                origin.y = min(max(origin.y, visible.minY), visible.maxY - safeHeight)
            } else {
                origin.y = visible.maxY - safeHeight
            }
        }

        return CGPoint(
            x: origin.x.isFinite ? origin.x : 0,
            y: origin.y.isFinite ? origin.y : 0
        )
    }

    private static func recenteredFrame(_ frame: CGRect, in visible: CGRect) -> CGRect {
        let width = frame.width
        let height = frame.height
        let x = visible.width >= width ? (visible.midX - width * 0.5) : visible.minX
        let y = visible.height >= height ? (visible.midY - height * 0.5) : (visible.maxY - height)
        return CGRect(
            x: x.isFinite ? x : visible.minX,
            y: y.isFinite ? y : visible.minY,
            width: width,
            height: height
        ).standardized
    }

    private static func decodeImageBacking(from data: Data) -> ImageBackingStore? {
        guard !data.isEmpty else { return nil }

        let source = CGImageSourceCreateWithData(data as CFData, nil)
        let sourceImage = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        let dpiScale = source.flatMap { scaleFactorFromImageSource($0) }

        if let sourceImage, let dpiScale {
            return ImageBackingStore(cgImage: sourceImage, scaleFactor: dpiScale)
        }

        let bitmapRep = NSBitmapImageRep(data: data)
        guard let cgImage = sourceImage ?? bitmapRep?.cgImage else {
            return nil
        }

        let scaleFactor = dpiScale
            ?? bitmapRep.flatMap { scaleFactorFromBitmapRep($0) }
            ?? 1.0
        return ImageBackingStore(cgImage: cgImage, scaleFactor: scaleFactor)
    }

    private static func scaleFactorFromImageSource(_ source: CGImageSource) -> CGFloat? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let dpiWidth = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue,
              dpiWidth.isFinite,
              dpiWidth > 0 else {
            return nil
        }
        return normalizeScaleFactor(CGFloat(dpiWidth / 72.0))
    }

    private static func scaleFactorFromBitmapRep(_ bitmapRep: NSBitmapImageRep) -> CGFloat? {
        guard bitmapRep.pixelsWide > 0,
              bitmapRep.size.width.isFinite,
              bitmapRep.size.width > 0 else {
            return nil
        }
        let derived = CGFloat(bitmapRep.pixelsWide) / bitmapRep.size.width
        guard derived.isFinite, derived > 0 else {
            return nil
        }
        return normalizeScaleFactor(derived)
    }

    private static func normalizeScaleFactor(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite, raw > 0 else { return 1.0 }
        // Snap tiny metric rounding drift from PNG pHYs (pixels-per-meter) back to exact Retina scales.
        let halfStep = (raw * 2.0).rounded() / 2.0
        let normalized = abs(raw - halfStep) < 0.02 ? halfStep : raw
        return max(1.0, normalized)
    }

    private nonisolated static func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }
}
