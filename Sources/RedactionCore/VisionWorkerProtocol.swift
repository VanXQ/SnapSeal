import CanvasModel
import CoreGraphics
import Darwin
import Foundation
import os

public enum VisionWorkerError: Error, LocalizedError, Sendable, Equatable {
    case endOfFile
    case invalidFrameLength(UInt32)
    case payloadTooLarge(Int)
    case ioError(Int32)
    case invalidImageData
    case workerFailed(String)
    case spawnFailed(String)

    public var errorDescription: String? {
        switch self {
        case .endOfFile:
            return "Vision worker pipe reached end of file."
        case .invalidFrameLength(let length):
            return "Invalid Vision worker frame length: \(length)."
        case .payloadTooLarge(let size):
            return "Vision worker payload exceeds maximum allowed size (\(size) bytes)."
        case .ioError(let code):
            return "Vision worker pipe I/O error (errno \(code))."
        case .invalidImageData:
            return "Failed to encode or reconstruct Vision worker image buffer."
        case .workerFailed(let message):
            return "Vision worker failed: \(message)"
        case .spawnFailed(let reason):
            return "Failed to launch Vision worker process: \(reason)"
        }
    }
}

public enum VisionWorkerOperation: String, Codable, Sendable, Equatable {
    case recognizeText
    case scanRedaction
}

public struct VisionWorkerRequestHeader: Codable, Sendable, Equatable {
    public let op: VisionWorkerOperation
    public let width: Int
    public let height: Int
    public let scaleFactor: Double
    public let bytesPerRow: Int
    public let config: RedactionConfig?
    public let byteLength: Int
    public let originalWidth: Int?
    public let originalHeight: Int?
    /// Optional path to a private `0600` temporary backing file for zero-copy `mmap` transport
    /// when `byteLength` exceeds `VisionWorkerCodec.sharedMemoryThresholdBytes`.
    /// When non-nil, zero payload bytes follow this header on the pipe.
    public let sharedMemoryPath: String?

    public init(
        op: VisionWorkerOperation,
        width: Int,
        height: Int,
        scaleFactor: Double,
        bytesPerRow: Int,
        config: RedactionConfig? = nil,
        byteLength: Int,
        originalWidth: Int? = nil,
        originalHeight: Int? = nil,
        sharedMemoryPath: String? = nil
    ) {
        self.op = op
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.bytesPerRow = bytesPerRow
        self.config = config
        self.byteLength = byteLength
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
        self.sharedMemoryPath = sharedMemoryPath
    }
}

/// Producer-owned private temporary file backing a zero-copy `mmap` Vision IPC frame.
/// Unlinks the temporary file idempotently on explicit `cleanup()` or `deinit`.
public final class VisionSharedMemoryRegion: @unchecked Sendable {
    public static let filePrefix: String = "com.vanxq.SnapSeal-vision-frame-"

    public let path: String
    public let byteLength: Int
    private let unlinkedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    internal init(path: String, byteLength: Int) {
        self.path = path
        self.byteLength = byteLength
    }

    deinit {
        cleanup()
    }

    public func cleanup() {
        let shouldUnlink = unlinkedLock.withLock { already -> Bool in
            guard !already else { return false }
            already = true
            return true
        }
        guard shouldUnlink else { return }
        _ = path.withCString { Darwin.unlink($0) }
    }
}

/// Consumer-owned read-only `mmap` view of a shared-memory Vision IPC frame.
/// Releases virtual memory deterministically via `munmap` when unmapped or deallocated.
public final class VisionSharedMemoryMapping: @unchecked Sendable {
    public let pointer: UnsafeMutableRawPointer
    public let byteLength: Int
    private let unmappedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    internal init(pointer: UnsafeMutableRawPointer, byteLength: Int) {
        self.pointer = pointer
        self.byteLength = byteLength
    }

    deinit {
        unmap()
    }

    public func unmap() {
        let shouldUnmap = unmappedLock.withLock { already -> Bool in
            guard !already else { return false }
            already = true
            return true
        }
        guard shouldUnmap else { return }
        _ = Darwin.munmap(pointer, byteLength)
    }

