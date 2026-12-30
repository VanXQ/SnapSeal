import CanvasModel
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os

/// Compressed, disk-serializable snapshot of a recently closed pin.
/// Retains only compressed PNG bytes plus the unflattened vector `CanvasDocument` — never an uncompressed `CGImage`.
public struct ClosedPinRecord: Sendable, Equatable {
    public let id: UUID
    public let pngData: Data
    public let scaleFactor: CGFloat
    public let document: CanvasDocument
    public let zoom: CGFloat
    public let opacity: CGFloat
    public let lastFrameOnScreen: CGRect
    public let expandedFrameBeforeCollapse: CGRect?
    public let isCollapsed: Bool

    public init(
        id: UUID,
        pngData: Data,
        scaleFactor: CGFloat,
        document: CanvasDocument,
        zoom: CGFloat,
        opacity: CGFloat,
        lastFrameOnScreen: CGRect,
        expandedFrameBeforeCollapse: CGRect?,
        isCollapsed: Bool
    ) {
        self.id = id
        self.pngData = pngData
        self.scaleFactor = max(1.0, scaleFactor.isFinite ? scaleFactor : 1.0)
        self.document = document
        self.zoom = zoom
        self.opacity = opacity
        self.lastFrameOnScreen = lastFrameOnScreen.standardized
        self.expandedFrameBeforeCollapse = expandedFrameBeforeCollapse?.standardized
        self.isCollapsed = isCollapsed
    }

    /// Encodes `item`'s backing image to compressed PNG while preserving the unflattened `CanvasDocument`.
    public static func compress(from item: PinItem) -> ClosedPinRecord? {
        guard let pngData = PinBoardController.encodePNG(
            item.backingStore.cgImage,
            scaleFactor: item.backingStore.scaleFactor
        ), !pngData.isEmpty else {
            return nil
        }
        return ClosedPinRecord(
            id: item.id,
            pngData: pngData,
            scaleFactor: item.backingStore.scaleFactor,
            document: item.document,
            zoom: item.zoom,
            opacity: item.opacity,
            lastFrameOnScreen: item.lastFrameOnScreen,
            expandedFrameBeforeCollapse: item.expandedFrameBeforeCollapse,
            isCollapsed: item.isCollapsed
        )
    }

    /// Materializes a live `PinItem` with its original lossless `CanvasDocument` and screen geometry.
    public func materializePinItem() -> PinItem? {
        guard !pngData.isEmpty,
              let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let backing = ImageBackingStore(cgImage: cgImage, scaleFactor: scaleFactor)
        return PinItem(
            id: id,
            backingStore: backing,
            document: document,
            zoom: zoom,
            opacity: opacity,
            isClickThrough: false,
            isCollapsed: isCollapsed,
            isEditing: false,
            lastFrameOnScreen: lastFrameOnScreen,
            expandedFrameBeforeCollapse: expandedFrameBeforeCollapse
        )
    }
}

/// Optional, opt-in (`disabled` by default) owner-only (`0700` dir / `0600` files) on-disk LIFO archive
/// of recently closed pins. SnapSeal defaults to bounded in-memory closed-pin history (`PinBoardStore`,
/// zero disk persistence) unless disk persistence is explicitly opted into.
public final class ClosedPinArchiveStore: Sendable {
    private struct Metadata: Codable {
        let id: UUID
        let scaleFactor: CGFloat
        let document: CanvasDocument
        let zoom: CGFloat
        let opacity: CGFloat
        let lastFrameOnScreen: CGRect
        let expandedFrameBeforeCollapse: CGRect?
        let isCollapsed: Bool
    }

    private struct DiskEntry {
        let seq: UInt64
        let stem: String
        let pngURL: URL
        let jsonURL: URL
        let totalBytes: Int
    }

    public static let defaultMaxEntries: Int = 10
    public static let defaultMaxTotalBytes: Int = 32 * 1024 * 1024

    public let directoryURL: URL
    public let maxEntries: Int
    public let maxTotalBytes: Int

    private struct CachedStats {
        var isLoaded: Bool = false
        var count: Int = 0
        var totalBytes: Int = 0
    }

    private let lock = OSAllocatedUnfairLock()
    private let statsLock = OSAllocatedUnfairLock<CachedStats>(initialState: CachedStats())
    private let writeQueue: DispatchQueue
    private let writeQueueKey = DispatchSpecificKey<UInt8>()

    public init(
        directoryURL: URL = ClosedPinArchiveStore.defaultSessionDirectoryURL(),
        maxEntries: Int = ClosedPinArchiveStore.defaultMaxEntries,
        maxTotalBytes: Int = ClosedPinArchiveStore.defaultMaxTotalBytes
    ) {
        self.directoryURL = directoryURL
        self.maxEntries = max(0, maxEntries)
        self.maxTotalBytes = max(0, maxTotalBytes)

        let queue = DispatchQueue(label: "com.snapseal.closed-pins", qos: .userInitiated)
        queue.setSpecific(key: writeQueueKey, value: 1)
        self.writeQueue = queue
    }

