import CanvasModel
import CoreGraphics
import CoreText
import Darwin
import Foundation
import Testing
@testable import RedactionCore
@testable import VisionEngine

// MARK: - Helpers

private func makeSolidBackingStore(
    width: Int,
    height: Int,
    r: UInt8 = 0x22,
    g: UInt8 = 0x88,
    b: UInt8 = 0xDD,
    a: UInt8 = 0xFF,
    scaleFactor: CGFloat = 2.0
) throws -> ImageBackingStore {
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
    for idx in stride(from: 0, to: pixels.count, by: 4) {
        pixels[idx] = r
        pixels[idx + 1] = g
        pixels[idx + 2] = b
        pixels[idx + 3] = a
    }

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let cgImage: CGImage? = pixels.withUnsafeMutableBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress,
              let context = CGContext(
                  data: base,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo
              ) else {
            return nil
        }
        return context.makeImage()
    }

    struct ImageCreationError: Error {}
    guard let cgImage else { throw ImageCreationError() }
    return ImageBackingStore(cgImage: cgImage, scaleFactor: scaleFactor)
}

private func makePipe() throws -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    struct PipeError: Error {}
    guard Darwin.pipe(&fds) == 0 else {
        throw PipeError()
    }
    return (fds[0], fds[1])
}

// MARK: - Binary Codec & Pixel Round-Trip Tests

@Test func visionWorkerCodecRoundTripsRequestResponseAndRGBAPixelsOverPOSIXPipe() throws {
    let backing = try makeSolidBackingStore(width: 16, height: 12, r: 0x34, g: 0x99, b: 0xEE, a: 0xFF, scaleFactor: 2.0)

    let extracted = try #require(VisionWorkerCodec.extractPremultipliedRGBABytes(from: backing.cgImage))
    #expect(extracted.bytesPerRow == 16 * 4)
    #expect(extracted.0.count == 16 * 12 * 4)

    // Reconstruct CGImage and confirm dimensions & pixel fidelity
    let reconstructed = try #require(
        VisionWorkerCodec.makeCGImage(
            from: extracted.0,
            width: 16,
            height: 12,
            bytesPerRow: extracted.bytesPerRow
        )
    )
    #expect(reconstructed.width == 16)
    #expect(reconstructed.height == 12)
    let reExtracted = try #require(VisionWorkerCodec.extractPremultipliedRGBABytes(from: reconstructed))
    #expect(reExtracted.0 == extracted.0)

    // Pipe round-trip for Request + OCRResult response + RedactionCandidate response
    let (reqRead, reqWrite) = try makePipe()
    let (resRead, resWrite) = try makePipe()
    defer {
        Darwin.close(reqRead)
        Darwin.close(reqWrite)
        Darwin.close(resRead)
        Darwin.close(resWrite)
    }

    let requestHeader = VisionWorkerRequestHeader(
        op: .scanRedaction,
        width: 16,
        height: 12,
        scaleFactor: 2.0,
        bytesPerRow: extracted.bytesPerRow,
        config: .default,
        byteLength: extracted.0.count,
        originalWidth: 32,
        originalHeight: 24
    )
    try VisionWorkerCodec.writeRequestFrame(to: reqWrite, header: requestHeader, payload: extracted.0)
    let (decodedHeader, decodedPayload) = try VisionWorkerCodec.readRequestFrame(from: reqRead)
    #expect(decodedHeader == requestHeader)
    #expect(decodedPayload == extracted.0)

    let expectedOCR = OCRResult(
        fullText: "Hello SnapSeal\nLine Two",
        lines: [
            OCRRecognizedLine(text: "Hello SnapSeal", pixelRect: CGRect(x: 10, y: 20, width: 140, height: 24)),
            OCRRecognizedLine(text: "Line Two", pixelRect: CGRect(x: 10, y: 60, width: 90, height: 22))
        ]
    )
    let ocrResponse = VisionWorkerResponse(ok: true, ocrResult: expectedOCR)
    try VisionWorkerCodec.writeResponseFrame(to: resWrite, response: ocrResponse)
    let decodedOCRResponse = try VisionWorkerCodec.readResponseFrame(from: resRead)
    #expect(decodedOCRResponse == ocrResponse)

    let candidate = RedactionCandidate(
        ruleID: "email-address",
        label: "Email",
        matchedText: "alice@corp.io",
        pixelRect: CGRect(x: 42, y: 84, width: 180, height: 28),
        severity: .medium
    )
    let scanResponse = VisionWorkerResponse(ok: true, candidates: [RedactionCandidateDTO(from: candidate)])
    try VisionWorkerCodec.writeResponseFrame(to: resWrite, response: scanResponse)
    let decodedScanResponse = try VisionWorkerCodec.readResponseFrame(from: resRead)
    #expect(decodedScanResponse == scanResponse)
    #expect(decodedScanResponse.candidates?.map { $0.toCandidate() } == [candidate])
}

