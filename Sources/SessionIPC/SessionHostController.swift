import Darwin
import Foundation
import os

private final class SessionProcessHandle: @unchecked Sendable {
    let generation: UInt64
    let process: Process
    let toSessionPipe: Pipe
    let fromSessionPipe: Pipe

    private let writeLock = OSAllocatedUnfairLock()
    private let writeClosedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let sentSeqLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    init(
        generation: UInt64,
        process: Process,
        toSessionPipe: Pipe,
        fromSessionPipe: Pipe
    ) {
        self.generation = generation
        self.process = process
        self.toSessionPipe = toSessionPipe
        self.fromSessionPipe = fromSessionPipe
    }

    var isRunning: Bool {
        process.isRunning
    }

    var pid: pid_t? {
        let value = process.processIdentifier
        return value > 0 ? value : nil
    }

    var lastSentCommandSeq: UInt64 {
        sentSeqLock.withLock { $0 }
    }

    @discardableResult
    func writeCommand(_ command: HostToSessionCommand) -> Bool {
        writeLock.withLock {
            let isClosed = writeClosedLock.withLock { $0 }
            guard !isClosed else { return false }
            let fd = toSessionPipe.fileHandleForWriting.fileDescriptor
            guard fd >= 0 else { return false }
            let nextSeq = sentSeqLock.withLock { current -> UInt64 in
                current &+= 1
                return current
            }
            let envelope = HostToSessionEnvelope(seq: nextSeq, command: command)
            do {
                try SessionIPCCodec.writeFrame(envelope, to: fd)
                return true
            } catch {
                return false
            }
        }
    }

    func closeWritePipe() {
        writeLock.withLock {
            let shouldClose = writeClosedLock.withLock { closed -> Bool in
                if closed { return false }
                closed = true
                return true
            }
            guard shouldClose else { return }
            try? toSessionPipe.fileHandleForWriting.close()
        }
    }
}

/// Manages the lifecycle and framed POSIX-pipe IPC of the ephemeral `SnapSealSession` subprocess
/// on behalf of the ultra-thin resident `SnapSeal` Host.
@MainActor
public final class SessionHostController {
    private let executableURLProvider: @Sendable () -> URL?
    public let closedPinsDirectoryURL: URL?
    public let idleTimeoutSeconds: TimeInterval
    private let autoCopyProvider: @MainActor () -> Bool

    private let handleBox = OSAllocatedUnfairLock<SessionProcessHandle?>(initialState: nil)
    private var nextGeneration: UInt64 = 0

    public private(set) var state: SessionStateSnapshot
    public var onStateDidChange: (@MainActor (SessionStateSnapshot) -> Void)?
    public var onPongReceived: (@MainActor (UInt64) -> Void)?
    public var onSessionExited: (@MainActor () -> Void)?
    public var onRequestSetAutoCopyOnSelection: (@MainActor (Bool) -> Void)?
    public var onRequestToggleLaunchAtLogin: (@MainActor () -> Void)?
    public var onRequestRefreshHostSettings: (@MainActor () -> Void)?
    public var onRequestQuitHost: (@MainActor () -> Void)?

    public init(
        executableURLProvider: @escaping @Sendable () -> URL?,
        closedPinsDirectoryURL: URL? = nil,
        idleTimeoutSeconds: TimeInterval = 45,
        autoCopyProvider: @escaping @MainActor () -> Bool
    ) {
        self.executableURLProvider = executableURLProvider
        self.closedPinsDirectoryURL = closedPinsDirectoryURL
        self.idleTimeoutSeconds = (idleTimeoutSeconds.isFinite && idleTimeoutSeconds > 0)
            ? idleTimeoutSeconds
            : 45
        self.autoCopyProvider = autoCopyProvider

        let initialClosedCount = closedPinsDirectoryURL.map { ClosedPinDirectoryHelper.countEntries(in: $0) } ?? 0
        self.state = SessionStateSnapshot(
            isCapturing: false,
            activePinCount: 0,
            clickThroughPinCount: 0,
            closedHistoryCount: initialClosedCount
        )
    }

    deinit {
        let existing = handleBox.withLock { handle -> SessionProcessHandle? in
            let current = handle
            handle = nil
            return current
        }
        if let existing {
            existing.closeWritePipe()
            if let pid = existing.pid, existing.isRunning {
                _ = Darwin.kill(pid, SIGTERM)
            }
        }
    }

    private var activeHandle: SessionProcessHandle? {
        get { handleBox.withLock { $0 } }
        set { handleBox.withLock { $0 = newValue } }
    }

    public var isSessionRunning: Bool {
        guard let handle = activeHandle else { return false }
        return handle.isRunning
    }

    public var currentSessionPID: pid_t? {
        guard let handle = activeHandle, handle.isRunning else { return nil }
        return handle.pid
    }

