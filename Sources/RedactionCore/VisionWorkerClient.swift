import CanvasModel
import CoreGraphics
import Darwin
import Foundation
import os

private actor AsyncSerialGate {
    private var isLocked = false
    private var nextWaiterID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []

    func acquire() async throws {
        try Task.checkCancellation()
        if !isLocked {
            isLocked = true
            return
        }

        let waiterID = nextWaiterID
        nextWaiterID &+= 1

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !isLocked {
                    isLocked = true
                    continuation.resume(returning: ())
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    private func cancelWaiter(id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: ())
        }
    }
}

private final class WorkerProcessHandle: @unchecked Sendable {
    let generation: UInt64
    let process: Process
    let stdinPipe: Pipe
    let stdoutPipe: Pipe
    private let pipesClosedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    init(
        generation: UInt64,
        process: Process,
        stdinPipe: Pipe,
        stdoutPipe: Pipe
    ) {
        self.generation = generation
        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
    }

    var stdinFD: Int32 {
        stdinPipe.fileHandleForWriting.fileDescriptor
    }

    var stdoutFD: Int32 {
        stdoutPipe.fileHandleForReading.fileDescriptor
    }

    var isRunning: Bool {
        process.isRunning
    }

    func terminate(forceKill: Bool) {
        let pid = process.processIdentifier
        if pid > 0 && process.isRunning {
            if forceKill {
                _ = Darwin.kill(pid, SIGKILL)
            } else {
                process.terminate()
            }
        }
    }

    func closePipes() {
        let shouldClose = pipesClosedLock.withLock { closed -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        try? stdinPipe.fileHandleForWriting.close()
        try? stdoutPipe.fileHandleForReading.close()
    }
}

internal final class VisionWorkerClient: Sendable {
    static let shared = VisionWorkerClient()

    private struct State: Sendable {
        var executableURL: URL?
        var idleTimeoutSeconds: TimeInterval = 45
        var sharedMemoryThresholdBytes: Int = VisionWorkerCodec.sharedMemoryThresholdBytes
        var configEpoch: UInt64 = 0
        var activeHandle: WorkerProcessHandle?
        var nextGeneration: UInt64 = 0
        var inFlightGeneration: UInt64?
        var cancelledGeneration: UInt64?
    }

    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    private let serialGate = AsyncSerialGate()
    private let ioQueue = DispatchQueue(label: "com.snapseal.vision-worker.client", qos: .userInitiated)

    init() {}

    var isConfigured: Bool {
        stateLock.withLock { $0.executableURL != nil }
    }

    func configure(
        executableURL: URL?,
        idleTimeoutSeconds: TimeInterval = 45,
        sharedMemoryThresholdBytes: Int = VisionWorkerCodec.sharedMemoryThresholdBytes
    ) {
        let handleToClose: WorkerProcessHandle? = stateLock.withLock { state in
            let changed = (state.executableURL != executableURL) || (state.idleTimeoutSeconds != idleTimeoutSeconds)
            state.executableURL = executableURL
            state.idleTimeoutSeconds = max(1, idleTimeoutSeconds)
            state.sharedMemoryThresholdBytes = max(0, sharedMemoryThresholdBytes)
            state.configEpoch &+= 1
            guard changed || executableURL == nil else { return nil }
            let existing = state.activeHandle
            state.activeHandle = nil
            if let existing {
                if state.inFlightGeneration == existing.generation {
                    existing.terminate(forceKill: true)
                    return nil
                }
                return existing
            }
            return nil
        }

        if let handleToClose {
            handleToClose.terminate(forceKill: false)
            handleToClose.closePipes()
        }
    }

    func shutdown() {
        let handleToClose: WorkerProcessHandle? = stateLock.withLock { state in
            state.configEpoch &+= 1
            let existing = state.activeHandle
            state.activeHandle = nil
            if let existing {
                if state.inFlightGeneration == existing.generation {
                    state.cancelledGeneration = existing.generation
                    existing.terminate(forceKill: true)
                    return nil
                }
                return existing
            }
            return nil
        }

        if let handleToClose {
            handleToClose.terminate(forceKill: false)
            handleToClose.closePipes()
        }
    }

    func recognizeText(in backingStore: ImageBackingStore) async throws -> OCRResult {
        try Task.checkCancellation()
        let shmThreshold = stateLock.withLock { $0.sharedMemoryThresholdBytes }
        guard let prepared = VisionWorkerCodec.extractPremultipliedRGBAPayload(
            from: backingStore.cgImage,
            maxEdge: nil,
            sharedMemoryThreshold: shmThreshold
        ) else {
            throw VisionWorkerError.invalidImageData
        }
        defer { prepared.payload.cleanup() }

        let header = VisionWorkerRequestHeader(
            op: .recognizeText,
            width: prepared.width,
            height: prepared.height,
            scaleFactor: Double(backingStore.scaleFactor),
            bytesPerRow: prepared.bytesPerRow,
            config: nil,
            byteLength: prepared.byteLength,
            sharedMemoryPath: prepared.payload.sharedMemoryPath
        )

        let response = try await sendRequest(header: header, payload: prepared.payload)
        guard response.ok, let ocrResult = response.ocrResult else {
            throw VisionWorkerError.workerFailed(response.error ?? "Missing OCR result.")
        }
        return ocrResult
    }

