import AppKit
import CanvasModel
import Darwin
import Foundation
import ImageIO

/// Thread-safe state box coordinating background PNG pre-encoding with synchronous
/// AppKit pasteboard data-provider callbacks (`NSPasteboardItemDataProvider`).
internal final class DeferredImageEncodingBox: @unchecked Sendable {
    private enum EncodingState {
        case pending
        case inProgress
        case finished(Data?)
        case cancelled
    }

    private let condition = NSCondition()
    private var backing: ImageBackingStore?
    private var scaleFactor: CGFloat
    private var state: EncodingState = .pending

    init(backing: ImageBackingStore) {
        self.backing = backing
        self.scaleFactor = backing.scaleFactor
    }

    /// Runs on a `.userInitiated` background task immediately after registering the promise.
    func runBackgroundPreEncode() {
        let backingToEncode: ImageBackingStore? = withConditionLock {
            guard case .pending = state, let currentBacking = backing else {
                return nil
            }
            state = .inProgress
            return currentBacking
        }

        guard let backingToEncode else { return }

        let encoded = PinBoardController.encodePNG(
            backingToEncode.cgImage,
            scaleFactor: backingToEncode.scaleFactor
        )

        withConditionLock {
            if case .inProgress = state {
                state = .finished(encoded)
            }
            // Immediately drop uncompressed 32-bit RGBA backing once PNG is encoded.
            backing = nil
            condition.broadcast()
        }
    }

    /// Resolves PNG data synchronously for `pasteboard(_:item:provideDataForType:)` or app termination flush.
    /// Waits for an already-in-flight background encode rather than encoding twice.
    func resolvePNGDataSynchronously() -> Data? {
        var directBacking: ImageBackingStore?
        let immediate: (done: Bool, data: Data?) = withConditionLock {
            switch state {
            case .finished(let data):
                return (true, data)
            case .cancelled:
                return (true, nil)
            case .pending:
                guard let currentBacking = backing else {
                    state = .finished(nil)
                    condition.broadcast()
                    return (true, nil)
                }
                state = .inProgress
                directBacking = currentBacking
                return (false, nil)
            case .inProgress:
                while case .inProgress = state {
                    condition.wait()
                }
                if case .finished(let data) = state {
                    return (true, data)
                }
                return (true, nil)
            }
        }

        if immediate.done {
            return immediate.data
        }

        guard let backingToEncode = directBacking else { return nil }
        let encoded = PinBoardController.encodePNG(
            backingToEncode.cgImage,
            scaleFactor: backingToEncode.scaleFactor
        )

        withConditionLock {
            if case .inProgress = state {
                state = .finished(encoded)
            }
            // Immediately drop uncompressed 32-bit RGBA backing once PNG is encoded.
            backing = nil
            condition.broadcast()
        }
        return encoded
    }

    /// Encodes fast uncompressed TIFF (~2-6 ms) on demand when a pasting app requests `.tiff`.
    /// Uses the uncompressed backing fast path if still live, or decodes the cached PNG on demand after release.
    func encodeTIFFDataSynchronously() -> Data? {
        enum TIFFSource {
            case backing(ImageBackingStore)
            case pngData(Data, CGFloat)
            case none
        }

        let source: TIFFSource = withConditionLock {
            if case .cancelled = state {
                return .none
            }
            if let currentBacking = backing {
                return .backing(currentBacking)
            }
            if case .inProgress = state {
                while case .inProgress = state {
                    condition.wait()
                }
            }
            if case .finished(let pngData) = state, let pngData {
                return .pngData(pngData, scaleFactor)
            }
            return .none
        }

        switch source {
        case .backing(let backingToEncode):
            return PinBoardController.encodeUncompressedTIFF(
                backingToEncode.cgImage,
                scaleFactor: backingToEncode.scaleFactor
            )
        case .pngData(let pngData, let scale):
            guard let imageSource = CGImageSourceCreateWithData(pngData as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                return nil
            }
            return PinBoardController.encodeUncompressedTIFF(cgImage, scaleFactor: scale)
        case .none:
            return nil
        }
    }

    /// Immediately cancels encoding, releases the backing image & cached PNG data, and wakes waiters.
    func invalidate() {
        withConditionLock {
            state = .cancelled
            backing = nil
            condition.broadcast()
        }
    }

    internal var hasRetainedBacking: Bool {
        withConditionLock { backing != nil }
    }

    private func withConditionLock<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }
}

private final class PasteboardImagePromiseProvider: NSObject, NSPasteboardItemDataProvider {
    private let token: UUID
    private let box: DeferredImageEncodingBox
    private let onFinished: @Sendable (NSPasteboard.Name, UUID) -> Void

    init(
        token: UUID,
        box: DeferredImageEncodingBox,
        onFinished: @escaping @Sendable (NSPasteboard.Name, UUID) -> Void
    ) {
        self.token = token
        self.box = box
        self.onFinished = onFinished
        super.init()
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        if type == .png {
            if let pngData = box.resolvePNGDataSynchronously() {
                item.setData(pngData, forType: .png)
            }
        } else if type == .tiff {
            if let tiffData = box.encodeTIFFDataSynchronously() {
                item.setData(tiffData, forType: .tiff)
            }
        }
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        box.invalidate()
        onFinished(pasteboard.name, token)
    }
}