    /// Returns whether a closed pin can be reopened. In default memory-only mode, closed history lives
    /// strictly inside the running `SnapSealSession` (zero disk persistence). When optional disk archive
    /// mode is explicitly configured, inspects the configured directory without spawning `SnapSealSession`.
    public var canReopenClosedPin: Bool {
        if isSessionRunning {
            return state.closedHistoryCount > 0
        }
        guard let closedPinsDirectoryURL else {
            return false
        }
        return ClosedPinDirectoryHelper.countEntries(in: closedPinsDirectoryURL) > 0
    }

    public var clickThroughPinCount: Int {
        isSessionRunning ? state.clickThroughPinCount : 0
    }

    /// Sends a command to the active session, lazily spawning a fresh `SnapSealSession`
    /// (and immediately piping the command with zero extra round-trip) when cold or after an
    /// idle-boundary exit.
    public func send(_ command: HostToSessionCommand) {
        if case .shutdown = command {
            sendIfRunning(command)
            return
        }

        if let handle = activeHandle {
            if handle.isRunning && handle.writeCommand(command) {
                return
            }
            // Session exited right at the idle boundary or crashed; clear stale handle and respawn.
            clearHandle(matchingGeneration: handle.generation, closedCountOverride: nil, notifyExit: false)
        }

        guard let newHandle = spawnSession() else {
            return
        }
        if !newHandle.writeCommand(command) {
            clearHandle(matchingGeneration: newHandle.generation, closedCountOverride: nil, notifyExit: true)
        }
    }

    /// Sends a command ONLY if `SnapSealSession` is already running; never wakes a cold session.
    public func sendIfRunning(_ command: HostToSessionCommand) {
        guard let handle = activeHandle, handle.isRunning else {
            return
        }
        if !handle.writeCommand(command) {
            clearHandle(matchingGeneration: handle.generation, closedCountOverride: nil, notifyExit: true)
        }
    }

    /// Gracefully terminates any running `SnapSealSession` synchronously (used on Host quit),
    /// escalating to `SIGTERM` and `SIGKILL` if the child hangs past `timeoutSeconds`.
    public func shutdownSynchronously(timeoutSeconds: TimeInterval = 2.0) {
        guard let handle = activeHandle else {
            return
        }
        activeHandle = nil

        _ = handle.writeCommand(.shutdown)
        handle.closeWritePipe()

        let safeTimeout = (timeoutSeconds.isFinite && timeoutSeconds > 0) ? timeoutSeconds : 2.0
        let gracefulDeadline = Date().addingTimeInterval(safeTimeout)
        while handle.process.isRunning && Date() < gracefulDeadline {
            usleep(10_000)
        }

        if handle.process.isRunning, let pid = handle.pid {
            _ = Darwin.kill(pid, SIGTERM)
            let termDeadline = Date().addingTimeInterval(0.3)
            while handle.process.isRunning && Date() < termDeadline {
                usleep(10_000)
            }
        }

        if handle.process.isRunning, let pid = handle.pid {
            _ = Darwin.kill(pid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(0.3)
            while handle.process.isRunning && Date() < killDeadline {
                usleep(10_000)
            }
        }

        let closedCount = closedPinsDirectoryURL.map { ClosedPinDirectoryHelper.countEntries(in: $0) } ?? 0
        updateState(
            SessionStateSnapshot(
                isCapturing: false,
                activePinCount: 0,
                clickThroughPinCount: 0,
                closedHistoryCount: closedCount
            )
        )
    }

    /// Removes the optional Host-scoped closed-pin temp directory if disk archiving was enabled.
    public func cleanupClosedPinsDirectory() {
        if let closedPinsDirectoryURL {
            ClosedPinDirectoryHelper.removeDirectory(closedPinsDirectoryURL)
        }
        updateState(
            SessionStateSnapshot(
                isCapturing: state.isCapturing,
                activePinCount: state.activePinCount,
                clickThroughPinCount: state.clickThroughPinCount,
                closedHistoryCount: 0
            )
        )
    }

    // MARK: - Private Lifecycle

    private func spawnSession() -> SessionProcessHandle? {
        guard let executableURL = executableURLProvider() else {
            return nil
        }

        let toSessionPipe = Pipe()
        let fromSessionPipe = Pipe()
        SessionIPCCodec.suppressSigPipe(on: toSessionPipe.fileHandleForWriting.fileDescriptor)

        let idleTimeoutString = String(
            format: "%.3f",
            locale: Locale(identifier: "en_US_POSIX"),
            idleTimeoutSeconds
        )

        var arguments = [
            "--ipc-stdio",
            "--host-pid", "\(getpid())",
            "--idle-timeout", idleTimeoutString,
            "--auto-copy", autoCopyProvider() ? "1" : "0"
        ]
        if let closedPinsDirectoryURL {
            arguments.append(contentsOf: ["--closed-pins-dir", closedPinsDirectoryURL.path])
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = Self.sanitizedChildEnvironment()
        process.standardInput = toSessionPipe
        process.standardOutput = fromSessionPipe
        process.standardError = FileHandle.nullDevice

        nextGeneration &+= 1
        let generation = nextGeneration
        let handle = SessionProcessHandle(
            generation: generation,
            process: process,
            toSessionPipe: toSessionPipe,
            fromSessionPipe: fromSessionPipe
        )

        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.clearHandle(
                        matchingGeneration: generation,
                        closedCountOverride: nil,
                        notifyExit: true
                    )
                }
            }
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            try? toSessionPipe.fileHandleForReading.close()
            try? toSessionPipe.fileHandleForWriting.close()
            try? fromSessionPipe.fileHandleForReading.close()
            try? fromSessionPipe.fileHandleForWriting.close()
            return nil
        }

