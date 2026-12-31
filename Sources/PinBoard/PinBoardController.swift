import AppKit
import CanvasModel
import CanvasRender
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os
import QuartzCore
import RedactionCore
import UniformTypeIdentifiers

internal enum ZoomEventKind: Equatable, Sendable {
    case magnify
    case smartMagnify
    case scrollWheel
}

internal struct ZoomEventDeduplicator: Sendable {
    private var lastMagnifyTimestamp: TimeInterval?
    private var lastSmartMagnifyTimestamp: TimeInterval?
    private var lastScrollTimestamp: TimeInterval?

    mutating func reset() {
        lastMagnifyTimestamp = nil
        lastSmartMagnifyTimestamp = nil
        lastScrollTimestamp = nil
    }

    func isDuplicate(kind: ZoomEventKind, timestamp: TimeInterval) -> Bool {
        guard timestamp.isFinite else { return false }
        let last: TimeInterval?
        switch kind {
        case .magnify:
            last = lastMagnifyTimestamp
        case .smartMagnify:
            last = lastSmartMagnifyTimestamp
        case .scrollWheel:
            last = lastScrollTimestamp
        }
        guard let last else { return false }
        return abs(last - timestamp) < 1e-6
    }

    mutating func recordHandled(kind: ZoomEventKind, timestamp: TimeInterval) {
        guard timestamp.isFinite else { return }
        switch kind {
        case .magnify:
            lastMagnifyTimestamp = timestamp
        case .smartMagnify:
            lastSmartMagnifyTimestamp = timestamp
        case .scrollWheel:
            lastScrollTimestamp = timestamp
        }
    }
}

/// Manages floating desktop pins, clipboard pinning/copying, Retina PNG export, and recently-closed reopen.
@MainActor
public final class PinBoardController: NSObject, PinPanelDelegate {
    internal typealias ImageCompositor = @Sendable (CanvasDocument, ImageBackingStore) throws -> ImageBackingStore
    internal typealias FeedbackBeep = @MainActor () -> Void

    public var onShowHUDMessage: (@MainActor (String, String?) -> Void)?
    public var onStateDidChange: (@MainActor () -> Void)?
    public var ignoredFrontmostPIDs: Set<pid_t> = []

    private static let zoomLogger = Logger(subsystem: "com.vanxq.SnapSeal", category: "PinZoom")

    @MainActor
    private final class GestureTapBox {
        weak var controller: PinBoardController?
        var tap: CFMachPort?
    }

    private struct MonitorCleanupBox: @unchecked Sendable {
        let localMonitor: Any?
        let globalMonitor: Any?
        let gestureTap: CFMachPort?
        let gestureRunLoopSource: CFRunLoopSource?
        let gestureTapBoxPointer: UnsafeMutableRawPointer?