    public static func defaultSessionDirectoryURL(
        hostPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "com.vanxq.SnapSeal-closed-pins-\(hostPID)",
            isDirectory: true
        )
    }

    /// Compresses `item` and persists it on the serial background write queue without blocking `@MainActor`.
    public func pushAsync(item: PinItem, onComplete: (@Sendable () -> Void)? = nil) {
        writeQueue.async { [self] in
            if let record = ClosedPinRecord.compress(from: item) {
                self.lock.withLock {
                    self.pushLocked(record)
                }
            }
            malloc_zone_pressure_relief(nil, 0)
            onComplete?()
        }
    }

    /// Blocks until all previously enqueued `pushAsync` operations have been persisted to disk.
    public func drainPendingWrites() {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return
        }
        writeQueue.sync {}
    }

    /// Asynchronously suspends until all previously enqueued `pushAsync` operations complete.
    public func waitForPendingWrites() async {
        await withCheckedContinuation { continuation in
            writeQueue.async {
                continuation.resume()
            }
        }
    }

    public func count() -> Int {
        drainPendingWrites()
        return lock.withLock {
            let entries = scanEntriesLocked().entries
            let totalBytes = entries.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: entries.count, totalBytes: totalBytes)
            return entries.count
        }
    }

    public func totalStoredBytes() -> Int {
        drainPendingWrites()
        return lock.withLock {
            let entries = scanEntriesLocked().entries
            let totalBytes = entries.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: entries.count, totalBytes: totalBytes)
            return totalBytes
        }
    }

    /// Non-blocking snapshot of archived entry count for UI state updates on `@MainActor`.
    /// Never stalls on `writeQueue.sync` or repeated directory scans once initialized.
    public func cachedCount() -> Int {
        if let cached = statsLock.withLock({ $0.isLoaded ? $0.count : nil }) {
            return cached
        }
        return lock.withLock {
            let entries = scanEntriesLocked().entries
            let totalBytes = entries.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: entries.count, totalBytes: totalBytes)
            return entries.count
        }
    }

    /// Non-blocking snapshot of archived bytes for UI state queries.
    public func cachedTotalStoredBytes() -> Int {
        if let cached = statsLock.withLock({ $0.isLoaded ? $0.totalBytes : nil }) {
            return cached
        }
        return lock.withLock {
            let entries = scanEntriesLocked().entries
            let totalBytes = entries.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: entries.count, totalBytes: totalBytes)
            return totalBytes
        }
    }

    public func push(_ record: ClosedPinRecord) {
        drainPendingWrites()
        lock.withLock {
            pushLocked(record)
        }
    }

    public func popLatest() -> ClosedPinRecord? {
        drainPendingWrites()
        return lock.withLock {
            popLatestLocked()
        }
    }

    public func clearAll() {
        drainPendingWrites()
        lock.withLock {
            try? FileManager.default.removeItem(at: directoryURL)
            updateCachedStats(count: 0, totalBytes: 0)
        }
    }

    private func updateCachedStats(count: Int, totalBytes: Int) {
        statsLock.withLock { stats in
            stats.isLoaded = true
            stats.count = max(0, count)
            stats.totalBytes = max(0, totalBytes)
        }
    }

    // MARK: - Locked Disk Operations

    private func pushLocked(_ record: ClosedPinRecord) {
        guard maxEntries > 0, maxTotalBytes > 0, !record.pngData.isEmpty else {
            return
        }

        let metadata = Metadata(
            id: record.id,
            scaleFactor: record.scaleFactor,
            document: record.document,
            zoom: record.zoom,
            opacity: record.opacity,
            lastFrameOnScreen: record.lastFrameOnScreen,
            expandedFrameBeforeCollapse: record.expandedFrameBeforeCollapse,
            isCollapsed: record.isCollapsed
        )
        guard let jsonData = try? JSONEncoder().encode(metadata) else {
            return
        }

        let entryBytes = record.pngData.count + jsonData.count
        guard entryBytes <= maxTotalBytes else {
            return
        }

        guard ensureDirectoryExistsLocked() else {
            return
        }

        let scan = scanEntriesLocked()
        var entries = scan.entries
        let nextSeq = scan.maxSequence &+ 1
        let stem = Self.makeStem(seq: nextSeq, id: record.id)
        let pngURL = directoryURL.appendingPathComponent("\(stem).png", isDirectory: false)
        let jsonURL = directoryURL.appendingPathComponent("\(stem).json", isDirectory: false)

        do {
            try writePrivateFile(record.pngData, to: pngURL)
            try writePrivateFile(jsonData, to: jsonURL)
        } catch {
            try? FileManager.default.removeItem(at: pngURL)
            try? FileManager.default.removeItem(at: jsonURL)
            return
        }

        entries.append(
            DiskEntry(
                seq: nextSeq,
                stem: stem,
                pngURL: pngURL,
                jsonURL: jsonURL,
                totalBytes: entryBytes
            )
        )

        var totalBytes = entries.reduce(0) { $0 + $1.totalBytes }
        while entries.count > maxEntries || totalBytes > maxTotalBytes {
            guard !entries.isEmpty else { break }
            let oldest = entries.removeFirst()
            totalBytes -= oldest.totalBytes
            try? FileManager.default.removeItem(at: oldest.pngURL)
            try? FileManager.default.removeItem(at: oldest.jsonURL)
        }

        for orphan in scan.orphanFiles {
            try? FileManager.default.removeItem(at: orphan)
        }

        updateCachedStats(count: entries.count, totalBytes: totalBytes)
    }

    private func popLatestLocked() -> ClosedPinRecord? {
        var remaining = scanEntriesLocked().entries
        guard !remaining.isEmpty else {
            updateCachedStats(count: 0, totalBytes: 0)
            return nil
        }

        let decoder = JSONDecoder()
        while let entry = remaining.popLast() {
            let pngData = try? Data(contentsOf: entry.pngURL)
            let jsonData = try? Data(contentsOf: entry.jsonURL)

            try? FileManager.default.removeItem(at: entry.pngURL)
            try? FileManager.default.removeItem(at: entry.jsonURL)

            guard let pngData, !pngData.isEmpty,
                  let jsonData,
                  let metadata = try? decoder.decode(Metadata.self, from: jsonData) else {
                continue
            }

            let remainingBytes = remaining.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: remaining.count, totalBytes: remainingBytes)
            return ClosedPinRecord(
                id: metadata.id,
                pngData: pngData,
                scaleFactor: metadata.scaleFactor,
                document: metadata.document,
                zoom: metadata.zoom,
                opacity: metadata.opacity,
                lastFrameOnScreen: metadata.lastFrameOnScreen,
                expandedFrameBeforeCollapse: metadata.expandedFrameBeforeCollapse,
                isCollapsed: metadata.isCollapsed
            )
        }
        updateCachedStats(count: 0, totalBytes: 0)
        return nil
    }

    private func ensureDirectoryExistsLocked() -> Bool {
        let fileManager = FileManager.default
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: directoryURL.path, isDirectory: &isDir) {
            guard isDir.boolValue else { return false }
        } else {
            do {
                try fileManager.createDirectory(
                    at: directoryURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                return false
            }
        }

        let chmodStatus: Int32 = directoryURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return chmod(path, 0o700)
        }
        return chmodStatus == 0
    }

    private func writePrivateFile(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        let chmodStatus: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return chmod(path, 0o600)
        }
        if chmodStatus != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
    }

    private func scanEntriesLocked() -> (entries: [DiskEntry], maxSequence: UInt64, orphanFiles: [URL]) {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], 0, [])
        }

        struct Partial {
            let seq: UInt64
            var pngURL: URL?
            var pngSize: Int = 0
            var jsonURL: URL?
            var jsonSize: Int = 0
        }

        var partials: [String: Partial] = [:]
        var maxSequence: UInt64 = 0

        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "png" || ext == "json" else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            guard let seq = Self.parseSequence(fromStem: stem) else { continue }
            if seq > maxSequence {
                maxSequence = seq
            }

            let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            var partial = partials[stem] ?? Partial(seq: seq)
            if ext == "png" {
                partial.pngURL = url
                partial.pngSize = max(0, fileSize)
            } else {
                partial.jsonURL = url
                partial.jsonSize = max(0, fileSize)
            }
            partials[stem] = partial
        }

        var entries: [DiskEntry] = []
        var orphans: [URL] = []
        entries.reserveCapacity(partials.count)

        for (stem, partial) in partials {
            if let pngURL = partial.pngURL, let jsonURL = partial.jsonURL {
                entries.append(
                    DiskEntry(
                        seq: partial.seq,
                        stem: stem,
                        pngURL: pngURL,
                        jsonURL: jsonURL,
                        totalBytes: partial.pngSize + partial.jsonSize
                    )
                )
            } else {
                if let pngURL = partial.pngURL { orphans.append(pngURL) }
                if let jsonURL = partial.jsonURL { orphans.append(jsonURL) }
            }
        }

        entries.sort { lhs, rhs in
            if lhs.seq != rhs.seq {
                return lhs.seq < rhs.seq
            }
            return lhs.stem < rhs.stem
        }

        return (entries, maxSequence, orphans)
    }

    private static func makeStem(seq: UInt64, id: UUID) -> String {
        let digits = String(seq)
        let padded = digits.count >= 20 ? digits : String(repeating: "0", count: 20 - digits.count) + digits
        return "\(padded)-\(id.uuidString)"
    }

    private static func parseSequence(fromStem stem: String) -> UInt64? {
        guard let dashIndex = stem.firstIndex(of: "-") else { return nil }
        let prefix = stem[..<dashIndex]
        guard !prefix.isEmpty, prefix.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            return nil
        }
        return UInt64(prefix)
    }
}