        // Close child-owned pipe ends in parent immediately so EOF propagates instantaneously.
        try? toSessionPipe.fileHandleForReading.close()
        try? fromSessionPipe.fileHandleForWriting.close()

        activeHandle = handle
        startReaderLoop(for: handle)
        return handle
    }

    private func startReaderLoop(for handle: SessionProcessHandle) {
        let generation = handle.generation
        let readHandle = handle.fromSessionPipe.fileHandleForReading
        let readFD = readHandle.fileDescriptor
        let readerQueue = DispatchQueue(
            label: "com.snapseal.session-host.reader.\(generation)",
            qos: .userInitiated
        )

        readerQueue.async { [weak self] in
            defer {
                try? readHandle.close()
            }

            while true {
                let event: SessionToHostEvent
                do {
                    event = try SessionIPCCodec.readFrame(SessionToHostEvent.self, from: readFD)
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.clearHandle(
                                matchingGeneration: generation,
                                closedCountOverride: nil,
                                notifyExit: true
                            )
                        }
                    }
                    return
                }

                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleEvent(event, generation: generation)
                    }
                }
            }
        }
    }

    private func handleEvent(_ event: SessionToHostEvent, generation: UInt64) {
        guard let current = activeHandle, current.generation == generation else {
            return
        }

        switch event {
        case .ready(_, let snapshot):
            updateState(snapshot)
        case .stateChanged(let snapshot):
            updateState(snapshot)
        case .pong(let id):
            onPongReceived?(id)
        case .requestIdleExit(let lastCommandSeq, let closedHistoryCount):
            // Two-phase race-free idle handshake: approve shutdown ONLY when no newer command
            // has been sent since `lastCommandSeq`. If a newer command is already in flight on
            // `toSessionPipe`, ignore this stale idle request so the live Session processes it.
            guard current.lastSentCommandSeq == lastCommandSeq else {
                return
            }
            _ = current.writeCommand(.shutdown)
            clearHandle(
                matchingGeneration: generation,
                closedCountOverride: closedHistoryCount,
                notifyExit: true
            )
        case .requestSetAutoCopyOnSelection(let enabled):
            onRequestSetAutoCopyOnSelection?(enabled)
        case .requestToggleLaunchAtLogin:
            onRequestToggleLaunchAtLogin?()
        case .requestRefreshHostSettings:
            onRequestRefreshHostSettings?()
        case .requestQuitHost:
            onRequestQuitHost?()
        }
    }

    internal var currentGenerationForTesting: UInt64? {
        activeHandle?.generation
    }

    internal func injectEventForTesting(_ event: SessionToHostEvent, generation: UInt64) {
        handleEvent(event, generation: generation)
    }

    private func clearHandle(
        matchingGeneration generation: UInt64,
        closedCountOverride: Int?,
        notifyExit: Bool
    ) {
        guard let current = activeHandle, current.generation == generation else {
            return
        }
        activeHandle = nil
        current.closeWritePipe()

        let closedCount = closedCountOverride
            ?? (closedPinsDirectoryURL.map { ClosedPinDirectoryHelper.countEntries(in: $0) } ?? 0)
        updateState(
            SessionStateSnapshot(
                isCapturing: false,
                activePinCount: 0,
                clickThroughPinCount: 0,
                closedHistoryCount: closedCount
            )
        )

        if notifyExit {
            onSessionExited?()
        }
    }

    private func updateState(_ nextState: SessionStateSnapshot) {
        guard state != nextState else { return }
        state = nextState
        onStateDidChange?(nextState)
    }

    /// Strips inherited test-runner environment variables so production helper child processes
    /// spawned from a test-tainted shell/IDE never receive XCTest or Swift Testing markers.
    internal nonisolated static func sanitizedChildEnvironment(
        _ baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        baseEnvironment.filter { key, _ in
            let lowered = key.lowercased()
            if lowered.hasPrefix("xctest") || lowered.hasPrefix("__xpc_xctest") {
                return false
            }
            if key.uppercased().hasPrefix("SWIFT_TESTING") {
                return false
            }
            return true
        }
    }
}