// MARK: - 2560px Scan Downscale Tests

@Test func downscaledForScanningPreservesSmallImagesAndDownscalesOversizedProportionally() throws {
    // 1. <= 2560px image is returned untouched (same CGImage reference, zero copy)
    let exact2560 = try makeSolidBackingStore(width: 2560, height: 1440, scaleFactor: 2.0)
    let unchanged = VisionOCRService.downscaledForScanning(exact2560)
    #expect(unchanged === exact2560.cgImage)
    #expect(unchanged.width == 2560)
    #expect(unchanged.height == 1440)

    // 2. 4608x2592 (16:9 5K-class Retina display) downscales proportionally to exact 2560x1440
    let large5K = try makeSolidBackingStore(width: 4608, height: 2592, scaleFactor: 2.0)
    let downscaled = VisionOCRService.downscaledForScanning(large5K)
    #expect(downscaled !== large5K.cgImage)
    #expect(downscaled.width == 2560)
    #expect(downscaled.height == 1440)

    // 3. Single-pass VisionWorkerCodec downscale+RGBA extraction produces exact target dimensions & RGBA bytes.
    let singlePass = try #require(
        VisionWorkerCodec.extractPremultipliedRGBABytes(
            from: large5K.cgImage,
            maxEdge: VisionOCRService.defaultScanMaxEdge
        )
    )
    #expect(singlePass.width == 2560)
    #expect(singlePass.height == 1440)
    #expect(singlePass.bytesPerRow == 2560 * 4)
    #expect(singlePass.data.count == 2560 * 1440 * 4)
}

// MARK: - VisionWorkerServer Idle Timeout & EOF Exit Tests

@Test func visionWorkerServerExitsCleanlyOnIdleTimeout() throws {
    let (inRead, inWrite) = try makePipe()
    let (outRead, outWrite) = try makePipe()
    defer {
        Darwin.close(inRead)
        Darwin.close(inWrite)
        Darwin.close(outRead)
        Darwin.close(outWrite)
    }

    let start = Date()
    let exitCode = VisionWorkerServer.run(
        inputFD: inRead,
        outputFD: outWrite,
        idleTimeoutSeconds: 0.05
    )
    let elapsed = Date().timeIntervalSince(start)

    #expect(exitCode == 0)
    #expect(elapsed < 2.0)
}

@Test func visionWorkerServerExitsCleanlyOnImmediateEOF() throws {
    let (inRead, inWrite) = try makePipe()
    let (outRead, outWrite) = try makePipe()
    defer {
        Darwin.close(inRead)
        Darwin.close(outRead)
        Darwin.close(outWrite)
    }

    // Close write end immediately so poll sees EOF/POLLHUP
    Darwin.close(inWrite)

    let start = Date()
    let exitCode = VisionWorkerServer.run(
        inputFD: inRead,
        outputFD: outWrite,
        idleTimeoutSeconds: 10.0
    )
    let elapsed = Date().timeIntervalSince(start)

    #expect(exitCode == 0)
    #expect(elapsed < 1.0)
}