    func scanRedactionCandidates(
        in backingStore: ImageBackingStore,
        config: RedactionConfig
    ) async throws -> [RedactionCandidate] {
        try Task.checkCancellation()
        let shmThreshold = stateLock.withLock { $0.sharedMemoryThresholdBytes }
        guard let prepared = VisionWorkerCodec.extractPremultipliedRGBAPayload(
            from: backingStore.cgImage,
            maxEdge: VisionOCRService.defaultScanMaxEdge,
            sharedMemoryThreshold: shmThreshold
        ) else {
            throw VisionWorkerError.invalidImageData
        }
        defer { prepared.payload.cleanup() }

        let header = VisionWorkerRequestHeader(
            op: .scanRedaction,
            width: prepared.width,
            height: prepared.height,
            scaleFactor: Double(backingStore.scaleFactor),
            bytesPerRow: prepared.bytesPerRow,
            config: config,
            byteLength: prepared.byteLength,
            originalWidth: backingStore.cgImage.width,
            originalHeight: backingStore.cgImage.height,
            sharedMemoryPath: prepared.payload.sharedMemoryPath
        )

        let response = try await sendRequest(header: header, payload: prepared.payload)
        guard response.ok, let dtos = response.candidates else {
            throw VisionWorkerError.workerFailed(response.error ?? "Missing redaction candidates.")
        }
        return dtos.map { $0.toCandidate() }
    }

    // MARK: - Serialized Pipe / Shared-Memory RPC

    private func sendRequest(
        header: VisionWorkerRequestHeader,
        payload: VisionWorkerPreparedPayload
    ) async throws -> VisionWorkerResponse {
        try Task.checkCancellation()
        try await serialGate.acquire()

        do {
            try Task.checkCancellation()
            let response = try await performSerializedRPC(header: header, payload: payload)
            await serialGate.release()
            return response
        } catch {
            await serialGate.release()
            throw error
        }
    }

    private func performSerializedRPC(
        header: VisionWorkerRequestHeader,
        payload: VisionWorkerPreparedPayload
    ) async throws -> VisionWorkerResponse {
        let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ioQueue.async { [self] in
                    let result = self.executeRPCSync(
                        header: header,
                        payload: payload,
                        cancelFlag: cancelFlag
                    )
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            cancelFlag.withLock { $0 = true }
            self.killInFlightWorkerForCancellation()
        }
    }

    private func killInFlightWorkerForCancellation() {
        let handleToKill: WorkerProcessHandle? = stateLock.withLock { state in
            guard let inFlight = state.inFlightGeneration else { return nil }
            state.cancelledGeneration = inFlight
            if let active = state.activeHandle, active.generation == inFlight {
                state.activeHandle = nil
                return active
            }
            return nil
        }
        handleToKill?.terminate(forceKill: true)
    }

    private func executeRPCSync(
        header: VisionWorkerRequestHeader,
        payload: VisionWorkerPreparedPayload,
        cancelFlag: OSAllocatedUnfairLock<Bool>
    ) -> Result<VisionWorkerResponse, Error> {
        defer { payload.cleanup() }

        if cancelFlag.withLock({ $0 }) {
            return .failure(CancellationError())
        }

        let startEpoch = stateLock.withLock { $0.configEpoch }

        // Allow at most 1 transparent respawn if a reused worker exited right at its idle timeout.
        for attempt in 0..<2 {
            if cancelFlag.withLock({ $0 }) {
                return .failure(CancellationError())
            }

            let handle: WorkerProcessHandle
            let wasReused: Bool
            do {
                (handle, wasReused) = try acquireOrSpawnHandle(expectedEpoch: startEpoch)
            } catch {
                return .failure(error)
            }

            // Re-check cancellation right after registering in-flight generation.
            if cancelFlag.withLock({ $0 }) {
                clearInFlight(generation: handle.generation)
                disposeHandle(handle, forceKill: true)
                return .failure(CancellationError())
            }

            do {
                try VisionWorkerCodec.writeRequest(to: handle.stdinFD, header: header, payload: payload)
                let response = try VisionWorkerCodec.readResponseFrame(from: handle.stdoutFD)
                let outcome = finishInFlight(handle: handle, keepAlive: !cancelFlag.withLock({ $0 }))
                if outcome.wasCancelled || cancelFlag.withLock({ $0 }) {
                    clearInFlight(generation: handle.generation)
                    disposeHandle(handle, forceKill: true)
                    return .failure(CancellationError())
                }
                if outcome.shouldClosePipes {
                    handle.closePipes()
                }
                return .success(response)
            } catch {
                let outcome = finishInFlight(handle: handle, keepAlive: false)
                disposeHandle(handle, forceKill: true)

                if outcome.wasCancelled || cancelFlag.withLock({ $0 }) {
                    return .failure(CancellationError())
                }

                // Never retry/respawn if configuration changed, shutdown() ran mid-RPC,
                // or the worker already unlinked a shared-memory payload before failing.
                let epochUnchanged = stateLock.withLock { $0.configEpoch == startEpoch && $0.executableURL != nil }
                if wasReused && attempt == 0 && epochUnchanged && payload.canRetryAfterWorkerExit {
                    continue
                }
                return .failure(error)
            }
        }

        return .failure(VisionWorkerError.workerFailed("Exhausted worker retry attempts."))
    }