    public func copyBytes() -> Data {
        let isMapped = unmappedLock.withLock { !$0 }
        guard isMapped, byteLength > 0 else { return Data() }
        return Data(bytes: pointer, count: byteLength)
    }
}

/// Prepared producer payload ready for transmission via inline pipe or zero-copy `mmap`.
public enum VisionWorkerPreparedPayload: Sendable {
    case inline(Data)
    case sharedMemory(VisionSharedMemoryRegion)

    public var byteLength: Int {
        switch self {
        case .inline(let data):
            return data.count
        case .sharedMemory(let region):
            return region.byteLength
        }
    }

    public var sharedMemoryPath: String? {
        switch self {
        case .inline:
            return nil
        case .sharedMemory(let region):
            return region.path
        }
    }

    public var canRetryAfterWorkerExit: Bool {
        switch self {
        case .inline:
            return true
        case .sharedMemory(let region):
            return FileManager.default.fileExists(atPath: region.path)
        }
    }

    public func cleanup() {
        if case .sharedMemory(let region) = self {
            region.cleanup()
        }
    }
}

/// Received worker payload backed either by inline pipe `Data` or a read-only `mmap` mapping.
public enum VisionWorkerPayload: Sendable {
    case inline(Data)
    case mappedFile(VisionSharedMemoryMapping)

    public var byteLength: Int {
        switch self {
        case .inline(let data):
            return data.count
        case .mappedFile(let mapping):
            return mapping.byteLength
        }
    }
}

public struct RedactionCandidateDTO: Codable, Sendable, Equatable {
    public let id: UUID
    public let ruleID: String
    public let label: String
    public let matchedText: String
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let severity: RedactionSeverity

    public init(from candidate: RedactionCandidate) {
        self.id = candidate.id
        self.ruleID = candidate.ruleID
        self.label = candidate.label
        self.matchedText = candidate.matchedText
        self.x = Double(candidate.pixelRect.origin.x)
        self.y = Double(candidate.pixelRect.origin.y)
        self.width = Double(candidate.pixelRect.size.width)
        self.height = Double(candidate.pixelRect.size.height)
        self.severity = candidate.severity
    }

    public func toCandidate() -> RedactionCandidate {
        RedactionCandidate(
            id: id,
            ruleID: ruleID,
            label: label,
            matchedText: matchedText,
            pixelRect: CGRect(x: x, y: y, width: width, height: height),
            severity: severity
        )
    }
}

public struct VisionWorkerResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let error: String?
    public let ocrResult: OCRResult?
    public let candidates: [RedactionCandidateDTO]?

    public init(
        ok: Bool,
        error: String? = nil,
        ocrResult: OCRResult? = nil,
        candidates: [RedactionCandidateDTO]? = nil
    ) {
        self.ok = ok
        self.error = error
        self.ocrResult = ocrResult
        self.candidates = candidates
    }
}

public enum VisionWorkerCodec {
    public static let maxHeaderBytes: Int = 1 * 1024 * 1024
    public static let maxPayloadBytes: Int = 128 * 1024 * 1024
    /// Frames strictly larger than 4 MiB switch from inline POSIX pipe copy to zero-copy `mmap`.
    public static let sharedMemoryThresholdBytes: Int = 4 * 1024 * 1024

