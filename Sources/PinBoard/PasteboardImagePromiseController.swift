import AppKit
import CanvasModel
import Foundation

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
    private var state: EncodingState = .pending

    init(backing: ImageBackingStore) {
        self.backing = backing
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
            condition.broadcast()
        }
        return encoded
    }

    /// Encodes fast uncompressed TIFF (~2-6 ms) on demand when a pasting app requests `.tiff`.
    func encodeTIFFDataSynchronously() -> Data? {
        let backingToEncode: ImageBackingStore? = withConditionLock {
            if case .cancelled = state {
                return nil
            }
            return backing
        }
        guard let backingToEncode else { return nil }
        return PinBoardController.encodeUncompressedTIFF(
            backingToEncode.cgImage,
            scaleFactor: backingToEncode.scaleFactor
        )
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
/// pre-encoding Retina PNG on a background task while keeping copy latency `< 1 ms` on main thread.
@MainActor
public final class PasteboardImagePromiseController {
    private struct ActiveEntry {
        let token: UUID
        let changeCount: Int
        let provider: PasteboardImagePromiseProvider
        let box: DeferredImageEncodingBox
        let preEncodeTask: Task<Void, Never>
    }

    private var entriesByPasteboardName: [NSPasteboard.Name: ActiveEntry] = [:]

    public init() {}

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
        let preEncodeTask = Task.detached(priority: .userInitiated) {
            box.runBackgroundPreEncode()
        }

        entriesByPasteboardName[pasteboardName] = ActiveEntry(
            token: token,
            changeCount: changeCount,
            provider: provider,
            box: box,
            preEncodeTask: preEncodeTask
        )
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
    }

    public func cancelPending(for pasteboard: NSPasteboard = .general) {
        cancelPending(forName: pasteboard.name)
    }

    internal func hasPendingEntry(for pasteboard: NSPasteboard) -> Bool {
        entriesByPasteboardName[pasteboard.name] != nil
    }

    private func cancelPending(forName name: NSPasteboard.Name) {
        guard let existing = entriesByPasteboardName.removeValue(forKey: name) else {
            return
        }
        existing.preEncodeTask.cancel()
        existing.box.invalidate()
    }

    private func handleProviderFinished(forName name: NSPasteboard.Name, token: UUID) {
        guard let existing = entriesByPasteboardName[name], existing.token == token else {
            return
        }
        entriesByPasteboardName.removeValue(forKey: name)
        existing.preEncodeTask.cancel()
        existing.box.invalidate()
    }
}