@Test func visionWorkerServerHandlesRequestFrameAndExitsOnEOF() throws {
    let (inRead, inWrite) = try makePipe()
    let (outRead, outWrite) = try makePipe()
    defer {
        Darwin.close(inRead)
        Darwin.close(outRead)
        Darwin.close(outWrite)
    }

    let blank = try makeSolidBackingStore(width: 64, height: 32, r: 0xFF, g: 0xFF, b: 0xFF, a: 0xFF, scaleFactor: 1.0)
    let extracted = try #require(VisionWorkerCodec.extractPremultipliedRGBABytes(from: blank.cgImage))
    let header = VisionWorkerRequestHeader(
        op: .recognizeText,
        width: 64,
        height: 32,
        scaleFactor: 1.0,
        bytesPerRow: extracted.bytesPerRow,
        config: nil,
        byteLength: extracted.0.count
    )

    try VisionWorkerCodec.writeRequestFrame(to: inWrite, header: header, payload: extracted.0)
    Darwin.close(inWrite)

    let exitCode = VisionWorkerServer.run(
        inputFD: inRead,
        outputFD: outWrite,
        idleTimeoutSeconds: 5.0
    )
    #expect(exitCode == 0)

    let response = try VisionWorkerCodec.readResponseFrame(from: outRead)
    #expect(response.ok == true)
    #expect(response.ocrResult == OCRResult(fullText: "", lines: []))
}

private func renderSyntheticTextImageForWorker(
    width: Int,
    height: Int,
    lines: [(text: String, x: CGFloat, baselineFromBottom: CGFloat)],
    fontName: String = "Menlo",
    fontSize: CGFloat = 28
) throws -> ImageBackingStore {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    struct ContextError: Error {}
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        throw ContextError()
    }

    context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
    let black = CGColor(colorSpace: colorSpace, components: [0.05, 0.05, 0.05, 1.0])!

    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.textMatrix = .identity

    for entry in lines {
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: black
        ]
        let attributed = NSAttributedString(
            string: entry.text,
            attributes: attributes as [NSAttributedString.Key: Any]
        )
        let ctLine = CTLineCreateWithAttributedString(attributed)
        context.textPosition = CGPoint(x: entry.x, y: entry.baselineFromBottom)
        CTLineDraw(ctLine, context)
    }

    guard let cgImage = context.makeImage() else {
        throw ContextError()
    }
    return ImageBackingStore(cgImage: cgImage, scaleFactor: 2.0)
}

@Test func visionWorkerServerScanRedactionMapsDownscaledBoundingBoxesBackToOriginalPixelSpace() throws {
    let (inRead, inWrite) = try makePipe()
    let (outRead, outWrite) = try makePipe()
    defer {
        Darwin.close(inRead)
        Darwin.close(outRead)
        Darwin.close(outWrite)
    }

    // Render downscaled 1280x720 image with sensitive text in the lower-right region
    // so both matches land well past x=900 / y=850 when mapped onto 2560x1440 original pixel space.
    let downscaledImage = try renderSyntheticTextImageForWorker(
        width: 1280,
        height: 720,
        lines: [
            (text: "Key: \("SK-")proj-abc123def456ghi789jkl012", x: 360, baselineFromBottom: 250),
            (text: "Contact: alice@corp.io", x: 520, baselineFromBottom: 140)
        ],
        fontName: "Menlo",
        fontSize: 36
    )
    let extracted = try #require(VisionWorkerCodec.extractPremultipliedRGBABytes(from: downscaledImage.cgImage))
    let header = VisionWorkerRequestHeader(
        op: .scanRedaction,
        width: 1280,
        height: 720,
        scaleFactor: 2.0,
        bytesPerRow: extracted.bytesPerRow,
        config: .default,
        byteLength: extracted.0.count,
        originalWidth: 2560,
        originalHeight: 1440
    )

    // Write request on a background thread so a 1280x720 payload (~3.6 MB) never deadlocks the 64 KB pipe buffer!
    let writerGroup = DispatchGroup()
    writerGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        defer {
            Darwin.close(inWrite)
            writerGroup.leave()
        }
        try? VisionWorkerCodec.writeRequestFrame(to: inWrite, header: header, payload: extracted.0)
    }

    let exitCode = VisionWorkerServer.run(
        inputFD: inRead,
        outputFD: outWrite,
        idleTimeoutSeconds: 10.0
    )
    writerGroup.wait()

    #expect(exitCode == 0)

    let response = try VisionWorkerCodec.readResponseFrame(from: outRead)
    #expect(response.ok == true)

    let candidates = try #require(response.candidates).map { $0.toCandidate() }
    let keyCandidate = candidates.first { $0.ruleID == "openai-api-key" && $0.severity == .high }
    let emailCandidate = candidates.first { $0.ruleID == "email-address" && $0.severity == .medium }

    #expect(keyCandidate != nil)
    #expect(emailCandidate != nil)

    if let email = emailCandidate {
        // Email sits in the lower-right region of the 1280x720 image -> MUST map past 1280x720 into 2560x1440 space.
        #expect(email.pixelRect.minX > 1300)
        #expect(email.pixelRect.maxX <= 2560)
        #expect(email.pixelRect.minY > 950)
        #expect(email.pixelRect.maxY <= 1440)
    }
    if let key = keyCandidate {
        #expect(key.pixelRect.minX > 850)
        #expect(key.pixelRect.maxX <= 2560)
        #expect(key.pixelRect.minY > 750)
        #expect(key.pixelRect.maxY <= 1440)
    }
}

