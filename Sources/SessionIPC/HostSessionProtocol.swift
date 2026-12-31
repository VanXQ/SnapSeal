import Darwin
import Foundation
import os

/// Compact state summary mirrored from the ephemeral `SnapSealSession` back to the thin Host.
public struct SessionStateSnapshot: Codable, Sendable, Equatable {
    public let isCapturing: Bool
    public let isScrollCapturing: Bool
    public let activePinCount: Int
    public let clickThroughPinCount: Int
    public let closedHistoryCount: Int

    public static let empty = SessionStateSnapshot(
        isCapturing: false,
        isScrollCapturing: false,
        activePinCount: 0,
        clickThroughPinCount: 0,
        closedHistoryCount: 0
    )

    public init(
        isCapturing: Bool,
        isScrollCapturing: Bool = false,
        activePinCount: Int,
        clickThroughPinCount: Int,
        closedHistoryCount: Int
    ) {
        self.isCapturing = isCapturing
        self.isScrollCapturing = isScrollCapturing
        self.activePinCount = activePinCount
        self.clickThroughPinCount = clickThroughPinCount
        self.closedHistoryCount = closedHistoryCount
    }
}

/// Mirrors `SMAppService.mainApp` registration status from the main `SnapSeal.app` Host.
public enum HostLaunchAtLoginStatus: String, Codable, Sendable, Equatable {
    case enabled
    case requiresApproval
    case disabled
}

/// Host-owned settings snapshot passed to `SnapSealSession` for display in the unified Settings window.
public struct HostSettingsState: Codable, Sendable, Equatable {
    public let autoCopyOnSelection: Bool
    public let launchAtLogin: HostLaunchAtLoginStatus

    public init(autoCopyOnSelection: Bool, launchAtLogin: HostLaunchAtLoginStatus) {
        self.autoCopyOnSelection = autoCopyOnSelection
        self.launchAtLogin = launchAtLogin
    }
}

/// Framed commands sent from the ultra-thin resident `SnapSeal` Host to `SnapSealSession`.
public enum HostToSessionCommand: Codable, Sendable, Equatable {
    case hotKeyCapture(autoCopyOnSelection: Bool, previousAppPID: Int32?)
    case hotKeyPin(previousAppPID: Int32?)
    case pinClipboard
    case reopenLastClosedPin
    case restoreAllClickThrough
    case setAutoCopyOnSelection(Bool)
    case openSettings(HostSettingsState)
    case updateHostSettings(HostSettingsState)
    case openPermissionGuide
    case ping(id: UInt64)
    case shutdown
}

/// Sequenced envelope for Host→Session commands enabling race-free two-phase idle shutdown.
public struct HostToSessionEnvelope: Codable, Sendable, Equatable {
    public let seq: UInt64
    public let command: HostToSessionCommand

    public init(seq: UInt64, command: HostToSessionCommand) {
        self.seq = seq
        self.command = command
    }
}

/// Framed events emitted from `SnapSealSession` back to the resident `SnapSeal` Host.
public enum SessionToHostEvent: Codable, Sendable, Equatable {
    case ready(pid: Int32, state: SessionStateSnapshot)
    case stateChanged(SessionStateSnapshot)
    case pong(id: UInt64)
    case requestIdleExit(lastCommandSeq: UInt64, closedHistoryCount: Int)
    case requestSetAutoCopyOnSelection(Bool)
    case requestToggleLaunchAtLogin
    case requestRefreshHostSettings
    case requestQuitHost
}

/// Errors thrown by the length-prefixed POSIX pipe codec.
public enum SessionIPCError: Error, LocalizedError, Sendable, Equatable {
    case endOfFile
    case invalidFrameLength(UInt32)
    case ioError(Int32)

    public var errorDescription: String? {
        switch self {
        case .endOfFile:
            return "Session IPC pipe reached end of file."
        case .invalidFrameLength(let length):
            return "Invalid Session IPC frame length: \(length)."
        case .ioError(let code):
            return "Session IPC pipe I/O error (errno \(code))."
        }
    }
}

/// Zero-dependency 4-byte big-endian length-prefixed UTF-8 JSON codec over POSIX file descriptors.
public enum SessionIPCCodec {
    public static let maxFrameBytes: Int = 1 * 1024 * 1024

    public static func suppressSigPipe(on fd: Int32) {
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { rawBuffer in
            try writeAll(fd: fd, buffer: rawBuffer)
        }
    }

    public static func writeAll(fd: Int32, buffer: UnsafeRawBufferPointer) throws {
        guard let baseAddress = buffer.baseAddress, !buffer.isEmpty else { return }
        var offset = 0
        while offset < buffer.count {
            let written = Darwin.write(fd, baseAddress.advanced(by: offset), buffer.count - offset)
            if written > 0 {
                offset += written
            } else if written == 0 {
                throw SessionIPCError.endOfFile
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                throw SessionIPCError.ioError(err)
            }
        }
    }

