import CanvasModel
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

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

    public typealias ItemRemover = @Sendable (URL) throws -> Void
    public typealias DeletionFailureHandler = @Sendable (URL, String, any Error) -> Void

    public static let defaultMaxEntries: Int = 10
    public static let defaultMaxTotalBytes: Int = 32 * 1024 * 1024
    public static let pendingDeletionsSuffix: String = ".pending-deletes.json"
    public static let pendingDeletionsLockSuffix: String = ".pending-deletes.json.lock"

    private static let logger = Logger(subsystem: "com.vanxq.SnapSeal", category: "ClosedPinArchiveStore")

    public let directoryURL: URL
    public let pendingDeletionsURL: URL
    public let pendingDeletionsLockURL: URL
    public let maxEntries: Int
    public let maxTotalBytes: Int

    private struct LockedState {
        var pendingDeletionPaths: Set<String> = []
        var hasUnpersistedPendingChanges: Bool = false
    }

    private struct PendingFailureEvent: Sendable {
        let url: URL
        let context: String
        let error: any Error
    }

    private struct CachedStats {
        var isLoaded: Bool = false
        var count: Int = 0
        var totalBytes: Int = 0
    }

    private let lock = OSAllocatedUnfairLock<LockedState>(initialState: LockedState())
    private let statsLock = OSAllocatedUnfairLock<CachedStats>(initialState: CachedStats())
    private let writeQueue: DispatchQueue
    private let writeQueueKey = DispatchSpecificKey<UInt8>()
    private let itemRemover: ItemRemover
    private let onDeletionFailure: DeletionFailureHandler?

    public init(
        directoryURL: URL = ClosedPinArchiveStore.defaultSessionDirectoryURL(),
        maxEntries: Int = ClosedPinArchiveStore.defaultMaxEntries,
        maxTotalBytes: Int = ClosedPinArchiveStore.defaultMaxTotalBytes,
        pendingDeletionsURL: URL? = nil,
        itemRemover: ItemRemover? = nil,
        onDeletionFailure: DeletionFailureHandler? = nil
    ) {
        self.directoryURL = directoryURL
        let resolvedPendingURL = pendingDeletionsURL ?? Self.defaultPendingDeletionsURL(for: directoryURL)
        self.pendingDeletionsURL = resolvedPendingURL
        self.pendingDeletionsLockURL = Self.defaultPendingDeletionsLockURL(for: resolvedPendingURL)
        self.maxEntries = max(0, maxEntries)
        self.maxTotalBytes = max(0, maxTotalBytes)
        self.itemRemover = itemRemover ?? { url in
            try FileManager.default.removeItem(at: url)
        }
        self.onDeletionFailure = onDeletionFailure

        let queue = DispatchQueue(label: "com.snapseal.closed-pins", qos: .userInitiated)
        queue.setSpecific(key: writeQueueKey, value: 1)
        self.writeQueue = queue

        let startup = withCrossInstanceSidecarLock(defaultValue: ()) { state, failures in
            let disk = preparePendingManifestSyncLocked(&state, failures: &failures)
            retryPendingDeletionsLocked(&state, failures: &failures)
            finalizePendingManifestSyncLocked(&state, initialLoad: disk, failures: &failures)
        }
        emitFailureEvents(startup.failures)
    }

    public static func defaultSessionDirectoryURL(
        hostPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "com.vanxq.SnapSeal-closed-pins-\(hostPID)",
            isDirectory: true
        )
    }

    public static func defaultPendingDeletionsURL(for directoryURL: URL) -> URL {
        let standardized = directoryURL.standardizedFileURL
        let parent = standardized.deletingLastPathComponent()
        let baseName = standardized.lastPathComponent
        return parent.appendingPathComponent("\(baseName)\(pendingDeletionsSuffix)", isDirectory: false)
    }

    public static func defaultPendingDeletionsLockURL(for pendingDeletionsURL: URL) -> URL {
        URL(fileURLWithPath: pendingDeletionsURL.standardizedFileURL.path + ".lock", isDirectory: false)
    }

    /// Compresses `item` and persists it on the serial background write queue without blocking `@MainActor`.
    public func pushAsync(item: PinItem, onComplete: (@Sendable () -> Void)? = nil) {
        writeQueue.async { [self] in
            if let record = ClosedPinRecord.compress(from: item) {
                let result = self.withCrossInstanceSidecarLock(defaultValue: ()) { state, events in
                    self.pushLocked(record, state: &state, failures: &events)
                }
                self.emitFailureEvents(result.failures)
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
        return lock.withLock { state in
            let entries = scanEntriesLocked(pendingDeletionPaths: state.pendingDeletionPaths).entries
            let totalBytes = entries.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: entries.count, totalBytes: totalBytes)
            return entries.count
        }
    }

    public func totalStoredBytes() -> Int {
        drainPendingWrites()
        return lock.withLock { state in
            let entries = scanEntriesLocked(pendingDeletionPaths: state.pendingDeletionPaths).entries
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
        return lock.withLock { state in
            let entries = scanEntriesLocked(pendingDeletionPaths: state.pendingDeletionPaths).entries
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
        return lock.withLock { state in
            let entries = scanEntriesLocked(pendingDeletionPaths: state.pendingDeletionPaths).entries
            let totalBytes = entries.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: entries.count, totalBytes: totalBytes)
            return totalBytes
        }
    }

    /// Sorted list of normalized paths that previously failed deletion and are queued for retry.
    public func pendingDeletionPaths() -> [String] {
        drainPendingWrites()
        let result = withCrossInstanceSidecarLock(defaultValue: [String]()) { state, failures -> [String] in
            _ = preparePendingManifestSyncLocked(&state, failures: &failures)
            return state.pendingDeletionPaths.sorted()
        }
        emitFailureEvents(result.failures)
        return result.value
    }

    /// Explicitly retries any persisted pending deletions and returns the number of remaining paths.
    @discardableResult
    public func retryPendingDeletions() -> Int {
        drainPendingWrites()
        let result = withCrossInstanceSidecarLock(defaultValue: -1) { state, failures -> Int in
            let disk = preparePendingManifestSyncLocked(&state, failures: &failures)
            retryPendingDeletionsLocked(&state, failures: &failures)
            finalizePendingManifestSyncLocked(&state, initialLoad: disk, failures: &failures)
            return state.pendingDeletionPaths.count
        }
        emitFailureEvents(result.failures)
        if result.value >= 0 {
            return result.value
        }
        return lock.withLock { $0.pendingDeletionPaths.count }
    }

    public func push(_ record: ClosedPinRecord) {
        drainPendingWrites()
        let result = withCrossInstanceSidecarLock(defaultValue: ()) { state, events in
            pushLocked(record, state: &state, failures: &events)
        }
        emitFailureEvents(result.failures)
    }

    public func popLatest() -> ClosedPinRecord? {
        drainPendingWrites()
        let result = withCrossInstanceSidecarLock(defaultValue: ClosedPinRecord?.none) { state, events -> ClosedPinRecord? in
            popLatestLocked(state: &state, failures: &events)
        }
        emitFailureEvents(result.failures)
        return result.value
    }

    public func clearAll() {
        drainPendingWrites()
        let result = withCrossInstanceSidecarLock(defaultValue: ()) { state, events in
            let disk = preparePendingManifestSyncLocked(&state, failures: &events)
            retryPendingDeletionsLocked(&state, failures: &events)

            let normalizedRoot = Self.normalizedPath(for: directoryURL)
            if removeItemWithTrackingLocked(
                directoryURL,
                context: "clearAll",
                state: &state,
                failures: &events
            ) {
                let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
                state.pendingDeletionPaths = state.pendingDeletionPaths.filter {
                    $0 != normalizedRoot && !$0.hasPrefix(prefix)
                }
            }

            finalizePendingManifestSyncLocked(&state, initialLoad: disk, failures: &events)
            updateCachedStats(count: 0, totalBytes: 0)
        }
        emitFailureEvents(result.failures)
    }

    /// Serializes sidecar `.pending-deletes.json` read/modify/write cycles across multiple
    /// `ClosedPinArchiveStore` instances and processes using a strict lock order:
    /// 1. Outer POSIX `flock(LOCK_EX)` on `pendingDeletionsLockURL` (strictly fail-closed)
    /// 2. Inner in-process `self.lock` (`OSAllocatedUnfairLock`)
    /// Never acquires `flock` while holding `self.lock`, preventing deadlock.
    /// If file lock acquisition or validation fails, `body` is NOT executed.
    private func withCrossInstanceSidecarLock<T: Sendable>(
        defaultValue: T,
        _ body: @Sendable (inout LockedState, inout [PendingFailureEvent]) -> T
    ) -> (value: T, failures: [PendingFailureEvent]) {
        var lockFailures: [PendingFailureEvent] = []
        let fd = acquireSidecarFileLock(failures: &lockFailures)
        guard fd >= 0 else {
            return (defaultValue, lockFailures)
        }
        defer {
            while flock(fd, LOCK_UN) != 0 && errno == EINTR {}
            close(fd)
        }

        let capturedLockFailures = lockFailures
        return lock.withLock { state -> (value: T, failures: [PendingFailureEvent]) in
            var events = capturedLockFailures
            let value = body(&state, &events)
            return (value, events)
        }
    }

    private func acquireSidecarFileLock(failures: inout [PendingFailureEvent]) -> Int32 {
        let parentDir = pendingDeletionsLockURL.deletingLastPathComponent()
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isDir) {
            do {
                try FileManager.default.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                recordFailure(
                    url: pendingDeletionsLockURL,
                    context: "createPendingDeletionsLockDir",
                    error: error,
                    failures: &failures
                )
                return -1
            }
        }

        let maxInodeRetries = 8
        let expectedUID = geteuid()

        for _ in 0..<maxInodeRetries {
            let fd: Int32 = pendingDeletionsLockURL.withUnsafeFileSystemRepresentation { path in
                guard let path else {
                    errno = EINVAL
                    return -1
                }
                return open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            }
            guard fd >= 0 else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
                recordFailure(
                    url: pendingDeletionsLockURL,
                    context: "openPendingDeletionsLock",
                    error: err,
                    failures: &failures
                )
                return -1
            }

            var fdStat = stat()
            guard fstat(fd, &fdStat) == 0 else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                close(fd)
                recordFailure(
                    url: pendingDeletionsLockURL,
                    context: "statPendingDeletionsLock",
                    error: err,
                    failures: &failures
                )
                return -1
            }

            let isRegularFile = (fdStat.st_mode & S_IFMT) == S_IFREG
            guard isRegularFile, fdStat.st_uid == expectedUID, fdStat.st_nlink == 1 else {
                close(fd)
                recordFailure(
                    url: pendingDeletionsLockURL,
                    context: "validatePendingDeletionsLock",
                    error: POSIXError(.EPERM),
                    failures: &failures
                )
                return -1
            }

            guard fchmod(fd, mode_t(0o600)) == 0 else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
                close(fd)
                recordFailure(
                    url: pendingDeletionsLockURL,
                    context: "chmodPendingDeletionsLock",
                    error: err,
                    failures: &failures
                )
                return -1
            }

            var flockStatus: Int32 = -1
            while true {
                flockStatus = flock(fd, LOCK_EX)
                if flockStatus == 0 || errno != EINTR {
                    break
                }
            }
            guard flockStatus == 0 else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                close(fd)
                recordFailure(
                    url: pendingDeletionsLockURL,
                    context: "flockPendingDeletions",
                    error: err,
                    failures: &failures
                )
                return -1
            }

            // Verify that the locked descriptor still matches the live directory entry inode
            // (defends against concurrent unlink/recreate races across stale cleaners).
            var pathStat = stat()
            let lstatOK: Bool = pendingDeletionsLockURL.withUnsafeFileSystemRepresentation { path in
                guard let path else { return false }
                return lstat(path, &pathStat) == 0
            }
            if lstatOK,
               (pathStat.st_mode & S_IFMT) == S_IFREG,
               pathStat.st_dev == fdStat.st_dev,
               pathStat.st_ino == fdStat.st_ino {
                return fd
            }

            while flock(fd, LOCK_UN) != 0 && errno == EINTR {}
            close(fd)
        }

        recordFailure(
            url: pendingDeletionsLockURL,
            context: "flockPendingDeletionsInodeMismatch",
            error: POSIXError(.ESTALE),
            failures: &failures
        )
        return -1
    }

    private func updateCachedStats(count: Int, totalBytes: Int) {
        statsLock.withLock { stats in
            stats.isLoaded = true
            stats.count = max(0, count)
            stats.totalBytes = max(0, totalBytes)
        }
    }

    // MARK: - Locked Disk Operations

    private func pushLocked(
        _ record: ClosedPinRecord,
        state: inout LockedState,
        failures: inout [PendingFailureEvent]
    ) {
        let disk = preparePendingManifestSyncLocked(&state, failures: &failures)
        defer {
            finalizePendingManifestSyncLocked(&state, initialLoad: disk, failures: &failures)
        }

        retryPendingDeletionsLocked(&state, failures: &failures)

        let normalizedRoot = Self.normalizedPath(for: directoryURL)
        guard !state.pendingDeletionPaths.contains(normalizedRoot) else {
            return
        }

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

        let scan = scanEntriesLocked(pendingDeletionPaths: state.pendingDeletionPaths)
        var entries = scan.entries
        let nextSeq = scan.maxSequence &+ 1
        let stem = Self.makeStem(seq: nextSeq, id: record.id)
        let pngURL = directoryURL.appendingPathComponent("\(stem).png", isDirectory: false)
        let jsonURL = directoryURL.appendingPathComponent("\(stem).json", isDirectory: false)

        do {
            try writePrivateFile(record.pngData, to: pngURL)
            try writePrivateFile(jsonData, to: jsonURL)
        } catch {
            Self.logger.error(
                "Failed to persist closed pin archive entry \(stem, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            removeItemWithTrackingLocked(pngURL, context: "pushRollbackPNG", state: &state, failures: &failures)
            removeItemWithTrackingLocked(jsonURL, context: "pushRollbackJSON", state: &state, failures: &failures)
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
            removeItemWithTrackingLocked(oldest.pngURL, context: "evictPNG", state: &state, failures: &failures)
            removeItemWithTrackingLocked(oldest.jsonURL, context: "evictJSON", state: &state, failures: &failures)
        }

        for orphan in scan.orphanFiles {
            removeItemWithTrackingLocked(orphan, context: "orphanCleanup", state: &state, failures: &failures)
        }

        updateCachedStats(count: entries.count, totalBytes: totalBytes)
    }

    private func popLatestLocked(
        state: inout LockedState,
        failures: inout [PendingFailureEvent]
    ) -> ClosedPinRecord? {
        let disk = preparePendingManifestSyncLocked(&state, failures: &failures)
        defer {
            finalizePendingManifestSyncLocked(&state, initialLoad: disk, failures: &failures)
        }

        retryPendingDeletionsLocked(&state, failures: &failures)

        var remaining = scanEntriesLocked(pendingDeletionPaths: state.pendingDeletionPaths).entries
        guard !remaining.isEmpty else {
            updateCachedStats(count: 0, totalBytes: 0)
            return nil
        }

        let decoder = JSONDecoder()
        var preservedUnreadableEntries: [DiskEntry] = []
        while let entry = remaining.popLast() {
            let pngData: Data
            do {
                pngData = try Data(contentsOf: entry.pngURL)
            } catch {
                recordFailure(url: entry.pngURL, context: "popReadPNG", error: error, failures: &failures)
                preservedUnreadableEntries.append(entry)
                continue
            }
            guard Self.isValidDecodablePNG(pngData) else {
                recordFailure(
                    url: entry.pngURL,
                    context: "popInvalidPNG",
                    error: CocoaError(.fileReadCorruptFile),
                    failures: &failures
                )
                preservedUnreadableEntries.append(entry)
                continue
            }

            let jsonData: Data
            do {
                jsonData = try Data(contentsOf: entry.jsonURL)
            } catch {
                recordFailure(url: entry.jsonURL, context: "popReadJSON", error: error, failures: &failures)
                preservedUnreadableEntries.append(entry)
                continue
            }

            let metadata: Metadata
            do {
                metadata = try decoder.decode(Metadata.self, from: jsonData)
            } catch {
                recordFailure(url: entry.jsonURL, context: "popDecodeJSON", error: error, failures: &failures)
                preservedUnreadableEntries.append(entry)
                continue
            }

            // Only remove on-disk PNG/JSON AFTER read + decode verification succeeds cleanly.
            removeItemWithTrackingLocked(entry.pngURL, context: "popPNG", state: &state, failures: &failures)
            removeItemWithTrackingLocked(entry.jsonURL, context: "popJSON", state: &state, failures: &failures)

            let remainingEntries = remaining + preservedUnreadableEntries
            let remainingBytes = remainingEntries.reduce(0) { $0 + $1.totalBytes }
            updateCachedStats(count: remainingEntries.count, totalBytes: remainingBytes)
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
        let remainingBytes = preservedUnreadableEntries.reduce(0) { $0 + $1.totalBytes }
        updateCachedStats(count: preservedUnreadableEntries.count, totalBytes: remainingBytes)
        return nil
    }

    private static func isValidDecodablePNG(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let sourceType = CGImageSourceGetType(source) as String?,
              sourceType == UTType.png.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0 else {
            return false
        }
        let decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false
        ]
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary),
              cgImage.width > 0,
              cgImage.height > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            return false
        }
        return true
    }

    // MARK: - Deletion Tracking & Persistence

    private func emitFailureEvents(_ events: [PendingFailureEvent]) {
        guard let handler = onDeletionFailure, !events.isEmpty else { return }
        for event in events {
            handler(event.url, event.context, event.error)
        }
    }

    private func recordFailure(
        url: URL,
        context: String,
        error: any Error,
        failures: inout [PendingFailureEvent]
    ) {
        Self.logger.error(
            "ClosedPinArchiveStore deletion failed [\(context, privacy: .public)] for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
        )
        failures.append(PendingFailureEvent(url: url, context: context, error: error))
    }

    @discardableResult
    private func removeItemWithTrackingLocked(
        _ url: URL,
        context: String,
        state: inout LockedState,
        failures: inout [PendingFailureEvent]
    ) -> Bool {
        let normalized = Self.normalizedPath(for: url)
        do {
            try itemRemover(url)
            state.pendingDeletionPaths.remove(normalized)
            return true
        } catch where Self.isFileNotFoundError(error) {
            state.pendingDeletionPaths.remove(normalized)
            return true
        } catch {
            if isAllowedPendingDeletionPath(normalized) {
                state.pendingDeletionPaths.insert(normalized)
            }
            recordFailure(url: url, context: context, error: error, failures: &failures)
            return false
        }
    }

    private func retryPendingDeletionsLocked(
        _ state: inout LockedState,
        failures: inout [PendingFailureEvent]
    ) {
        guard !state.pendingDeletionPaths.isEmpty else { return }

        // Retry deeper child paths before parent directories.
        let orderedPaths = state.pendingDeletionPaths.sorted { lhs, rhs in
            if lhs.count != rhs.count {
                return lhs.count > rhs.count
            }
            return lhs < rhs
        }

        var remaining: Set<String> = []
        for path in orderedPaths {
            guard isAllowedPendingDeletionPath(path) else { continue }
            let targetURL = URL(fileURLWithPath: path)
            do {
                try itemRemover(targetURL)
            } catch where Self.isFileNotFoundError(error) {
                // Already removed on disk.
            } catch {
                remaining.insert(path)
                recordFailure(
                    url: targetURL,
                    context: "retryPendingDelete",
                    error: error,
                    failures: &failures
                )
            }
        }
        state.pendingDeletionPaths = remaining
    }

    private enum DiskPendingLoadResult {
        case absent
        case loaded(paths: Set<String>, needsSync: Bool)
        case unreadable(context: String, error: any Error)
    }

    private func preparePendingManifestSyncLocked(
        _ state: inout LockedState,
        failures: inout [PendingFailureEvent]
    ) -> DiskPendingLoadResult {
        let result = loadDiskPendingDeletionsLocked()
        switch result {
        case .absent:
            if !state.hasUnpersistedPendingChanges {
                state.pendingDeletionPaths = []
            }
        case .loaded(let paths, _):
            if !state.hasUnpersistedPendingChanges {
                state.pendingDeletionPaths = paths
            } else {
                state.pendingDeletionPaths.formUnion(paths)
            }
        case .unreadable(let context, let error):
            recordFailure(
                url: pendingDeletionsURL,
                context: context,
                error: error,
                failures: &failures
            )
        }
        return result
    }

    private func finalizePendingManifestSyncLocked(
        _ state: inout LockedState,
        initialLoad: DiskPendingLoadResult,
        failures: inout [PendingFailureEvent]
    ) {
        switch initialLoad {
        case .unreadable:
            // Preserve unreadable/corrupt manifest bytes intact on disk; NEVER overwrite or remove.
            if !state.pendingDeletionPaths.isEmpty {
                state.hasUnpersistedPendingChanges = true
            }
            return
        case .absent:
            guard state.hasUnpersistedPendingChanges || !state.pendingDeletionPaths.isEmpty else {
                return
            }
            persistAndSyncFlagLocked(&state, failures: &failures)
        case .loaded(let initialPaths, let needsSync):
            guard needsSync || state.hasUnpersistedPendingChanges || state.pendingDeletionPaths != initialPaths else {
                return
            }
            persistAndSyncFlagLocked(&state, failures: &failures)
        }
    }

    private func persistAndSyncFlagLocked(
        _ state: inout LockedState,
        failures: inout [PendingFailureEvent]
    ) {
        let persisted = persistPendingDeletionsLocked(state.pendingDeletionPaths, failures: &failures)
        state.hasUnpersistedPendingChanges = !persisted
    }

    /// Loads persisted pending deletions from disk under the active sidecar lock.
    /// Explicitly distinguishes `ENOENT` (`.absent`) from unreadable/corrupt manifests (`.unreadable`).
    private func loadDiskPendingDeletionsLocked() -> DiskPendingLoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: pendingDeletionsURL)
        } catch where Self.isFileNotFoundError(error) {
            return .absent
        } catch {
            return .unreadable(context: "readPendingDeletionsManifest", error: error)
        }

        let decoded: [String]
        do {
            decoded = try JSONDecoder().decode([String].self, from: data)
        } catch {
            return .unreadable(context: "decodePendingDeletionsManifest", error: error)
        }

        var allowed: Set<String> = []
        var prunedInvalid = false
        for rawPath in decoded {
            let normalized = Self.normalizedPath(for: URL(fileURLWithPath: rawPath))
            if isAllowedPendingDeletionPath(normalized) {
                allowed.insert(normalized)
            } else {
                prunedInvalid = true
            }
        }

        return .loaded(paths: allowed, needsSync: prunedInvalid || allowed.isEmpty)
    }

    @discardableResult
    private func persistPendingDeletionsLocked(
        _ pendingPaths: Set<String>,
        failures: inout [PendingFailureEvent]
    ) -> Bool {
        if pendingPaths.isEmpty {
            do {
                try FileManager.default.removeItem(at: pendingDeletionsURL)
            } catch where Self.isFileNotFoundError(error) {
                // Manifest already removed.
            } catch {
                recordFailure(
                    url: pendingDeletionsURL,
                    context: "removePendingDeletionsManifest",
                    error: error,
                    failures: &failures
                )
                return false
            }
            return true
        }

        do {
            let data = try JSONEncoder().encode(pendingPaths.sorted())
            let parentDir = pendingDeletionsURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isDir) {
                try FileManager.default.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            }
            try writePrivateFile(data, to: pendingDeletionsURL)
            return true
        } catch {
            recordFailure(
                url: pendingDeletionsURL,
                context: "persistPendingDeletionsManifest",
                error: error,
                failures: &failures
            )
            return false
        }
    }

    private func isAllowedPendingDeletionPath(_ candidatePath: String) -> Bool {
        let rootPath = Self.normalizedPath(for: directoryURL)
        if candidatePath == rootPath {
            return true
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath.hasPrefix(prefix)
    }

    private static func normalizedPath(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func isFileNotFoundError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            if underlying.domain == NSCocoaErrorDomain && underlying.code == NSFileNoSuchFileError {
                return true
            }
            if underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT) {
                return true
            }
        }
        return false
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

    private func scanEntriesLocked(
        pendingDeletionPaths: Set<String>
    ) -> (entries: [DiskEntry], maxSequence: UInt64, orphanFiles: [URL]) {
        let normalizedRoot = Self.normalizedPath(for: directoryURL)
        if pendingDeletionPaths.contains(normalizedRoot) {
            return ([], 0, [])
        }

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

            if pendingDeletionPaths.contains(Self.normalizedPath(for: url)) {
                continue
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