// MARK: - Routing Failure & Standalone SnapSealVisionWorker Integration Tests

@Test func visionOCRServiceFailsExplicitlyWhenUnconfiguredOrWorkerFailsWithoutBackend() async throws {
    let backing = try makeSolidBackingStore(width: 64, height: 32, scaleFactor: 1.0)
    let unconfiguredClient = VisionWorkerClient()

    do {
        _ = try await VisionOCRService.recognizeText(
            in: backing,
            workerClient: unconfiguredClient,
            backend: nil
        )
        Issue.record("Expected recognizeText to fail when neither worker nor backend is configured")
    } catch let error as VisionWorkerError {
        #expect(
            error == .spawnFailed("Neither SnapSealVisionWorker nor an in-process Vision backend is configured.")
        )
    }

    do {
        _ = try await VisionOCRService.scanRedactionCandidates(
            in: backing,
            config: .default,
            workerClient: unconfiguredClient,
            backend: nil
        )
        Issue.record("Expected scanRedactionCandidates to fail when neither worker nor backend is configured")
    } catch let error as VisionWorkerError {
        #expect(
            error == .spawnFailed("Neither SnapSealVisionWorker nor an in-process Vision backend is configured.")
        )
    }

    // Configured with a missing worker path and no in-process backend -> must throw explicit spawn error.
    let brokenWorkerClient = VisionWorkerClient()
    brokenWorkerClient.configure(
        executableURL: URL(fileURLWithPath: "/nonexistent/SnapSealVisionWorker-\(UUID().uuidString)"),
        idleTimeoutSeconds: 5
    )
    defer { brokenWorkerClient.shutdown() }

    do {
        _ = try await VisionOCRService.recognizeText(
            in: backing,
            workerClient: brokenWorkerClient,
            backend: nil
        )
        Issue.record("Expected recognizeText to throw worker spawn error without silent fallback")
    } catch let error as VisionWorkerError {
        if case .spawnFailed = error {
            // Expected explicit worker spawn error.
        } else {
            Issue.record("Expected .spawnFailed error, got: \(error)")
        }
    }
}

private func findCompiledVisionWorkerExecutableURL() -> URL? {
    let fm = FileManager.default
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let candidates = [
        packageRoot.appendingPathComponent(".build/debug/SnapSealVisionWorker", isDirectory: false),
        packageRoot.appendingPathComponent(".build/release/SnapSealVisionWorker", isDirectory: false)
    ]

    return candidates
        .filter { fm.isExecutableFile(atPath: $0.path) }
        .max { lhs, rhs in
            let lDate = (try? fm.attributesOfItem(atPath: lhs.path)[.modificationDate] as? Date) ?? .distantPast
            let rDate = (try? fm.attributesOfItem(atPath: rhs.path)[.modificationDate] as? Date) ?? .distantPast
            return lDate < rDate
        }
}

@Suite(.serialized)
struct StandaloneVisionWorkerIntegrationTests {
@Test func visionWorkerClientSpawnsStandaloneSnapSealVisionWorkerProcess() async throws {
    let workerURL = try #require(
        findCompiledVisionWorkerExecutableURL(),
        "Expected compiled SnapSealVisionWorker executable under .build/"
    )

    let client = VisionWorkerClient()
    client.configure(executableURL: workerURL, idleTimeoutSeconds: 5)
    defer { client.shutdown() }