    public static func readExact(fd: Int32, count: Int) throws -> Data {
        guard count >= 0, count <= maxFrameBytes else {
            throw SessionIPCError.invalidFrameLength(UInt32(truncatingIfNeeded: max(0, count)))
        }
        if count == 0 {
            return Data()
        }

        var data = Data(count: count)
        try data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                let bytesRead = Darwin.read(fd, baseAddress.advanced(by: offset), count - offset)
                if bytesRead > 0 {
                    offset += bytesRead
                } else if bytesRead == 0 {
                    throw SessionIPCError.endOfFile
                } else {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    throw SessionIPCError.ioError(err)
                }
            }
        }
        return data
    }

    public static func writeFrame<T: Encodable>(_ value: T, to fd: Int32) throws {
        let jsonData = try JSONEncoder().encode(value)
        guard !jsonData.isEmpty, jsonData.count <= maxFrameBytes else {
            throw SessionIPCError.invalidFrameLength(UInt32(truncatingIfNeeded: jsonData.count))
        }

        var packet = Data(capacity: 4 + jsonData.count)
        var lengthBE = UInt32(jsonData.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { lengthBuffer in
            packet.append(contentsOf: lengthBuffer)
        }
        packet.append(jsonData)

        try writeAll(fd: fd, data: packet)
    }

    public static func readFrame<T: Decodable>(_ type: T.Type, from fd: Int32) throws -> T {
        let lengthData = try readExact(fd: fd, count: 4)
        let frameLength = decodeBigEndianUInt32(lengthData)
        guard frameLength > 0, Int(frameLength) <= maxFrameBytes else {
            throw SessionIPCError.invalidFrameLength(frameLength)
        }

        let jsonData = try readExact(fd: fd, count: Int(frameLength))
        return try JSONDecoder().decode(type, from: jsonData)
    }

    /// Duplicates `STDIN_FILENO` & `STDOUT_FILENO` to private `CLOEXEC` descriptors and redirects
    /// standard input/output to `/dev/null` so framework diagnostic output cannot corrupt IPC
    /// and grandchild processes (such as `SnapSealVisionWorker`) never inherit the Host↔Session pipe.
    public static func isolateStdioToPrivateFDs() throws -> (inputFD: Int32, outputFD: Int32) {
        let inputFD = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3)
        guard inputFD >= 0 else {
            throw SessionIPCError.ioError(errno)
        }
        let outputFD = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard outputFD >= 0 else {
            let err = errno
            Darwin.close(inputFD)
            throw SessionIPCError.ioError(err)
        }

        let devNullFD = Darwin.open("/dev/null", O_RDWR)
        if devNullFD >= 0 {
            _ = Darwin.dup2(devNullFD, STDIN_FILENO)
            _ = Darwin.dup2(devNullFD, STDOUT_FILENO)
            if devNullFD > STDERR_FILENO {
                Darwin.close(devNullFD)
            }
        }

        suppressSigPipe(on: outputFD)
        return (inputFD: inputFD, outputFD: outputFD)
    }

    private static func decodeBigEndianUInt32(_ data: Data) -> UInt32 {
        precondition(data.count == 4)
        let b0 = UInt32(data[data.startIndex]) << 24
        let b1 = UInt32(data[data.index(after: data.startIndex)]) << 16
        let b2 = UInt32(data[data.index(data.startIndex, offsetBy: 2)]) << 8
        let b3 = UInt32(data[data.index(data.startIndex, offsetBy: 3)])
        return b0 | b1 | b2 | b3
    }
}

/// Lightweight filesystem helper shared by the ultra-thin Host for optional opt-in disk closed-pin
/// archives and startup cleanup of stale temporary directories left by prior abnormal exits.
public enum ClosedPinDirectoryHelper {
    public static let directoryPrefix = "com.vanxq.SnapSeal-closed-pins-"
    public static let pendingDeletesSuffix = ".pending-deletes.json"
    public static let pendingDeletesLockSuffix = ".pending-deletes.json.lock"
    private static let logger = Logger(subsystem: "com.vanxq.SnapSeal", category: "ClosedPinDirectoryHelper")