    public static func suppressSigPipe(on fd: Int32) {
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    // MARK: - Exact POSIX File-Descriptor I/O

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
                throw VisionWorkerError.endOfFile
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                throw VisionWorkerError.ioError(err)
            }
        }
    }

    public static func readExact(fd: Int32, count: Int) throws -> Data {
        guard count >= 0 else {
            throw VisionWorkerError.payloadTooLarge(count)
        }
        if count == 0 {
            return Data()
        }
        guard count <= maxPayloadBytes else {
            throw VisionWorkerError.payloadTooLarge(count)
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
                    throw VisionWorkerError.endOfFile
                } else {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    throw VisionWorkerError.ioError(err)
                }
            }
        }
        return data
    }

    // MARK: - Binary Framing (4-Byte Big-Endian Header Length + JSON + Inline or Zero-Copy mmap Payload)

    public static func writeRequest(
        to fd: Int32,
        header: VisionWorkerRequestHeader,
        payload: VisionWorkerPreparedPayload
    ) throws {
        switch payload {
        case .inline(let data):
            guard header.sharedMemoryPath == nil else {
                throw VisionWorkerError.invalidImageData
            }
            try writeRequestFrame(to: fd, header: header, payload: data)

        case .sharedMemory(let region):
            guard header.sharedMemoryPath == region.path,
                  header.byteLength == region.byteLength,
                  region.byteLength > 0,
                  region.byteLength <= maxPayloadBytes else {
                throw VisionWorkerError.invalidImageData
            }
            try writeHeaderOnly(to: fd, header: header)
        }
    }

    public static func writeRequestFrame(
        to fd: Int32,
        header: VisionWorkerRequestHeader,
        payload: Data
    ) throws {
        if header.sharedMemoryPath != nil {
            guard payload.isEmpty,
                  header.byteLength > 0,
                  header.byteLength <= maxPayloadBytes else {
                throw VisionWorkerError.invalidImageData
            }
            try writeHeaderOnly(to: fd, header: header)
            return
        }

        guard payload.count == header.byteLength else {
            throw VisionWorkerError.invalidImageData
        }
        guard payload.count <= maxPayloadBytes else {
            throw VisionWorkerError.payloadTooLarge(payload.count)
        }

        try writeHeaderOnly(to: fd, header: header)
        if !payload.isEmpty {
            try writeAll(fd: fd, data: payload)
        }
    }

    private static func writeHeaderOnly(
        to fd: Int32,
        header: VisionWorkerRequestHeader
    ) throws {
        let headerData = try JSONEncoder().encode(header)
        guard !headerData.isEmpty, headerData.count <= maxHeaderBytes else {
            throw VisionWorkerError.invalidFrameLength(UInt32(truncatingIfNeeded: headerData.count))
        }

        var lengthBE = UInt32(headerData.count).bigEndian
        try withUnsafeBytes(of: &lengthBE) { lengthBuffer in
            try writeAll(fd: fd, buffer: lengthBuffer)
        }
        try writeAll(fd: fd, data: headerData)
    }

    public static func readRequest(
        from fd: Int32,
        allowedSharedMemoryDirectory: URL? = nil,
        unlinkSharedMemoryAfterMap: Bool = true
    ) throws -> (VisionWorkerRequestHeader, VisionWorkerPayload) {
        let lengthData = try readExact(fd: fd, count: 4)
        let headerLength = decodeBigEndianUInt32(lengthData)
        guard headerLength > 0, Int(headerLength) <= maxHeaderBytes else {
            throw VisionWorkerError.invalidFrameLength(headerLength)
        }

        let headerData = try readExact(fd: fd, count: Int(headerLength))
        let header = try JSONDecoder().decode(VisionWorkerRequestHeader.self, from: headerData)
        guard header.byteLength >= 0, header.byteLength <= maxPayloadBytes else {
            throw VisionWorkerError.payloadTooLarge(header.byteLength)
        }

        if let shmPath = header.sharedMemoryPath {
            let mapping = try mapSharedMemoryReadOnly(
                path: shmPath,
                expectedByteLength: header.byteLength,
                allowedDirectory: allowedSharedMemoryDirectory,
                unlinkAfterMap: unlinkSharedMemoryAfterMap
            )
            return (header, .mappedFile(mapping))
        }

        let payload = try readExact(fd: fd, count: header.byteLength)
        return (header, .inline(payload))
    }

    public static func readRequestFrame(from fd: Int32) throws -> (VisionWorkerRequestHeader, Data) {
        let (header, payload) = try readRequest(from: fd)
        switch payload {
        case .inline(let data):
            return (header, data)
        case .mappedFile(let mapping):
            defer { mapping.unmap() }
            return (header, mapping.copyBytes())
        }
    }

    /// Validates and maps a shared-memory Vision IPC backing file read-only (`PROT_READ`, `MAP_SHARED`).
    /// Fail-closed checks:
    /// 1. Path lives directly inside the canonical temporary directory with expected file prefix.
    /// 2. Opened with `O_RDONLY | O_NOFOLLOW | O_CLOEXEC` (rejecting symlinks with `ELOOP`).
    /// 3. `fstat` verifies regular file (`S_IFREG`), current owner UID (`geteuid()`), single hard link
    ///    (`st_nlink == 1`), and exact `st_size == expectedByteLength`.
    /// 4. Optionally unlinks the verified inode right after `mmap` succeeds so zero orphan files remain
    ///    even if either process is killed mid-inference.
    public static func mapSharedMemoryReadOnly(
        path: String,
        expectedByteLength: Int,
        allowedDirectory: URL? = nil,
        unlinkAfterMap: Bool = true
    ) throws -> VisionSharedMemoryMapping {
        guard expectedByteLength > 0, expectedByteLength <= maxPayloadBytes else {
            throw VisionWorkerError.payloadTooLarge(expectedByteLength)
        }
        guard !path.isEmpty, !path.utf8.contains(0), path.hasPrefix("/") else {
            throw VisionWorkerError.invalidImageData
        }

        let candidateURL = URL(fileURLWithPath: path, isDirectory: false)
        let leafName = candidateURL.lastPathComponent
        guard leafName.hasPrefix(VisionSharedMemoryRegion.filePrefix),
              leafName != ".",
              leafName != "..",
              !leafName.contains("/") else {
            throw VisionWorkerError.invalidImageData
        }

        let allowedDir = (allowedDirectory ?? FileManager.default.temporaryDirectory)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let parentDir = candidateURL
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        guard parentDir == allowedDir else {
            throw VisionWorkerError.invalidImageData
        }

        let fd: Int32 = path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw VisionWorkerError.ioError(errno)
        }

        var fdStat = stat()
        guard Darwin.fstat(fd, &fdStat) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw VisionWorkerError.ioError(err)
        }

        let isRegularFile = (fdStat.st_mode & S_IFMT) == S_IFREG
        guard isRegularFile,
              fdStat.st_uid == geteuid(),
              fdStat.st_nlink == 1,
              fdStat.st_size == off_t(expectedByteLength) else {
            Darwin.close(fd)
            throw VisionWorkerError.invalidImageData
        }

        let mapped = Darwin.mmap(nil, expectedByteLength, PROT_READ, MAP_SHARED, fd, 0)
        guard let mapped, mapped != MAP_FAILED else {
            let err = errno
            Darwin.close(fd)
            throw VisionWorkerError.ioError(err)
        }

        if unlinkAfterMap {
            var pathStat = stat()
            let sameInode: Bool = path.withCString { cPath in
                guard Darwin.lstat(cPath, &pathStat) == 0 else { return false }
                return (pathStat.st_mode & S_IFMT) == S_IFREG
                    && pathStat.st_dev == fdStat.st_dev
                    && pathStat.st_ino == fdStat.st_ino
            }
            if sameInode {
                _ = path.withCString { Darwin.unlink($0) }
            }
        }

        Darwin.close(fd)
        return VisionSharedMemoryMapping(pointer: mapped, byteLength: expectedByteLength)
    }

    public static func writeResponseFrame(
        to fd: Int32,
        response: VisionWorkerResponse
    ) throws {
        let jsonData = try JSONEncoder().encode(response)
        guard !jsonData.isEmpty, jsonData.count <= maxPayloadBytes else {
            throw VisionWorkerError.invalidFrameLength(UInt32(truncatingIfNeeded: jsonData.count))
        }

        var lengthBE = UInt32(jsonData.count).bigEndian
        try withUnsafeBytes(of: &lengthBE) { lengthBuffer in
            try writeAll(fd: fd, buffer: lengthBuffer)
        }
        try writeAll(fd: fd, data: jsonData)
    }

    public static func readResponseFrame(from fd: Int32) throws -> VisionWorkerResponse {
        let lengthData = try readExact(fd: fd, count: 4)
        let payloadLength = decodeBigEndianUInt32(lengthData)
        guard payloadLength > 0, Int(payloadLength) <= maxPayloadBytes else {
            throw VisionWorkerError.invalidFrameLength(payloadLength)
        }

        let jsonData = try readExact(fd: fd, count: Int(payloadLength))
        return try JSONDecoder().decode(VisionWorkerResponse.self, from: jsonData)
    }

    // MARK: - Premultiplied RGBA8888 Pixel Serialization

    public static func extractPremultipliedRGBABytes(from cgImage: CGImage) -> (Data, bytesPerRow: Int)? {
        guard let extracted = extractPremultipliedRGBABytes(from: cgImage, maxEdge: nil) else {
            return nil
        }
        return (extracted.data, extracted.bytesPerRow)
    }

    /// Extracts premultiplied sRGB RGBA8888 bytes in a single `CGContext` pass, optionally
    /// downscaling proportionally so the longest edge is at most `maxEdge` pixels.
    public static func extractPremultipliedRGBABytes(
        from cgImage: CGImage,
        maxEdge: CGFloat?
    ) -> (data: Data, width: Int, height: Int, bytesPerRow: Int)? {
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let targetWidth: Int
        let targetHeight: Int
        let needsDownscale: Bool
        let longest = max(srcWidth, srcHeight)
        if let maxEdge, maxEdge.isFinite, maxEdge > 0, CGFloat(longest) > maxEdge {
            let scale = maxEdge / CGFloat(longest)
            targetWidth = max(1, Int((CGFloat(srcWidth) * scale).rounded()))
            targetHeight = max(1, Int((CGFloat(srcHeight) * scale).rounded()))
            needsDownscale = (targetWidth != srcWidth || targetHeight != srcHeight)
        } else {
            targetWidth = srcWidth
            targetHeight = srcHeight
            needsDownscale = false
        }

        let (bytesPerRow, rowOverflow) = targetWidth.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow > 0 else { return nil }
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: targetHeight)
        guard !totalOverflow, totalBytes > 0, totalBytes <= maxPayloadBytes else { return nil }

        var data = Data(count: totalBytes)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: targetWidth,
                      height: targetHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            context.interpolationQuality = needsDownscale ? .high : .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            return true
        }

        guard rendered else { return nil }
        return (data, targetWidth, targetHeight, bytesPerRow)
    }

    /// Extracts premultiplied sRGB RGBA8888 pixels in a single `CGContext` pass into either:
    /// - inline `Data` for small frames (`<= sharedMemoryThreshold`), or
    /// - a private `0600` `mmap`-backed temporary file (`> sharedMemoryThreshold`) with zero heap `Data` copy.
    public static func extractPremultipliedRGBAPayload(
        from cgImage: CGImage,
        maxEdge: CGFloat? = nil,
        sharedMemoryThreshold: Int = sharedMemoryThresholdBytes,
        temporaryDirectory: URL? = nil
    ) -> (payload: VisionWorkerPreparedPayload, width: Int, height: Int, bytesPerRow: Int, byteLength: Int)? {
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let targetWidth: Int
        let targetHeight: Int
        let needsDownscale: Bool
        let longest = max(srcWidth, srcHeight)
        if let maxEdge, maxEdge.isFinite, maxEdge > 0, CGFloat(longest) > maxEdge {
            let scale = maxEdge / CGFloat(longest)
            targetWidth = max(1, Int((CGFloat(srcWidth) * scale).rounded()))
            targetHeight = max(1, Int((CGFloat(srcHeight) * scale).rounded()))
            needsDownscale = (targetWidth != srcWidth || targetHeight != srcHeight)
        } else {
            targetWidth = srcWidth
            targetHeight = srcHeight
            needsDownscale = false
        }

        let (bytesPerRow, rowOverflow) = targetWidth.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow > 0 else { return nil }
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: targetHeight)
        guard !totalOverflow, totalBytes > 0, totalBytes <= maxPayloadBytes else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        if totalBytes <= max(0, sharedMemoryThreshold) {
            var data = Data(count: totalBytes)
            let rendered: Bool = data.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress,
                      let context = CGContext(
                          data: baseAddress,
                          width: targetWidth,
                          height: targetHeight,
                          bitsPerComponent: 8,
                          bytesPerRow: bytesPerRow,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo
                      ) else {
                    return false
                }
                context.interpolationQuality = needsDownscale ? .high : .none
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
                return true
            }
            guard rendered else { return nil }
            return (.inline(data), targetWidth, targetHeight, bytesPerRow, totalBytes)
        }

        guard let region = renderIntoSharedMemoryRegion(
            cgImage: cgImage,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            bytesPerRow: bytesPerRow,
            totalBytes: totalBytes,
            needsDownscale: needsDownscale,
            colorSpace: colorSpace,
            bitmapInfo: bitmapInfo,
            temporaryDirectory: temporaryDirectory
        ) else {
            return nil
        }
        return (.sharedMemory(region), targetWidth, targetHeight, bytesPerRow, totalBytes)
    }

    private static func renderIntoSharedMemoryRegion(
        cgImage: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        bytesPerRow: Int,
        totalBytes: Int,
        needsDownscale: Bool,
        colorSpace: CGColorSpace,
        bitmapInfo: UInt32,
        temporaryDirectory: URL?
    ) -> VisionSharedMemoryRegion? {
        let baseDir = (temporaryDirectory ?? FileManager.default.temporaryDirectory)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: baseDir.path, isDirectory: &isDir) {
            do {
                try FileManager.default.createDirectory(
                    at: baseDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                return nil
            }
        }

        let templatePath = baseDir
            .appendingPathComponent("\(VisionSharedMemoryRegion.filePrefix)\(getpid())-XXXXXX", isDirectory: false)
            .path
        var templateBytes = Array(templatePath.utf8CString)
        let fd = templateBytes.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.mkstemp(base)
        }
        guard fd >= 0 else { return nil }

        let pathUTF8 = templateBytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let createdPath = String(decoding: pathUTF8, as: UTF8.self)
        let failCleanup = {
            Darwin.close(fd)
            _ = createdPath.withCString { Darwin.unlink($0) }
        }

        guard Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) != -1,
              Darwin.fchmod(fd, mode_t(0o600)) == 0,
              Darwin.ftruncate(fd, off_t(totalBytes)) == 0 else {
            failCleanup()
            return nil
        }

        let mapped = Darwin.mmap(nil, totalBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        guard let mapped, mapped != MAP_FAILED else {
            failCleanup()
            return nil
        }

        let rendered: Bool
        if let context = CGContext(
            data: mapped,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) {
            context.interpolationQuality = needsDownscale ? .high : .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            rendered = true
        } else {
            rendered = false
        }

        _ = Darwin.munmap(mapped, totalBytes)
        Darwin.close(fd)

        guard rendered else {
            _ = createdPath.withCString { Darwin.unlink($0) }
            return nil
        }
        return VisionSharedMemoryRegion(path: createdPath, byteLength: totalBytes)
    }

    public static func makeCGImage(
        from payload: VisionWorkerPayload,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> CGImage? {
        switch payload {
        case .inline(let data):
            return makeCGImage(from: data, width: width, height: height, bytesPerRow: bytesPerRow)

        case .mappedFile(let mapping):
            guard width > 0, height > 0 else { return nil }
            let (minRowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
            guard !rowOverflow, bytesPerRow >= minRowBytes else { return nil }
            let (requiredBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
            guard !totalOverflow, requiredBytes > 0, mapping.byteLength >= requiredBytes else { return nil }

            let retainedBox = Unmanaged.passRetained(mapping).toOpaque()
            let releaseCallback: CGDataProviderReleaseDataCallback = { info, _, _ in
                guard let info else { return }
                Unmanaged<VisionSharedMemoryMapping>.fromOpaque(info).release()
            }
            guard let provider = CGDataProvider(
                dataInfo: retainedBox,
                data: mapping.pointer,
                size: mapping.byteLength,
                releaseData: releaseCallback
            ) else {
                Unmanaged<VisionSharedMemoryMapping>.fromOpaque(retainedBox).release()
                return nil
            }

            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )

            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        }
    }

    public static func makeCGImage(
        from rgbaData: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let (minRowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow >= minRowBytes else { return nil }
        let (requiredBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !totalOverflow, requiredBytes > 0, rgbaData.count >= requiredBytes else { return nil }

        guard let provider = CGDataProvider(data: rgbaData as CFData) else {
            return nil
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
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