    let backing = try renderSyntheticTextImageForWorker(
        width: 1400,
        height: 360,
        lines: [
            (text: "Authorization: Bearer \("gho_")aBcDeFgH1234567890abcd", x: 60, baselineFromBottom: 230),
            (text: "Contact: alice@corp.io", x: 60, baselineFromBottom: 100)
        ],
        fontName: "Menlo",
        fontSize: 36
    )

    // Pass backend: nil to prove both OCR and redaction scan execute strictly inside SnapSealVisionWorker.
    let ocrResult = try await VisionOCRService.recognizeText(
        in: backing,
        workerClient: client,
        backend: nil
    )
    #expect(ocrResult.fullText.contains("Authorization"))
    #expect(ocrResult.fullText.contains("alice@corp.io"))

    let inProcessResult = try await VisionInProcessBackend().recognizeText(in: backing)
    #expect(ocrResult == inProcessResult)

    let candidates = try await VisionOCRService.scanRedactionCandidates(
        in: backing,
        config: .default,
        workerClient: client,
        backend: nil
    )
    #expect(candidates.contains { $0.severity == .high })
    #expect(candidates.contains { $0.ruleID == "email-address" && $0.severity == .medium })
}

@Test func visionWorkerClientEndToEndSharedMemoryTransportOverStandaloneWorkerLeavesZeroTempFiles() async throws {
    let workerURL = try #require(
        findCompiledVisionWorkerExecutableURL(),
        "Expected compiled SnapSealVisionWorker executable under .build/"
    )

    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory
    let pidPrefix = "\(VisionSharedMemoryRegion.filePrefix)\(getpid())-"
    func ownShmFiles() -> [String] {
        let names = (try? fm.contentsOfDirectory(atPath: tmpDir.path)) ?? []
        return names.filter { $0.hasPrefix(pidPrefix) }
    }

    let client = VisionWorkerClient()
    // Lower threshold to 1024 bytes so this end-to-end worker test exercises real mmap zero-copy transport.
    client.configure(
        executableURL: workerURL,
        idleTimeoutSeconds: 5,
        sharedMemoryThresholdBytes: 1024
    )
    defer { client.shutdown() }

    let backing = try renderSyntheticTextImageForWorker(
        width: 1400,
        height: 360,
        lines: [
            (text: "Token: \("ghp_")SharedMemToken1234567890abcd", x: 60, baselineFromBottom: 230),
            (text: "Contact: alice@corp.io", x: 60, baselineFromBottom: 100)
        ],
        fontName: "Menlo",
        fontSize: 36
    )

    let ocrResult = try await VisionOCRService.recognizeText(
        in: backing,
        workerClient: client,
        backend: nil
    )
    #expect(ocrResult.fullText.contains("Token"))
    #expect(ocrResult.fullText.contains("alice@corp.io"))
    #expect(ownShmFiles().isEmpty)

    let candidates = try await VisionOCRService.scanRedactionCandidates(
        in: backing,
        config: .default,
        workerClient: client,
        backend: nil
    )
    #expect(candidates.contains { $0.ruleID == "github-token" && $0.severity == .high })
    #expect(candidates.contains { $0.ruleID == "email-address" && $0.severity == .medium })
    #expect(ownShmFiles().isEmpty)
}
}

// MARK: - Zero-Copy Shared-Memory (mmap) Vision IPC Tests