        func removeAllOnMainThread() {
            if let localMonitor {
                NSEvent.removeMonitor(localMonitor)
            }
            if let globalMonitor {
                NSEvent.removeMonitor(globalMonitor)
            }
            if let gestureTap {
                CGEvent.tapEnable(tap: gestureTap, enable: false)
            }
            if let gestureRunLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), gestureRunLoopSource, .commonModes)
            }
            if let gestureTap {
                CFMachPortInvalidate(gestureTap)
            }
            if let gestureTapBoxPointer {
                Unmanaged<GestureTapBox>.fromOpaque(gestureTapBoxPointer).release()
            }
        }
    }

    private struct PendingMemoryClose {
        let token: UInt64
        let item: PinItem
    }

    private var store: PinBoardStore
    private let closedPinArchiveStore: ClosedPinArchiveStore?
    private let memoryArchiveQueue = DispatchQueue(label: "com.snapseal.closed-pins.memory", qos: .userInitiated)
    private let compositor: ImageCompositor
    private let redactionConfigProvider: @MainActor () -> RedactionConfig
    private let feedbackBeep: FeedbackBeep
    private var panelsByID: [UUID: PinPanel] = [:]
    nonisolated(unsafe) private var localZoomEventMonitor: Any?
    nonisolated(unsafe) private var globalZoomEventMonitor: Any?
    nonisolated(unsafe) private var gestureEventTap: CFMachPort?
    nonisolated(unsafe) private var gestureEventRunLoopSource: CFRunLoopSource?
    nonisolated(unsafe) private var gestureTapBoxPointer: UnsafeMutableRawPointer?
    private var zoomEventDeduplicator = ZoomEventDeduplicator()
    private var previousFrontmostAppBeforeEditing: NSRunningApplication?
    private var ocrTask: Task<Void, Never>?
    private var ocrToken: UInt64 = 0
    private var pendingMemoryCloseToken: UInt64 = 0
    private var pendingMemoryCloseItems: [PendingMemoryClose] = []
    private var inFlightArchiveCount: Int = 0
    private var inFlightSaveCount: Int = 0
    private var archiveDrainWaiters: [CheckedContinuation<Void, Never>] = []

    private var hasEditingPin: Bool {
        store.activePins.contains { $0.isEditing }
    }

    public var activePinCount: Int {
        store.activePins.count
    }

    public var closedHistoryCount: Int {
        if let archiveStore = closedPinArchiveStore {
            return archiveStore.cachedCount()
        }
        let total = store.closedHistoryCount + pendingMemoryCloseItems.count
        return store.maxClosedHistory > 0 ? min(store.maxClosedHistory, total) : 0
    }

    public var canReopenClosedPin: Bool {
        closedHistoryCount > 0
    }

    public var clickThroughPinCount: Int {
        store.activePins.reduce(0) { $0 + ($1.isClickThrough ? 1 : 0) }
    }

    public var hasInFlightBackgroundWork: Bool {
        inFlightArchiveCount > 0
            || inFlightSaveCount > 0
            || ocrTask != nil
            || Self.pasteboardPromiseController.hasActivePreEncodeOrPending
    }

    public convenience init(
        maxClosedHistory: Int = 10,
        maxClosedHistoryBytes: Int = 32 * 1024 * 1024,
        closedPinArchiveStore: ClosedPinArchiveStore? = nil
    ) {
        self.init(
            maxClosedHistory: maxClosedHistory,
            maxClosedHistoryBytes: maxClosedHistoryBytes,
            closedPinArchiveStore: closedPinArchiveStore,
            compositor: { document, backingStore in
                try CanvasCompositor.render(document: document, backingStore: backingStore)
            },
            redactionConfigProvider: { RedactionConfigStore.shared.currentResult().config }
        )
    }

    internal init(
        maxClosedHistory: Int = 10,
        maxClosedHistoryBytes: Int = 32 * 1024 * 1024,
        closedPinArchiveStore: ClosedPinArchiveStore? = nil,
        compositor: @escaping ImageCompositor,
        redactionConfigProvider: @escaping @MainActor () -> RedactionConfig = { RedactionConfigStore.shared.currentResult().config },
        feedbackBeep: @escaping FeedbackBeep = { UIFeedbackRuntime.beep() }
    ) {
        self.closedPinArchiveStore = closedPinArchiveStore
        self.compositor = compositor
        self.redactionConfigProvider = redactionConfigProvider
        self.feedbackBeep = feedbackBeep
        self.store = PinBoardStore(
            maxClosedHistory: closedPinArchiveStore == nil ? maxClosedHistory : 0,
            maxClosedHistoryBytes: maxClosedHistoryBytes
        )
        super.init()
    }

    deinit {
        let cleanup = MonitorCleanupBox(
            localMonitor: localZoomEventMonitor,
            globalMonitor: globalZoomEventMonitor,
            gestureTap: gestureEventTap,
            gestureRunLoopSource: gestureEventRunLoopSource,
            gestureTapBoxPointer: gestureTapBoxPointer
        )
        if cleanup.localMonitor != nil
            || cleanup.globalMonitor != nil
            || cleanup.gestureTap != nil
            || cleanup.gestureRunLoopSource != nil
            || cleanup.gestureTapBoxPointer != nil {
            if Thread.isMainThread {
                cleanup.removeAllOnMainThread()
            } else {
                DispatchQueue.main.async {
                    cleanup.removeAllOnMainThread()
                }
            }
        }
    }

    internal func pin(for id: UUID) -> PinItem? {
        store.pin(for: id)
    }

    public var closedHistoryBytes: Int {
        closedPinArchiveStore?.cachedTotalStoredBytes() ?? store.closedHistoryBytes
    }

    public func waitForInFlightArchives() async {
        if let archiveStore = closedPinArchiveStore {
            await archiveStore.waitForPendingWrites()
        }
        if inFlightArchiveCount > 0 {
            await withCheckedContinuation { continuation in
                if inFlightArchiveCount == 0 {
                    continuation.resume()
                } else {
                    archiveDrainWaiters.append(continuation)
                }
            }
        }
    }

    @discardableResult
    public func pin(
        backingStore: ImageBackingStore,
        document: CanvasDocument? = nil,
        atGlobalFrame globalFrame: CGRect? = nil
    ) -> UUID {
        let resolvedLogicalSize = Self.resolvedLogicalSize(backingStore: backingStore, document: document)
        let targetVisibleFrame = Self.targetScreenVisibleFrame(for: globalFrame)
        let initialZoom = Self.clampedInitialZoom(
            forLogicalSize: resolvedLogicalSize,
            screenVisibleFrame: targetVisibleFrame
        )
        let displayedSize = CGSize(
            width: resolvedLogicalSize.width * initialZoom,
            height: resolvedLogicalSize.height * initialZoom
        )
        let initialOrigin = Self.resolveInitialOrigin(
            requestedFrame: globalFrame,
            logicalSize: displayedSize
        )

        let item = store.addPin(
            backingStore: backingStore,
            document: document,
            initialOrigin: initialOrigin,
            initialZoom: initialZoom
        )
        presentPanel(for: item)
        onStateDidChange?()
        return item.id
    }

    /// Computes an initial zoom factor `<= 1.0` for oversized/tall pins (such as stitched
    /// scrolling captures) so they fit comfortably within 80% of screen height without clipping off-screen.
    internal nonisolated static func clampedInitialZoom(
        forLogicalSize logicalSize: CGSize,
        screenVisibleFrame: CGRect?
    ) -> CGFloat {
        guard let visible = screenVisibleFrame,
              visible.width > 0, visible.height > 0,
              logicalSize.width > 0, logicalSize.height > 0 else {
            return 1.0
        }
        let maxW = visible.width * 0.90
        let maxH = visible.height * 0.80
        guard logicalSize.width > maxW || logicalSize.height > maxH else {
            return 1.0
        }
        let fitZoom = min(maxW / logicalSize.width, maxH / logicalSize.height)
        guard fitZoom.isFinite, fitZoom > 0 else { return 1.0 }
        return min(1.0, max(PinItem.minZoom, fitZoom))
    }

    private static func targetScreenVisibleFrame(for requestedFrame: CGRect?) -> CGRect? {
        if let requestedFrame,
           requestedFrame.width > 0,
           requestedFrame.height > 0 {
            let center = CGPoint(x: requestedFrame.midX, y: requestedFrame.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return screen.visibleFrame
            }
        }
        return (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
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
        let reopenedItem: PinItem?
        if let archiveStore = closedPinArchiveStore {
            var materialized: PinItem?
            while let record = archiveStore.popLatest() {
                if let item = record.materializePinItem() {
                    materialized = store.addRestoredPin(item)
                    break
                }
            }
            reopenedItem = materialized
        } else if let pending = pendingMemoryCloseItems.popLast() {
            reopenedItem = store.addRestoredPin(pending.item)
        } else {
            reopenedItem = store.reopenLastClosed()
        }

        guard var reopened = reopenedItem else {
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
        onStateDidChange?()
        return true
    }

    public func restoreAllClickThrough() {
        let restoredIDs = store.restoreAllClickThrough()
        for id in restoredIDs {
            if let item = store.pin(for: id) {
                panelsByID[id]?.apply(item: item)
            }
        }
        if !restoredIDs.isEmpty {
            onStateDidChange?()
        }
    }

    public func invalidateAll() {
        ocrToken &+= 1
        ocrTask?.cancel()
        ocrTask = nil

        let panels = Array(panelsByID.values)
        panelsByID.removeAll()
        teardownZoomEventMonitorsIfNeeded()
        previousFrontmostAppBeforeEditing = nil
        for panel in panels {
            panel.pinDelegate = nil
            panel.invalidate()
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        if !panels.isEmpty {
            CATransaction.flush()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    // MARK: - Pasteboard & Export Helpers

    public nonisolated static func compositedBackingStore(for item: PinItem) throws -> ImageBackingStore {
        try CanvasCompositor.render(document: item.document, backingStore: item.backingStore)
    }

    internal nonisolated static func compositedBackingStore(
        for item: PinItem,
        compositor: ImageCompositor
    ) throws -> ImageBackingStore {
        try compositor(item.document, item.backingStore)
    }

    public nonisolated static func extractTextForPin(item: PinItem) async throws -> OCRResult {
        try await extractTextForPin(
            item: item,
            compositor: { document, backingStore in
                try CanvasCompositor.render(document: document, backingStore: backingStore)
            },
            ocrRecognizer: { backing in
                try await VisionOCRService.recognizeText(in: backing)
            }
        )
    }

    internal nonisolated static func extractTextForPin(
        item: PinItem,
        compositor: ImageCompositor,
        ocrRecognizer: @Sendable (ImageBackingStore) async throws -> OCRResult
    ) async throws -> OCRResult {
        let composited = try compositedBackingStore(for: item, compositor: compositor)
        return try await ocrRecognizer(composited)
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
            panel.applyZoom(item: updated)
        }
    }

    func pinPanelDidResetZoom(_ panel: PinPanel, anchorGlobalPoint: CGPoint) {
        if let updated = store.setZoom(
            id: panel.pinID,
            zoom: 1.0,
            anchorGlobalPoint: anchorGlobalPoint
        ) {
            panel.applyZoom(item: updated)
        }
    }

    func pinPanel(_ panel: PinPanel, didAdjustOpacityBy delta: CGFloat) {
        if let updated = store.adjustOpacity(id: panel.pinID, delta: delta) {
            panel.applyOpacity(item: updated)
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
            onStateDidChange?()
        }
        syncAppActivationForEditingTransition(wasEditing: wasEditing)
    }

    func pinPanelDidToggleEditing(_ panel: PinPanel) {
        guard let current = store.pin(for: panel.pinID) else { return }
        let wasEditing = hasEditingPin
        let clickThroughBefore = clickThroughPinCount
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
            if clickThroughPinCount != clickThroughBefore {
                onStateDidChange?()
            }
        }
    }

    func pinPanel(_ panel: PinPanel, didUpdateDocument document: CanvasDocument) {
        store.updateDocument(id: panel.pinID, document: document)
    }

    func pinPanelDidRequestCopy(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        if handleInteractiveRedactionGuardIfBlocked(for: item, panel: panel, action: .copy) {
            return
        }
        _ = copyCompositedPin(item)
    }

    func pinPanelDidRequestSave(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        if handleInteractiveRedactionGuardIfBlocked(for: item, panel: panel, action: .save) {
            return
        }
        saveCompositedPin(item)
    }

    func pinPanelDidConfirmGuardedCopy(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        _ = copyCompositedPin(item, allowConfirmedUncoveredSecrets: true)
    }

    func pinPanelDidConfirmGuardedSave(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        saveCompositedPin(item, allowConfirmedUncoveredSecrets: true)
    }

    func pinPanelDidRequestOCR(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        runOCRForPin(item)
    }

    /// Evaluates the unified fail-closed redaction export guard for interactive pin shortcuts/menus.
    /// When blocked, prevents immediate export, opens the pin's editor toolbar (if not already open),
    /// and displays the exact same fail-closed guard banner inside `AnnotationCanvasView`.
    private func handleInteractiveRedactionGuardIfBlocked(
        for item: PinItem,
        panel: PinPanel,
        action: HighRiskExportAction
    ) -> Bool {
        let decision = evaluatePinExportGuard(for: item, allowConfirmedUncoveredSecrets: false)
        guard case .block(let reason) = decision else {
            return false
        }

        reportRedactionGuardBlocked(reason, action: action == .copy ? "copy" : "save")
        if !item.isEditing {
            pinPanelDidToggleEditing(panel)
        }
        panel.triggerGuardedExportInEditor(action: action)
        return true
    }

    private func evaluatePinExportGuard(
        for item: PinItem,
        allowConfirmedUncoveredSecrets: Bool
    ) -> RedactionExportGuardDecision {
        let guardEnabled = redactionConfigProvider().enableHighRiskCopyGuard
        let decision = item.document.evaluateRedactionExportGuard(guardEnabled: guardEnabled)
        switch decision {
        case .allow:
            return .allow
        case .block(.uncoveredHighRisk) where allowConfirmedUncoveredSecrets:
            // Only permitted when scan state is verified `.succeeded` for this exact document ID.
            if item.document.redactionScanState.isVerifiedSucceeded(forDocumentID: item.document.id) {
                return .allow
            }
            return .block(.scanUnverified)
        case .block(let reason):
            return .block(reason)
        }
    }

    private func reportRedactionGuardBlocked(_ reason: RedactionExportBlockReason, action: String) {
        let message: String
        switch reason {
        case .uncoveredHighRisk(let count):
            let noun = count == 1 ? "secret" : "secrets"
            message = "Blocked \(action): \(count) unredacted high-risk \(noun)"
        case .scanPending:
            message = "Blocked \(action): redaction scan in progress"
        case .scanFailed:
            message = "Blocked \(action): redaction scan failed — retry in editor"
        case .scanCancelled:
            message = "Blocked \(action): redaction scan cancelled — retry in editor"
        case .scanUnverified:
            message = "Blocked \(action): redaction scan required before export"
        }
        onShowHUDMessage?(message, "exclamationmark.shield")
        feedbackBeep()
    }

    @discardableResult
    internal func copyCompositedPin(
        _ item: PinItem,
        pasteboard: NSPasteboard = .general,
        allowConfirmedUncoveredSecrets: Bool = false
    ) -> Bool {
        if case .block(let reason) = evaluatePinExportGuard(
            for: item,
            allowConfirmedUncoveredSecrets: allowConfirmedUncoveredSecrets
        ) {
            reportRedactionGuardBlocked(reason, action: "copy")
            return false
        }
        do {
            let composited = try compositor(item.document, item.backingStore)
            Self.copyImageToPasteboardDeferred(composited, pasteboard: pasteboard)
            return true
        } catch {
            reportCompositingFailure(error, action: "copy")
            return false
        }
    }

    internal func saveCompositedPin(
        _ item: PinItem,
        directory: URL? = nil,
        date: Date = Date(),
        allowConfirmedUncoveredSecrets: Bool = false,
        onComplete: (@MainActor @Sendable (URL?) -> Void)? = nil
    ) {
        if case .block(let reason) = evaluatePinExportGuard(
            for: item,
            allowConfirmedUncoveredSecrets: allowConfirmedUncoveredSecrets
        ) {
            reportRedactionGuardBlocked(reason, action: "save")
            onComplete?(nil)
            return
        }
        let composited: ImageBackingStore
        do {
            composited = try compositor(item.document, item.backingStore)
        } catch {
            reportCompositingFailure(error, action: "save")
            onComplete?(nil)
            return
        }

        inFlightSaveCount += 1
        onStateDidChange?()
        Self.saveImageToDesktopPNGAsync(composited, directory: directory, date: date) { [weak self] savedURL in
            if savedURL == nil {
                if let self {
                    self.feedbackBeep()
                } else {
                    UIFeedbackRuntime.beep()
                }
            }
            if let self {
                self.inFlightSaveCount = max(0, self.inFlightSaveCount - 1)
                self.onStateDidChange?()
            }
            onComplete?(savedURL)
        }
    }

    internal func runOCRForPin(
        _ item: PinItem,
        pasteboard: NSPasteboard = .general,
        ocrRecognizer: (@Sendable (ImageBackingStore) async throws -> OCRResult)? = nil,
        onComplete: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        ocrTask?.cancel()
        ocrToken &+= 1
        let token = ocrToken

        let composited: ImageBackingStore
        do {
            composited = try compositor(item.document, item.backingStore)
        } catch {
            ocrTask = nil
            reportCompositingFailure(error, action: "OCR")
            onStateDidChange?()
            onComplete?(false)
            return
        }

        let recognizer: @Sendable (ImageBackingStore) async throws -> OCRResult = ocrRecognizer ?? { backing in
            try await VisionOCRService.recognizeText(in: backing)
        }

        ocrTask = Task { @MainActor [weak self] in
            do {
                let result = try await recognizer(composited)
                guard let self, !Task.isCancelled, self.ocrToken == token else {
                    onComplete?(false)
                    return
                }
                self.ocrTask = nil
                self.onStateDidChange?()
                if !result.fullText.isEmpty {
                    Self.copyTextToPasteboard(result.fullText, pasteboard: pasteboard)
                    self.onShowHUDMessage?(
                        "Copied OCR text (\(result.fullText.count) chars)",
                        "text.viewfinder"
                    )
                } else {
                    self.onShowHUDMessage?("No text detected", "text.viewfinder")
                }
                onComplete?(true)
            } catch is CancellationError {
                if let self, self.ocrToken == token {
                    self.ocrTask = nil
                    self.onStateDidChange?()
                }
                onComplete?(false)
            } catch {
                guard let self, !Task.isCancelled, self.ocrToken == token else {
                    onComplete?(false)
                    return
                }
                self.ocrTask = nil
                self.onStateDidChange?()
                self.onShowHUDMessage?("OCR failed", "exclamationmark.triangle")
                self.feedbackBeep()
                onComplete?(false)
            }
        }
        onStateDidChange?()
    }

    private func reportCompositingFailure(_ error: any Error, action: String) {
        let detail = (error as? LocalizedError)?.errorDescription
            ?? "Compositing failed; \(action) blocked."
        onShowHUDMessage?(detail, "exclamationmark.triangle")
        feedbackBeep()
    }

    func pinPanelDidRequestClose(_ panel: PinPanel) {
        _ = closePin(id: panel.pinID, compressInBackground: true)
    }

    @discardableResult
    internal func closePin(id: UUID, compressInBackground: Bool = false) -> PinItem? {
        let wasEditing = hasEditingPin
        if let panel = panelsByID.removeValue(forKey: id) {
            panel.commitActiveInlineTextIfNeeded()
            panel.pinDelegate = nil
            panel.invalidate()
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        teardownZoomEventMonitorsIfNeeded()

        let shouldCompressMemoryAsync = (closedPinArchiveStore == nil)
            && compressInBackground
            && store.maxClosedHistory > 0
            && store.maxClosedHistoryBytes > 0

        let removed: PinItem?
        if closedPinArchiveStore != nil || shouldCompressMemoryAsync {
            removed = store.removeActivePin(id: id)
        } else {
            removed = store.closePin(id: id)
        }

        syncAppActivationForEditingTransition(wasEditing: wasEditing)

        if store.activePins.isEmpty {
            CATransaction.flush()
            malloc_zone_pressure_relief(nil, 0)
        }

        if let removed, let archiveStore = closedPinArchiveStore {
            inFlightArchiveCount += 1
            onStateDidChange?()
            archiveStore.pushAsync(item: removed) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.completeBackgroundArchive()
                }
            }
        } else if let removed, shouldCompressMemoryAsync {
            pendingMemoryCloseToken &+= 1
            let token = pendingMemoryCloseToken
            pendingMemoryCloseItems.append(PendingMemoryClose(token: token, item: removed))
            inFlightArchiveCount += 1
            onStateDidChange?()

            memoryArchiveQueue.async { [weak self] in
                let record = ClosedPinRecord.compress(from: removed)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let idx = self.pendingMemoryCloseItems.firstIndex(where: { $0.token == token }) {
                        self.pendingMemoryCloseItems.remove(at: idx)
                        if let record {
                            self.store.appendClosedRecord(record)
                        }
                    }
                    self.completeBackgroundArchive()
                }
            }
        } else {
            onStateDidChange?()
        }
        return removed
    }

    private func completeBackgroundArchive() {
        inFlightArchiveCount = max(0, inFlightArchiveCount - 1)
        if inFlightArchiveCount == 0 {
            let waiters = archiveDrainWaiters
            archiveDrainWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
        onStateDidChange?()
        malloc_zone_pressure_relief(nil, 0)
    }

    // MARK: - Private Helpers

    private func syncAppActivationForEditingTransition(wasEditing: Bool) {
        let isNowEditing = hasEditingPin
        if !wasEditing && isNowEditing {
            if previousFrontmostAppBeforeEditing == nil,
               let frontmost = NSWorkspace.shared.frontmostApplication,
               frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier,
               !ignoredFrontmostPIDs.contains(frontmost.processIdentifier) {
                previousFrontmostAppBeforeEditing = frontmost
            }
            UIFeedbackRuntime.activateApp()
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
        let app: NSApplication? = NSApp
        guard app != nil else { return }
        let panel = PinPanel(item: item)
        panel.pinDelegate = self
        panelsByID[item.id] = panel
        UIFeedbackRuntime.orderFrontRegardless(panel)
        installZoomEventMonitorsIfNeeded()
    }

    private func installZoomEventMonitorsIfNeeded() {
        guard !panelsByID.isEmpty else { return }
        let eventMask: NSEvent.EventTypeMask = [.gesture, .magnify, .smartMagnify, .scrollWheel]

        if localZoomEventMonitor == nil {
            localZoomEventMonitor = NSEvent.addLocalMonitorForEvents(matching: eventMask) { [weak self] event in
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    guard let self else { return false }
                    return self.handleMonitoredZoomOrScrollEvent(event, source: "local")
                }
                return consumed ? nil : event
            }
        }

        if globalZoomEventMonitor == nil {
            globalZoomEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
                MainActor.assumeIsolated {
                    _ = self?.handleMonitoredZoomOrScrollEvent(event, source: "global")
                }
            }
        }

        if gestureEventTap == nil {
            installGestureEventTap()
        }
    }

    private func installGestureEventTap() {
        let gestureMask: CGEventMask =
            (CGEventMask(1) << NSEvent.EventType.gesture.rawValue)
            | (CGEventMask(1) << NSEvent.EventType.magnify.rawValue)
            | (CGEventMask(1) << NSEvent.EventType.smartMagnify.rawValue)

        let box = GestureTapBox()
        box.controller = self
        let userInfo = Unmanaged.passRetained(box).toOpaque()

        let callback: CGEventTapCallBack = { _, type, cgEvent, refcon in
            guard let refcon else {
                return Unmanaged.passUnretained(cgEvent)
            }
            let tapBox = Unmanaged<GestureTapBox>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout {
                MainActor.assumeIsolated {
                    if let tap = tapBox.tap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                }
                return Unmanaged.passUnretained(cgEvent)
            }
            if type == .tapDisabledByUserInput {
                return Unmanaged.passUnretained(cgEvent)
            }

            MainActor.assumeIsolated {
                tapBox.controller?.handleGestureTapCGEvent(type: type, cgEvent: cgEvent)
            }
            return Unmanaged.passUnretained(cgEvent)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: gestureMask,
            callback: callback,
            userInfo: userInfo
        ) else {
            Unmanaged<GestureTapBox>.fromOpaque(userInfo).release()
            Self.zoomLogger.notice("Failed to create listen-only gesture CGEventTap")
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            Unmanaged<GestureTapBox>.fromOpaque(userInfo).release()
            return
        }

        box.tap = tap
        gestureEventTap = tap
        gestureEventRunLoopSource = source
        gestureTapBoxPointer = userInfo
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        Self.zoomLogger.notice("Installed listen-only gesture CGEventTap")
    }

    private func teardownZoomEventMonitorsIfNeeded() {
        guard panelsByID.isEmpty else { return }
        let cleanup = MonitorCleanupBox(
            localMonitor: localZoomEventMonitor,
            globalMonitor: globalZoomEventMonitor,
            gestureTap: gestureEventTap,
            gestureRunLoopSource: gestureEventRunLoopSource,
            gestureTapBoxPointer: gestureTapBoxPointer
        )
        localZoomEventMonitor = nil
        globalZoomEventMonitor = nil
        gestureEventTap = nil
        gestureEventRunLoopSource = nil
        gestureTapBoxPointer = nil
        cleanup.removeAllOnMainThread()
        zoomEventDeduplicator.reset()
    }

    internal nonisolated static func extractRawGestureMagnification(
        typeRawValue: UInt32,
        cgEvent: CGEvent
    ) -> (delta: CGFloat, isCancelled: Bool)? {
        guard typeRawValue == UInt32(NSEvent.EventType.gesture.rawValue),
              let hidTypeField = CGEventField(rawValue: 110),
              let zoomDeltaField = CGEventField(rawValue: 113),
              let phaseField = CGEventField(rawValue: 132) else {
            return nil
        }
        // kIOHIDEventTypeZoom == 8
        guard cgEvent.getIntegerValueField(hidTypeField) == 8 else {
            return nil
        }
        let delta = CGFloat(cgEvent.getDoubleValueField(zoomDeltaField))
        let phaseRaw = cgEvent.getIntegerValueField(phaseField)
        let isCancelled = phaseRaw == Int64(NSEvent.Phase.cancelled.rawValue)
        return (delta, isCancelled)
    }

    private func handleGestureTapCGEvent(type: CGEventType, cgEvent: CGEvent) {
        guard !panelsByID.isEmpty else { return }

        if let nsEvent = NSEvent(cgEvent: cgEvent),
           nsEvent.type == .magnify || nsEvent.type == .smartMagnify {
            _ = handleMonitoredZoomOrScrollEvent(nsEvent, source: "cgTap")
            return
        }

        guard let rawMagnify = Self.extractRawGestureMagnification(
            typeRawValue: type.rawValue,
            cgEvent: cgEvent
        ) else {
            return
        }

        let timestampSeconds = Double(cgEvent.timestamp) / 1_000_000_000.0
        if zoomEventDeduplicator.isDuplicate(kind: .magnify, timestamp: timestampSeconds) {
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        guard let targetPanel = targetPinPanelForPointerEvent(
            at: mouseLocation,
            eventWindow: nil,
            requiresExpanded: true
        ) else {
            return
        }

        guard let factor = PinZoomGestureMath.magnificationZoomFactor(
            magnification: rawMagnify.delta,
            isCancelled: rawMagnify.isCancelled
        ) else {
            return
        }

        zoomEventDeduplicator.recordHandled(kind: .magnify, timestamp: timestampSeconds)
        pinPanel(targetPanel, didScrollZoomBy: factor, anchorGlobalPoint: mouseLocation)
    }

    private func handleMonitoredZoomOrScrollEvent(_ event: NSEvent, source: String) -> Bool {
        guard !panelsByID.isEmpty else { return false }

        let isLocal = (source == "local")
        let mouseLocation = NSEvent.mouseLocation

        switch event.type {
        case .magnify:
            if zoomEventDeduplicator.isDuplicate(kind: .magnify, timestamp: event.timestamp) {
                return isLocal
            }
            guard let targetPanel = targetPinPanelForPointerEvent(
                at: mouseLocation,
                eventWindow: isLocal ? event.window : nil,
                requiresExpanded: true
            ) else {
                return false
            }
            let handled = targetPanel.handleMagnifyEvent(event, anchorGlobalPoint: mouseLocation)
            if handled {
                zoomEventDeduplicator.recordHandled(kind: .magnify, timestamp: event.timestamp)
                Self.zoomLogger.debug("Handled pin zoom/scroll via \(source, privacy: .public) type=\(event.type.rawValue)")
            }
            return handled

        case .smartMagnify:
            if zoomEventDeduplicator.isDuplicate(kind: .smartMagnify, timestamp: event.timestamp) {
                return isLocal
            }
            guard let targetPanel = targetPinPanelForPointerEvent(
                at: mouseLocation,
                eventWindow: isLocal ? event.window : nil,
                requiresExpanded: true
            ) else {
                return false
            }
            let handled = targetPanel.handleSmartMagnifyEvent(event, anchorGlobalPoint: mouseLocation)
            if handled {
                zoomEventDeduplicator.recordHandled(kind: .smartMagnify, timestamp: event.timestamp)
                Self.zoomLogger.debug("Handled pin zoom/scroll via \(source, privacy: .public) type=\(event.type.rawValue)")
            }
            return handled

        case .scrollWheel:
            if zoomEventDeduplicator.isDuplicate(kind: .scrollWheel, timestamp: event.timestamp) {
                return isLocal
            }
            guard let targetPanel = targetPinPanelForPointerEvent(
                at: mouseLocation,
                eventWindow: isLocal ? event.window : nil,
                requiresExpanded: false
            ) else {
                return false
            }
            let handled = targetPanel.handleScrollWheelEvent(event, anchorGlobalPoint: mouseLocation)
            if handled {
                zoomEventDeduplicator.recordHandled(kind: .scrollWheel, timestamp: event.timestamp)
                Self.zoomLogger.debug("Handled pin zoom/scroll via \(source, privacy: .public) type=\(event.type.rawValue)")
            }
            return handled

        case .gesture:
            // Validate HID zoom subtype BEFORE deduplication or consuming so non-zoom
            // gestures (rotate/swipe) are never accidentally swallowed.
            guard let cgEvent = event.cgEvent,
                  let rawMagnify = Self.extractRawGestureMagnification(
                    typeRawValue: cgEvent.type.rawValue,
                    cgEvent: cgEvent
                  ) else {
                return false
            }
            if zoomEventDeduplicator.isDuplicate(kind: .magnify, timestamp: event.timestamp) {
                return isLocal
            }
            guard let targetPanel = targetPinPanelForPointerEvent(
                at: mouseLocation,
                eventWindow: isLocal ? event.window : nil,
                requiresExpanded: true
            ),
            let factor = PinZoomGestureMath.magnificationZoomFactor(
                magnification: rawMagnify.delta,
                isCancelled: rawMagnify.isCancelled
            ) else {
                return false
            }
            zoomEventDeduplicator.recordHandled(kind: .magnify, timestamp: event.timestamp)
            pinPanel(targetPanel, didScrollZoomBy: factor, anchorGlobalPoint: mouseLocation)
            Self.zoomLogger.debug("Handled pin zoom/scroll via \(source, privacy: .public) type=\(event.type.rawValue)")
            return true

        default:
            return false
        }
    }

    private func targetPinPanelForPointerEvent(
        at globalPoint: CGPoint,
        eventWindow: NSWindow?,
        requiresExpanded: Bool
    ) -> PinPanel? {
        guard globalPoint.x.isFinite, globalPoint.y.isFinite else { return nil }

        let hitWindowNumber = NSWindow.windowNumber(
            at: globalPoint,
            belowWindowWithWindowNumber: 0
        )

        if hitWindowNumber > 0 {
            for (id, panel) in panelsByID where panel.windowNumber == hitWindowNumber {
                guard !panel.isCurrentlyEditing,
                      let item = store.pin(for: id),
                      !item.isClickThrough,
                      (!requiresExpanded || !item.isCollapsed) else {
                    return nil
                }
                return panel
            }
            return nil
        }

        if let panel = eventWindow as? PinPanel,
           panelsByID[panel.pinID] === panel,
           !panel.isCurrentlyEditing,
           let item = store.pin(for: panel.pinID),
           !item.isClickThrough,
           (!requiresExpanded || !item.isCollapsed),
           panel.frame.contains(globalPoint) {
            return panel
        }

        return nil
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
