import CanvasModel
import Darwin
import Foundation
import os

public enum RedactionConfigStoreError: Error, Sendable, Equatable, LocalizedError {
    case cannotModifyCorruptedConfig(url: URL, warnings: [String])

    public var errorDescription: String? {
        switch self {
        case .cannotModifyCorruptedConfig(let url, let warnings):
            let detail = warnings.first ?? "Invalid JSON syntax."
            return "Cannot update settings because '\(url.path)' contains corrupted JSON: \(detail)"
        }
    }
}

public final class RedactionConfigStore: Sendable {
    public static let shared = RedactionConfigStore()

    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/snapseal/redact-rules.json", isDirectory: false)
    }

    public let configURL: URL

    private struct FileFingerprint: Equatable, Sendable {
        let fileExists: Bool
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let fileSize: UInt64
        let inode: UInt64

        static let missing = FileFingerprint(
            fileExists: false,
            mtimeSec: 0,
            mtimeNsec: 0,
            ctimeSec: 0,
            ctimeNsec: 0,
            fileSize: 0,
            inode: 0
        )
    }

    private struct CacheState: Sendable {
        var fingerprint: FileFingerprint?
        var result: RedactionConfigLoadResult?
    }

    private let state = OSAllocatedUnfairLock(initialState: CacheState())

    public init(configURL: URL = RedactionConfigStore.defaultConfigURL) {
        self.configURL = configURL
    }

    /// Returns the cached config if the file metadata (`inode`, size, nanosecond `mtime`/`ctime`)
    /// is unchanged, or hot-reloads from disk when the file is created, modified, or deleted.
    public func currentResult() -> RedactionConfigLoadResult {
        let fingerprint = readFingerprint()
        if let cached = state.withLock({ state -> RedactionConfigLoadResult? in
            guard state.fingerprint == fingerprint else { return nil }
            return state.result
        }) {
            return cached
        }
        return loadAndCache(expectedFingerprint: fingerprint)
    }

    /// Forces a fresh read from disk and updates the in-memory cache.
    @discardableResult
    public func reload() -> RedactionConfigLoadResult {
        let fingerprint = readFingerprint()
        return loadAndCache(expectedFingerprint: fingerprint)
    }

    /// Saves `config` atomically as pretty-printed sorted-keys JSON and refreshes the cache.
    public func save(_ config: RedactionConfig) throws {
        let parentDir = configURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let data = RedactionConfig.encodePrettyJSON(config)
        try data.write(to: configURL, options: .atomic)
        _ = reload()
    }

    /// Ensures the config file exists on disk, creating parent directories and writing
    /// `RedactionConfig.sampleJSONData()` atomically if missing. Does not overwrite existing files.
    @discardableResult
    public func ensureConfigFileExists() throws -> URL {
        if !FileManager.default.fileExists(atPath: configURL.path) {
            let parentDir = configURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try RedactionConfig.sampleJSONData().write(to: configURL, options: .atomic)
            _ = reload()
        }
        return configURL
    }

    /// Updates UI-managed settings while preserving raw JSON entries (including hand-edited
    /// invalid custom rules and unknown extra keys) when the file already exists on disk.
    /// Refuses to overwrite a syntactically corrupted or unreadable config file so hand-edited JSON is never lost.
    public func updateSettings(
        defaultStyle: RedactionStyle? = nil,
        enableHighRiskCopyGuard: Bool? = nil
    ) throws -> RedactionConfigLoadResult {
        let existingData: Data?
        do {
            existingData = try Data(contentsOf: configURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            existingData = nil
        } catch let error as POSIXError where error.code == .ENOENT {
            existingData = nil
        } catch {
            let current = reload()
            let warnings = current.warnings.isEmpty
                ? ["Failed to read redaction config at '\(configURL.path)': \(error.localizedDescription)."]
                : current.warnings
            throw RedactionConfigStoreError.cannotModifyCorruptedConfig(
                url: configURL,
                warnings: warnings
            )
        }

        guard let data = existingData else {
            var updated = RedactionConfig.default
            if let defaultStyle {
                updated.defaultStyle = defaultStyle
            }
            if let enableHighRiskCopyGuard {
                updated.enableHighRiskCopyGuard = enableHighRiskCopyGuard
            }
            try save(updated)
            return reload()
        }

        let rootObject: Any
        do {
            rootObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            let parsed = reload()
            let warnings = parsed.warnings.isEmpty
                ? ["Failed to parse redaction config JSON: \(error.localizedDescription)."]
                : parsed.warnings
            throw RedactionConfigStoreError.cannotModifyCorruptedConfig(
                url: configURL,
                warnings: warnings
            )
        }

        guard var root = rootObject as? [String: Any] else {
            let parsed = reload()
            let warnings = parsed.warnings.isEmpty
                ? ["Redaction config root JSON value must be an object."]
                : parsed.warnings
            throw RedactionConfigStoreError.cannotModifyCorruptedConfig(
                url: configURL,
                warnings: warnings
            )
        }

        if let defaultStyle {
            root["defaultStyle"] = defaultStyle.rawValue
        }
        if let enableHighRiskCopyGuard {
            root["enableHighRiskCopyGuard"] = enableHighRiskCopyGuard
        }

        var serialized = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        serialized.append(0x0A)

        let parentDir = configURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try serialized.write(to: configURL, options: .atomic)
        return reload()
    }

    private func loadAndCache(expectedFingerprint: FileFingerprint) -> RedactionConfigLoadResult {
        guard expectedFingerprint.fileExists else {
            let missingResult = RedactionConfigLoadResult(
                config: .default,
                validCustomRules: [],
                warnings: [],
                sourceURL: configURL,
                fileExists: false,
                hasFatalParseError: false
            )
            state.withLock { cache in
                cache.fingerprint = expectedFingerprint
                cache.result = missingResult
            }
            return missingResult
        }

        let data: Data
        do {
            data = try Data(contentsOf: configURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let missingResult = RedactionConfigLoadResult(
                config: .default,
                validCustomRules: [],
                warnings: [],
                sourceURL: configURL,
                fileExists: false,
                hasFatalParseError: false
            )
            state.withLock { cache in
                cache.fingerprint = .missing
                cache.result = missingResult
            }
            return missingResult
        } catch let error as POSIXError where error.code == .ENOENT {
            let missingResult = RedactionConfigLoadResult(
                config: .default,
                validCustomRules: [],
                warnings: [],
                sourceURL: configURL,
                fileExists: false,
                hasFatalParseError: false
            )
            state.withLock { cache in
                cache.fingerprint = .missing
                cache.result = missingResult
            }
            return missingResult
        } catch {
            let readErrorResult = RedactionConfigLoadResult(
                config: .default,
                validCustomRules: [],
                warnings: ["Failed to read redaction config at '\(configURL.path)': \(error.localizedDescription). Using defaults."],
                sourceURL: configURL,
                fileExists: true,
                hasFatalParseError: true
            )
            state.withLock { cache in
                cache.fingerprint = expectedFingerprint
                cache.result = readErrorResult
            }
            return readErrorResult
        }

        let parsed = RedactionConfigParser.parse(data: data, sourceURL: configURL, fileExists: true)
        state.withLock { cache in
            cache.fingerprint = expectedFingerprint
            cache.result = parsed
        }
        return parsed
    }

    private func readFingerprint() -> FileFingerprint {
        var st = Darwin.stat()
        let result: Int32 = stat(configURL.path, &st)
        guard result == 0 else {
            return .missing
        }
        return FileFingerprint(
            fileExists: true,
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNsec: Int(st.st_mtimespec.tv_nsec),
            ctimeSec: Int(st.st_ctimespec.tv_sec),
            ctimeNsec: Int(st.st_ctimespec.tv_nsec),
            fileSize: UInt64(max(0, st.st_size)),
            inode: UInt64(st.st_ino)
        )
    }
}