@Test func visionWorkerSharedMemoryRoundTripZeroCopyCGImageAndAutomaticCleanup() throws {
    let fm = FileManager.default
    let customTmp = fm.temporaryDirectory.appendingPathComponent(
        "SnapSealVisionShmRoundTrip-\(UUID().uuidString)",
        isDirectory: true
    )
    try fm.createDirectory(at: customTmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: customTmp) }

    // 1. Small frame (<= 4 MiB default threshold) stays inline on pipe.
    let smallBacking = try makeSolidBackingStore(width: 64, height: 64, r: 0x11, g: 0x22, b: 0x33, a: 0xFF)
    let smallPrepared = try #require(
        VisionWorkerCodec.extractPremultipliedRGBAPayload(
            from: smallBacking.cgImage,
            temporaryDirectory: customTmp
        )
    )
    #expect(smallPrepared.payload.sharedMemoryPath == nil)
    #expect(smallPrepared.byteLength == 64 * 64 * 4)

    // 2. Large frame (> 4 MiB default threshold: 1280x1024 = 5.24 MiB) switches automatically to 0600 mmap file.
    let largeBacking = try makeSolidBackingStore(width: 1280, height: 1024, r: 0x45, g: 0x9A, b: 0xE1, a: 0xFF)
    let referenceBytes = try #require(VisionWorkerCodec.extractPremultipliedRGBABytes(from: largeBacking.cgImage))
    #expect(referenceBytes.0.count == 1280 * 1024 * 4)
    #expect(referenceBytes.0.count > VisionWorkerCodec.sharedMemoryThresholdBytes)

    let largePrepared = try #require(
        VisionWorkerCodec.extractPremultipliedRGBAPayload(
            from: largeBacking.cgImage,
            temporaryDirectory: customTmp
        )
    )
    defer { largePrepared.payload.cleanup() }

    let shmPath = try #require(largePrepared.payload.sharedMemoryPath)
    #expect(fm.fileExists(atPath: shmPath))
    let attrs = try fm.attributesOfItem(atPath: shmPath)
    let mode = try #require((attrs[.posixPermissions] as? NSNumber)?.intValue)
    #expect((mode & 0o777) == 0o600)

    // Send header-only frame over a real 64 KB POSIX pipe (would deadlock synchronously if 5.24 MB went inline!).
    let (reqRead, reqWrite) = try makePipe()
    defer {
        Darwin.close(reqRead)
        Darwin.close(reqWrite)
    }

    let header = VisionWorkerRequestHeader(
        op: .recognizeText,
        width: largePrepared.width,
        height: largePrepared.height,
        scaleFactor: 2.0,
        bytesPerRow: largePrepared.bytesPerRow,
        config: nil,
        byteLength: largePrepared.byteLength,
        sharedMemoryPath: shmPath
    )
    try VisionWorkerCodec.writeRequest(to: reqWrite, header: header, payload: largePrepared.payload)
    let (decodedHeader, decodedPayload) = try VisionWorkerCodec.readRequest(
        from: reqRead,
        allowedSharedMemoryDirectory: customTmp,
        unlinkSharedMemoryAfterMap: true
    )

    #expect(decodedHeader == header)
    // Worker unlinked the backing file immediately after mmap -> zero orphan temp files on disk!
    #expect(!fm.fileExists(atPath: shmPath))

    guard case .mappedFile(let mapping) = decodedPayload else {
        Issue.record("Expected .mappedFile payload for > 4 MiB shared-memory frame")
        return
    }
    #expect(mapping.byteLength == referenceBytes.0.count)

    // Reconstruct zero-copy CGImage backed directly by mmap pointer and verify bit-exact pixel parity.
    let reconstructed = try #require(
        VisionWorkerCodec.makeCGImage(
            from: decodedPayload,
            width: decodedHeader.width,
            height: decodedHeader.height,
            bytesPerRow: decodedHeader.bytesPerRow
        )
    )
    #expect(reconstructed.width == 1280)
    #expect(reconstructed.height == 1024)
    let reExtracted = try #require(VisionWorkerCodec.extractPremultipliedRGBABytes(from: reconstructed))
    #expect(reExtracted.0 == referenceBytes.0)

    // 3. Producer cleanup on unopened region (e.g. cancelled/failed before worker read) removes file cleanly.
    var scopedPath: String?
    do {
        let ephemeral = try #require(
            VisionWorkerCodec.extractPremultipliedRGBAPayload(
                from: smallBacking.cgImage,
                sharedMemoryThreshold: 16,
                temporaryDirectory: customTmp
            )
        )
        let path = try #require(ephemeral.payload.sharedMemoryPath)
        scopedPath = path
        #expect(fm.fileExists(atPath: path))
    }
    if let scopedPath {
        #expect(!fm.fileExists(atPath: scopedPath))
    }
    let leftover = try fm.contentsOfDirectory(at: customTmp, includingPropertiesForKeys: nil)
    #expect(leftover.isEmpty)
}

