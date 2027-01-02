import CanvasModel
import CoreGraphics
import Darwin
import Foundation
import os
import RedactionCore

/// Headless Vision worker server loop. Runs without initializing AppKit/WindowServer
/// and exits cleanly after `idleTimeoutSeconds` so macOS reclaims 100% of Espresso/ANE memory.
public enum VisionWorkerServer {
    private static let backend = VisionInProcessBackend()

    public static func run(idleTimeoutSeconds: TimeInterval = 45) -> Int32 {
        Darwin.signal(SIGPIPE, SIG_IGN)

        let ipcInputFD = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3)
        guard ipcInputFD >= 0 else {
            return 1
        }
        let ipcOutputFD = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard ipcOutputFD >= 0 else {
            Darwin.close(ipcInputFD)
            return 1
        }
        defer {
            Darwin.close(ipcInputFD)
            Darwin.close(ipcOutputFD)
        }

        // Redirect stdin/stdout to /dev/null so Apple Vision/CoreML/Espresso diagnostic output
        // written to stdout can never corrupt the framed binary IPC stream.
        let devNullFD = Darwin.open("/dev/null", O_RDWR)
        if devNullFD >= 0 {
            _ = Darwin.dup2(devNullFD, STDIN_FILENO)
            _ = Darwin.dup2(devNullFD, STDOUT_FILENO)
            if devNullFD > STDERR_FILENO {
                Darwin.close(devNullFD)
            }
        }

        VisionWorkerCodec.suppressSigPipe(on: ipcOutputFD)
        return run(
            inputFD: ipcInputFD,
            outputFD: ipcOutputFD,
            idleTimeoutSeconds: idleTimeoutSeconds
        )
    }

    internal static func run(
        inputFD: Int32,
        outputFD: Int32,
        idleTimeoutSeconds: TimeInterval
    ) -> Int32 {
        VisionWorkerCodec.suppressSigPipe(on: outputFD)

        let timeoutMs: Int32 = {
            if !idleTimeoutSeconds.isFinite || idleTimeoutSeconds <= 0 {
                return 0
            }
            let ms = idleTimeoutSeconds * 1000.0
            if ms >= Double(Int32.max) {
                return Int32.max
            }
            return max(1, Int32(ms.rounded()))
        }()

        while true {
            var pfd = pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, timeoutMs)
            if rc == 0 {
                // Idle timeout reached: exit cleanly so OS reclaims Vision/Espresso/ANE memory.
                return 0
            }
            if rc < 0 {
                if errno == EINTR {
                    continue
                }
                return 1
            }

            if (pfd.revents & Int16(POLLNVAL)) != 0 || (pfd.revents & Int16(POLLERR)) != 0 {
                return 0
            }
            if (pfd.revents & Int16(POLLIN)) == 0 && (pfd.revents & Int16(POLLHUP)) != 0 {
                return 0
            }

            let header: VisionWorkerRequestHeader
            let payload: VisionWorkerPayload
            do {
                (header, payload) = try VisionWorkerCodec.readRequest(from: inputFD)
            } catch VisionWorkerError.endOfFile {
                return 0
            } catch {
                let response = VisionWorkerResponse(ok: false, error: error.localizedDescription)
                try? VisionWorkerCodec.writeResponseFrame(to: outputFD, response: response)
                return 1
            }

            let response: VisionWorkerResponse = autoreleasepool {
                processRequest(header: header, payload: payload)
            }

            do {
                try VisionWorkerCodec.writeResponseFrame(to: outputFD, response: response)
            } catch {
                return 0
            }
        }
    }

    private static func processRequest(
        header: VisionWorkerRequestHeader,
        payload: VisionWorkerPayload
    ) -> VisionWorkerResponse {
        guard let cgImage = VisionWorkerCodec.makeCGImage(
            from: payload,
            width: header.width,
            height: header.height,
            bytesPerRow: header.bytesPerRow
        ) else {
            return VisionWorkerResponse(ok: false, error: "Invalid image payload.")
        }

        let backingStore = ImageBackingStore(
            cgImage: cgImage,
            scaleFactor: CGFloat(max(1.0, header.scaleFactor))
        )

        switch header.op {
        case .recognizeText:
            let result = runBlocking {
                try await backend.recognizeText(in: backingStore)
            }
            switch result {
            case .success(let ocrResult):
                return VisionWorkerResponse(ok: true, ocrResult: ocrResult)
            case .failure(let error):
                return VisionWorkerResponse(ok: false, error: error.localizedDescription)
            }

        case .scanRedaction:
            let config = header.config ?? .default
            let targetSize: CGSize?
            if let origW = header.originalWidth, let origH = header.originalHeight, origW > 0, origH > 0 {
                targetSize = CGSize(width: CGFloat(origW), height: CGFloat(origH))
            } else {
                targetSize = nil
            }
            let result = runBlocking {
                try await backend.scanRedactionCandidates(
                    in: backingStore,
                    config: config,
                    targetImageSize: targetSize
                )
            }
            switch result {
            case .success(let candidates):
                return VisionWorkerResponse(
                    ok: true,
                    candidates: candidates.map(RedactionCandidateDTO.init(from:))
                )
            case .failure(let error):
                return VisionWorkerResponse(ok: false, error: error.localizedDescription)
            }
        }
    }

    private static func runBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) -> Result<T, Error> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        Task {
            let outcome: Result<T, Error>
            do {
                outcome = .success(try await operation())
            } catch {
                outcome = .failure(error)
            }
            box.withLock { $0 = outcome }
            semaphore.signal()
        }
        semaphore.wait()
        return box.withLock { $0 } ?? .failure(VisionWorkerError.workerFailed("No result returned."))
    }
}