    public static func directoryURL(
        hostPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(directoryPrefix)\(hostPID)",
            isDirectory: true
        )
    }

    /// Removes stale `com.vanxq.SnapSeal-closed-pins-<pid>` directories (and their paired
    /// `.pending-deletes.json` sidecar manifests) whose owning host process is no longer alive.
    @discardableResult
    public static func cleanupStaleDirectories(
        in baseDirectory: URL = FileManager.default.temporaryDirectory,
        preservingHostPID: pid_t? = nil
    ) -> Int {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        let currentPID = getpid()
        var removedCount = 0
        var staleSidecars: [(pid: pid_t, url: URL)] = []

        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix(directoryPrefix) else { continue }
            let remainder = String(name.dropFirst(directoryPrefix.count))

            if remainder.hasSuffix(pendingDeletesLockSuffix) {
                let pidString = String(remainder.dropLast(pendingDeletesLockSuffix.count))
                guard let pid = parseOwnerPID(pidString) else { continue }
                staleSidecars.append((pid: pid, url: url))
                continue
            }

            if remainder.hasSuffix(pendingDeletesSuffix) {
                let pidString = String(remainder.dropLast(pendingDeletesSuffix.count))
                guard let pid = parseOwnerPID(pidString) else { continue }
                staleSidecars.append((pid: pid, url: url))
                continue
            }

            guard let pid = parseOwnerPID(remainder) else { continue }
            if let preservingHostPID, pid == preservingHostPID {
                continue
            }

            let shouldRemove = (pid == currentPID) || (Darwin.kill(pid, 0) != 0 && errno == ESRCH)
            if shouldRemove {
                do {
                    try fileManager.removeItem(at: url)
                    removedCount += 1
                } catch where isFileNotFoundError(error) {
                    // Already removed concurrently.
                } catch {
                    logger.error(
                        "Failed to remove stale closed-pin directory \(name, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        }

        for sidecar in staleSidecars {
            if let preservingHostPID, sidecar.pid == preservingHostPID {
                continue
            }
            let shouldRemove = (sidecar.pid == currentPID)
                || (Darwin.kill(sidecar.pid, 0) != 0 && errno == ESRCH)
            guard shouldRemove else { continue }

            let matchingDir = baseDirectory.appendingPathComponent(
                "\(directoryPrefix)\(sidecar.pid)",
                isDirectory: true
            )
            // Keep the pending-deletes manifest intact if its directory still exists on disk.
            guard !fileManager.fileExists(atPath: matchingDir.path) else { continue }

            do {
                try fileManager.removeItem(at: sidecar.url)
            } catch where isFileNotFoundError(error) {
                // Already removed.
            } catch {
                logger.error(
                    "Failed to remove stale pending-deletes manifest \(sidecar.url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        return removedCount
    }

    /// Counts valid paired `.png` + `.json` archived closed-pin stems without waking `SnapSealSession`.
    public static func countEntries(in directoryURL: URL) -> Int {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var flagsByStem: [String: UInt8] = [:]
        flagsByStem.reserveCapacity(urls.count)

        for url in urls {
            let ext = url.pathExtension.lowercased()
            let bit: UInt8
            if ext == "png" {
                bit = 0b01
            } else if ext == "json" {
                bit = 0b10
            } else {
                continue
            }

            let stem = url.deletingPathExtension().lastPathComponent
            guard hasValidSequencePrefix(stem) else { continue }
            flagsByStem[stem, default: 0] |= bit
        }

        return flagsByStem.values.reduce(0) { count, mask in
            count + (mask == 0b11 ? 1 : 0)
        }
    }

    public static func removeDirectory(_ directoryURL: URL) {
        let fileManager = FileManager.default
        var directoryRemoved = false
        do {
            try fileManager.removeItem(at: directoryURL)
            directoryRemoved = true
        } catch where isFileNotFoundError(error) {
            directoryRemoved = true
        } catch {
            logger.error(
                "Failed to remove closed-pin directory \(directoryURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }

        guard directoryRemoved else { return }

        let standardized = directoryURL.standardizedFileURL
        let parentDir = standardized.deletingLastPathComponent()
        for suffix in [pendingDeletesSuffix, pendingDeletesLockSuffix] {
            let sidecarURL = parentDir.appendingPathComponent(
                "\(standardized.lastPathComponent)\(suffix)",
                isDirectory: false
            )
            do {
                try fileManager.removeItem(at: sidecarURL)
            } catch where isFileNotFoundError(error) {
                // Sidecar already absent.
            } catch {
                logger.error(
                    "Failed to remove closed-pin sidecar \(sidecarURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private static func parseOwnerPID(_ pidString: String) -> pid_t? {
        guard !pidString.isEmpty,
              pidString.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let ownerPID = Int32(pidString),
              ownerPID > 0 else {
            return nil
        }
        return pid_t(ownerPID)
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

    private static func hasValidSequencePrefix(_ stem: String) -> Bool {
        guard let dashIndex = stem.firstIndex(of: "-") else { return false }
        let prefix = stem[..<dashIndex]
        guard !prefix.isEmpty, prefix.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            return false
        }
        return UInt64(prefix) != nil
    }
}