/// Manages deferred `NSPasteboardItemDataProvider` image promises per pasteboard name,
/// pre-encoding Retina PNG on a background task while keeping copy latency `< 1 ms` on main thread,
/// then auto-committing concrete PNG bytes so zero idle RAM is retained in-process.
@MainActor
public final class PasteboardImagePromiseController {
    private struct ActiveEntry {
        let token: UUID
        let changeCount: Int
        let pasteboard: NSPasteboard
        let provider: PasteboardImagePromiseProvider
        let box: DeferredImageEncodingBox
        let preEncodeTask: Task<Void, Never>
    }

    public let autoCommitDelaySeconds: TimeInterval
    public var onPendingStateChanged: (@MainActor () -> Void)?

    private var entriesByPasteboardName: [NSPasteboard.Name: ActiveEntry] = [:]

    public var hasActivePreEncodeOrPending: Bool {
        !entriesByPasteboardName.isEmpty
    }

    public init(autoCommitDelaySeconds: TimeInterval = 0.5) {
        self.autoCommitDelaySeconds = autoCommitDelaySeconds
    }

    public func copyImageDeferred(
        _ backing: ImageBackingStore,
        pasteboard: NSPasteboard = .general
    ) {
        let pasteboardName = pasteboard.name
        cancelPending(forName: pasteboardName)

        let token = UUID()
        let box = DeferredImageEncodingBox(backing: backing)
        let provider = PasteboardImagePromiseProvider(token: token, box: box) { [weak self] name, finishedToken in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleProviderFinished(forName: name, token: finishedToken)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleProviderFinished(forName: name, token: finishedToken)
                }
            }
        }

        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png, .tiff])

        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            box.invalidate()
            return
        }

        let changeCount = pasteboard.changeCount
        let delaySeconds = autoCommitDelaySeconds
        let preEncodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            box.runBackgroundPreEncode()
            guard !Task.isCancelled else { return }
            if delaySeconds.isFinite && delaySeconds >= 0 {
                if delaySeconds > 0 {
                    let nanos = UInt64(min(delaySeconds, 86_400) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: nanos)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.autoCommitIfMatching(forName: pasteboardName, token: token)
                }
            }
        }

        entriesByPasteboardName[pasteboardName] = ActiveEntry(
            token: token,
            changeCount: changeCount,
            pasteboard: pasteboard,
            provider: provider,
            box: box,
            preEncodeTask: preEncodeTask
        )
        onPendingStateChanged?()
    }

    public func flushPendingIfNeeded(pasteboard: NSPasteboard = .general) {
        let pasteboardName = pasteboard.name
        guard let entry = entriesByPasteboardName[pasteboardName] else {
            return
        }

        guard pasteboard.changeCount == entry.changeCount else {
            cancelPending(forName: pasteboardName)
            return
        }

        // Resolve pre-encoded PNG before clearing entry & materializing concrete clipboard bytes.
        let pngData = entry.box.resolvePNGDataSynchronously()
        entriesByPasteboardName.removeValue(forKey: pasteboardName)
        entry.preEncodeTask.cancel()
        entry.box.invalidate()

        if let pngData {
            pasteboard.clearContents()
            pasteboard.setData(pngData, forType: .png)
        }
        malloc_zone_pressure_relief(nil, 0)
        onPendingStateChanged?()
    }

    public func flushAllPending() {
        let activePasteboards = entriesByPasteboardName.values.map(\.pasteboard)
        for pasteboard in activePasteboards {
            flushPendingIfNeeded(pasteboard: pasteboard)
        }
    }

    public func waitForInFlightPreEncodes() async {
        while !entriesByPasteboardName.isEmpty {
            let tasks = entriesByPasteboardName.values.map(\.preEncodeTask)
            for task in tasks {
                await task.value
            }
            if !entriesByPasteboardName.isEmpty {
                flushAllPending()
                break
            }
        }
    }

    public func cancelPending(for pasteboard: NSPasteboard = .general) {
        cancelPending(forName: pasteboard.name)
    }

    internal func hasPendingEntry(for pasteboard: NSPasteboard) -> Bool {
        entriesByPasteboardName[pasteboard.name] != nil
    }

    private func autoCommitIfMatching(forName name: NSPasteboard.Name, token: UUID) {
        guard let entry = entriesByPasteboardName[name], entry.token == token else {
            return
        }
        entriesByPasteboardName.removeValue(forKey: name)

        let pasteboard = entry.pasteboard
        guard pasteboard.changeCount == entry.changeCount else {
            entry.box.invalidate()
            malloc_zone_pressure_relief(nil, 0)
            onPendingStateChanged?()
            return
        }

        let pngData = entry.box.resolvePNGDataSynchronously()
        entry.box.invalidate()

        if let pngData {
            pasteboard.clearContents()
            pasteboard.setData(pngData, forType: .png)
        }
        malloc_zone_pressure_relief(nil, 0)
        onPendingStateChanged?()
    }

    private func cancelPending(forName name: NSPasteboard.Name) {
        guard let existing = entriesByPasteboardName.removeValue(forKey: name) else {
            return
        }
        existing.preEncodeTask.cancel()
        existing.box.invalidate()
        onPendingStateChanged?()
    }

    private func handleProviderFinished(forName name: NSPasteboard.Name, token: UUID) {
        guard let existing = entriesByPasteboardName[name], existing.token == token else {
            return
        }
        entriesByPasteboardName.removeValue(forKey: name)
        existing.preEncodeTask.cancel()
        existing.box.invalidate()
        onPendingStateChanged?()
    }
}