    private func acquireOrSpawnHandle(expectedEpoch: UInt64) throws -> (WorkerProcessHandle, wasReused: Bool) {
        let lookup: (
            existing: WorkerProcessHandle?,
            stale: WorkerProcessHandle?,
            url: URL?,
            timeout: TimeInterval,
            configEpoch: UInt64,
            nextGen: UInt64
        ) = stateLock.withLock { state in
            guard state.configEpoch == expectedEpoch else {
                return (nil, nil, nil, state.idleTimeoutSeconds, state.configEpoch, state.nextGeneration)
            }
            if let existing = state.activeHandle, existing.isRunning {
                state.inFlightGeneration = existing.generation
                state.cancelledGeneration = nil
                return (existing, nil, state.executableURL, state.idleTimeoutSeconds, state.configEpoch, existing.generation)
            }
            let stale = state.activeHandle
            state.activeHandle = nil
            state.nextGeneration &+= 1
            let gen = state.nextGeneration
            return (nil, stale, state.executableURL, state.idleTimeoutSeconds, state.configEpoch, gen)
        }

        if let stale = lookup.stale {
            stale.terminate(forceKill: false)
            stale.closePipes()
        }

        if let existing = lookup.existing {
            return (existing, wasReused: true)
        }

        guard let executableURL = lookup.url else {
            throw VisionWorkerError.spawnFailed("Worker executable URL is not configured.")
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        VisionWorkerCodec.suppressSigPipe(on: stdinPipe.fileHandleForWriting.fileDescriptor)

        let process = Process()
        process.executableURL = executableURL
        process.arguments = [
            "--idle-timeout",
            "\(max(1, Int(lookup.timeout.rounded())))"
        ]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let gen = lookup.nextGen
        let handle = WorkerProcessHandle(
            generation: gen,
            process: process,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe
        )

        // Release parent-side pipe FDs promptly when an idle warm worker exits on timeout.
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            let handleToClose: WorkerProcessHandle? = self.stateLock.withLock { state in
                guard state.activeHandle?.generation == gen,
                      state.inFlightGeneration != gen else {
                    return nil
                }
                let exiting = state.activeHandle
                state.activeHandle = nil
                return exiting
            }
            handleToClose?.closePipes()
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            throw VisionWorkerError.spawnFailed(error.localizedDescription)
        }

        // Close child-owned pipe ends in the parent so EOF propagates immediately when the worker exits.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()

        let accepted: Bool = stateLock.withLock { state in
            guard state.configEpoch == lookup.configEpoch, state.executableURL != nil else {
                return false
            }
            state.activeHandle = handle
            state.inFlightGeneration = handle.generation
            state.cancelledGeneration = nil
            return true
        }

        guard accepted else {
            disposeHandle(handle, forceKill: true)
            throw VisionWorkerError.spawnFailed("Worker invalidated during spawn")
        }

        return (handle, wasReused: false)
    }

    private func finishInFlight(
        handle: WorkerProcessHandle,
        keepAlive: Bool
    ) -> (wasCancelled: Bool, shouldClosePipes: Bool) {
        stateLock.withLock { state in
            let wasCancelled = (state.cancelledGeneration == handle.generation)
            if state.inFlightGeneration == handle.generation {
                state.inFlightGeneration = nil
            }
            if state.cancelledGeneration == handle.generation {
                state.cancelledGeneration = nil
            }
            var shouldClosePipes = false
            if !keepAlive || wasCancelled || !handle.isRunning {
                if state.activeHandle?.generation == handle.generation {
                    state.activeHandle = nil
                    shouldClosePipes = !handle.isRunning
                }
            }
            return (wasCancelled, shouldClosePipes)
        }
    }

    private func clearInFlight(generation: UInt64) {
        stateLock.withLock { state in
            if state.inFlightGeneration == generation {
                state.inFlightGeneration = nil
            }
            if state.cancelledGeneration == generation {
                state.cancelledGeneration = nil
            }
            if state.activeHandle?.generation == generation {
                state.activeHandle = nil
            }
        }
    }

    private func disposeHandle(_ handle: WorkerProcessHandle, forceKill: Bool) {
        handle.terminate(forceKill: forceKill)
        handle.closePipes()
    }
}