@Test func visionWorkerSharedMemoryRejectsSymlinkSizeMismatchHardLinkPrefixAndOutsideTempDirFailClosed() throws {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory.appendingPathComponent(
        "SnapSealVisionShmSecurity-\(UUID().uuidString)",
        isDirectory: true
    )
    let allowedTmp = rootDir.appendingPathComponent("allowed", isDirectory: true)
    let outsideDir = rootDir.appendingPathComponent("outside", isDirectory: true)
    try fm.createDirectory(at: allowedTmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: rootDir) }

    let payloadBytes = Data(repeating: 0xAB, count: 4096)

    // 1. Symlink inside allowed dir pointing to external decoy -> rejected with ELOOP; decoy untouched.
    let decoyURL = outsideDir.appendingPathComponent("decoy-secret.bin", isDirectory: false)
    try payloadBytes.write(to: decoyURL)
    let symlinkURL = allowedTmp.appendingPathComponent("\(VisionSharedMemoryRegion.filePrefix)symlink-test")
    try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: decoyURL)

    do {
        _ = try VisionWorkerCodec.mapSharedMemoryReadOnly(
            path: symlinkURL.path,
            expectedByteLength: payloadBytes.count,
            allowedDirectory: allowedTmp
        )
        Issue.record("Expected symlink shared-memory path to be rejected fail-closed")
    } catch let error as VisionWorkerError {
        #expect(error == .ioError(ELOOP))
    }
    #expect(fm.fileExists(atPath: decoyURL.path))
    #expect(try Data(contentsOf: decoyURL) == payloadBytes)

    // 2. Exact byte-length mismatch -> rejected fail-closed without unlinking file.
    let validFileURL = allowedTmp.appendingPathComponent("\(VisionSharedMemoryRegion.filePrefix)size-test")
    try payloadBytes.write(to: validFileURL)
    for badLength in [payloadBytes.count - 1, payloadBytes.count + 1] {
        do {
            _ = try VisionWorkerCodec.mapSharedMemoryReadOnly(
                path: validFileURL.path,
                expectedByteLength: badLength,
                allowedDirectory: allowedTmp
            )
            Issue.record("Expected size mismatch (\(badLength)) to be rejected fail-closed")
        } catch let error as VisionWorkerError {
            #expect(error == .invalidImageData)
        }
        #expect(fm.fileExists(atPath: validFileURL.path))
    }

    // 3. Hard link (`st_nlink > 1`) -> rejected fail-closed.
    let hardLinkURL = allowedTmp.appendingPathComponent("\(VisionSharedMemoryRegion.filePrefix)hardlink-alias")
    #expect(Darwin.link(validFileURL.path, hardLinkURL.path) == 0)
    do {
        _ = try VisionWorkerCodec.mapSharedMemoryReadOnly(
            path: validFileURL.path,
            expectedByteLength: payloadBytes.count,
            allowedDirectory: allowedTmp
        )
        Issue.record("Expected multi-link file (st_nlink > 1) to be rejected fail-closed")
    } catch let error as VisionWorkerError {
        #expect(error == .invalidImageData)
    }
    try fm.removeItem(at: hardLinkURL)

    // 4. Disallowed basename prefix inside allowed dir -> rejected fail-closed.
    let badPrefixURL = allowedTmp.appendingPathComponent("not-snapseal-prefix.bin")
    try payloadBytes.write(to: badPrefixURL)
    do {
        _ = try VisionWorkerCodec.mapSharedMemoryReadOnly(
            path: badPrefixURL.path,
            expectedByteLength: payloadBytes.count,
            allowedDirectory: allowedTmp
        )
        Issue.record("Expected wrong basename prefix to be rejected fail-closed")
    } catch let error as VisionWorkerError {
        #expect(error == .invalidImageData)
    }

    // 5. File outside allowed temp dir even with valid prefix -> rejected fail-closed.
    let outsideValidPrefixURL = outsideDir.appendingPathComponent("\(VisionSharedMemoryRegion.filePrefix)outside-test")
    try payloadBytes.write(to: outsideValidPrefixURL)
    do {
        _ = try VisionWorkerCodec.mapSharedMemoryReadOnly(
            path: outsideValidPrefixURL.path,
            expectedByteLength: payloadBytes.count,
            allowedDirectory: allowedTmp
        )
        Issue.record("Expected file outside allowed temp directory to be rejected fail-closed")
    } catch let error as VisionWorkerError {
        #expect(error == .invalidImageData)
    }
}
