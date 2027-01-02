import Darwin
import Foundation
import Testing
@testable import SessionIPC

// MARK: - Helpers

private func makePipe() throws -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    struct PipeError: Error {}
    guard Darwin.pipe(&fds) == 0 else {
        throw PipeError()
    }
    return (fds[0], fds[1])
}

private func findCompiledSessionExecutableURL() -> URL? {
    let fm = FileManager.default
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    var candidates: [URL] = [
        packageRoot.appendingPathComponent(".build/debug/SnapSealSession", isDirectory: false),
        packageRoot.appendingPathComponent(".build/release/SnapSealSession", isDirectory: false)
    ]

    if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
        candidates.append(execDir.appendingPathComponent("SnapSealSession", isDirectory: false))
    }

    return candidates
        .filter { fm.isExecutableFile(atPath: $0.path) }
        .max { lhs, rhs in
            let lDate = (try? fm.attributesOfItem(atPath: lhs.path)[.modificationDate] as? Date) ?? .distantPast
            let rDate = (try? fm.attributesOfItem(atPath: rhs.path)[.modificationDate] as? Date) ?? .distantPast
            return lDate < rDate
        }
}

@MainActor
private final class SessionTestObserver {
    private var receivedPongs: Set<UInt64> = []
    private var pongWaiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var exitCount: Int = 0
    private var exitWaiters: [(targetCount: Int, continuation: CheckedContinuation<Bool, Never>)] = []

    func bind(to controller: SessionHostController) {
        controller.onPongReceived = { [weak self] id in
            self?.recordPong(id)
        }
        controller.onSessionExited = { [weak self] in
            self?.recordExit()
        }
    }

    var currentExitCount: Int {
        exitCount
    }

    private func recordPong(_ id: UInt64) {
        receivedPongs.insert(id)
        if let waiter = pongWaiters.removeValue(forKey: id) {
            waiter.resume(returning: true)
        }
    }

    private func recordExit() {
        exitCount += 1
        let remaining = exitWaiters.filter { $0.targetCount > exitCount }
        let ready = exitWaiters.filter { $0.targetCount <= exitCount }
        exitWaiters = remaining
        for entry in ready {
            entry.continuation.resume(returning: true)
        }
    }

    func waitForPong(_ id: UInt64, timeoutSeconds: TimeInterval = 5.0) async -> Bool {
        if receivedPongs.contains(id) {
            return true
        }
        return await withCheckedContinuation { continuation in
            if receivedPongs.contains(id) {
                continuation.resume(returning: true)
                return
            }
            pongWaiters[id] = continuation
            let nanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: nanos)
                if let pending = self?.pongWaiters.removeValue(forKey: id) {
                    pending.resume(returning: false)
                }
            }
        }
    }

    func waitForExitCount(atLeast target: Int, timeoutSeconds: TimeInterval = 5.0) async -> Bool {
        if exitCount >= target {
            return true
        }
        return await withCheckedContinuation { continuation in
            if exitCount >= target {
                continuation.resume(returning: true)
                return
            }
            exitWaiters.append((targetCount: target, continuation: continuation))
            let nanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: nanos)
                guard let self else { return }
                if let idx = self.exitWaiters.firstIndex(where: { $0.targetCount == target }) {
                    let removed = self.exitWaiters.remove(at: idx)
                    removed.continuation.resume(returning: false)
                }
            }
        }
    }
}

// MARK: - Codec Tests

@Test func sessionIPCCodecRoundTripsAllCommandsAndEventsOverPOSIXPipe() throws {
    let (cmdRead, cmdWrite) = try makePipe()
    let (evtRead, evtWrite) = try makePipe()
    defer {
        Darwin.close(cmdRead)
        Darwin.close(cmdWrite)
        Darwin.close(evtRead)
        Darwin.close(evtWrite)
    }

    let sampleSettings = HostSettingsState(
        autoCopyOnSelection: false,
        launchAtLogin: .requiresApproval
    )
    let commands: [HostToSessionCommand] = [
        .hotKeyCapture(autoCopyOnSelection: true, previousAppPID: 1234),
        .hotKeyCapture(autoCopyOnSelection: false, previousAppPID: nil),
        .hotKeyPin(previousAppPID: 5678),
        .hotKeyPin(previousAppPID: nil),
        .pinClipboard,
        .reopenLastClosedPin,
        .restoreAllClickThrough,
        .setAutoCopyOnSelection(true),
        .setAutoCopyOnSelection(false),
        .openSettings(sampleSettings),
        .updateHostSettings(HostSettingsState(autoCopyOnSelection: true, launchAtLogin: .enabled)),
        .openPermissionGuide,
        .ping(id: 42),
        .shutdown
    ]

    for (idx, command) in commands.enumerated() {
        let envelope = HostToSessionEnvelope(seq: UInt64(idx + 1), command: command)
        try SessionIPCCodec.writeFrame(envelope, to: cmdWrite)
        let decoded = try SessionIPCCodec.readFrame(HostToSessionEnvelope.self, from: cmdRead)
        #expect(decoded == envelope)
    }

    let richSnapshot = SessionStateSnapshot(
        isCapturing: true,
        activePinCount: 2,
        clickThroughPinCount: 1,
        closedHistoryCount: 4
    )
    let events: [SessionToHostEvent] = [
        .ready(pid: 9001, state: richSnapshot),
        .stateChanged(.empty),
        .pong(id: 987_654_321),
        .requestIdleExit(lastCommandSeq: 12, closedHistoryCount: 7),
        .requestSetAutoCopyOnSelection(false),
        .requestToggleLaunchAtLogin,
        .requestRefreshHostSettings,
        .requestQuitHost
    ]

    for event in events {
        try SessionIPCCodec.writeFrame(event, to: evtWrite)
        let decoded = try SessionIPCCodec.readFrame(SessionToHostEvent.self, from: evtRead)
        #expect(decoded == event)
    }

    // Verify partial writes are reassembled cleanly by readFrame.
    let (partialRead, partialWrite) = try makePipe()
    defer {
        Darwin.close(partialRead)
    }

    let expectedCommand = HostToSessionCommand.hotKeyCapture(
        autoCopyOnSelection: true,
        previousAppPID: 4321
    )
    let jsonData = try JSONEncoder().encode(expectedCommand)
    var packet = Data()
    var lengthBE = UInt32(jsonData.count).bigEndian
    withUnsafeBytes(of: &lengthBE) { packet.append(contentsOf: $0) }
    packet.append(jsonData)

    let frozenPacket = packet
    let writerGroup = DispatchGroup()
    writerGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        defer {
            Darwin.close(partialWrite)
            writerGroup.leave()
        }
        // Drip-feed 3 bytes at a time to force multiple short POSIX reads.
        var offset = 0
        while offset < frozenPacket.count {
            let end = min(frozenPacket.count, offset + 3)
            let slice = frozenPacket.subdata(in: offset..<end)
            try? SessionIPCCodec.writeAll(fd: partialWrite, data: slice)
            offset = end
            usleep(1_000)
        }
    }

    let reassembled = try SessionIPCCodec.readFrame(HostToSessionCommand.self, from: partialRead)
    #expect(reassembled == expectedCommand)

    // After writer closes partialWrite, the next read MUST throw .endOfFile.
    writerGroup.wait()
    do {
        _ = try SessionIPCCodec.readFrame(HostToSessionCommand.self, from: partialRead)
        Issue.record("Expected SessionIPCError.endOfFile after writer closed pipe")
    } catch let error as SessionIPCError {
        #expect(error == .endOfFile)
    }

    // Zero-length frame MUST throw .invalidFrameLength(0).
    let (badRead, badWrite) = try makePipe()
    defer {
        Darwin.close(badRead)
        Darwin.close(badWrite)
    }
    try SessionIPCCodec.writeAll(fd: badWrite, data: Data([0, 0, 0, 0]))
    do {
        _ = try SessionIPCCodec.readFrame(HostToSessionCommand.self, from: badRead)
        Issue.record("Expected SessionIPCError.invalidFrameLength(0)")
    } catch let error as SessionIPCError {
        #expect(error == .invalidFrameLength(0))
    }
}

// MARK: - ClosedPinDirectoryHelper Tests

@Test func closedPinDirectoryHelperCountsOnlyValidPairsAndCleansUp() throws {
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent(
        "snapseal-session-ipc-test-\(UUID().uuidString)",
        isDirectory: true
    )
    defer {
        ClosedPinDirectoryHelper.removeDirectory(tempDir)
    }

    // Non-existent directory -> 0
    #expect(ClosedPinDirectoryHelper.countEntries(in: tempDir) == 0)

    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    #expect(ClosedPinDirectoryHelper.countEntries(in: tempDir) == 0)

    let id1 = UUID().uuidString
    let id2 = UUID().uuidString
    let id3 = UUID().uuidString
    let id4 = UUID().uuidString
    let id5 = UUID().uuidString

    // 2 valid paired stems
    try Data([1, 2, 3]).write(to: tempDir.appendingPathComponent("00000000000000000001-\(id1).png"))
    try Data("{}".utf8).write(to: tempDir.appendingPathComponent("00000000000000000001-\(id1).json"))
    try Data([4, 5, 6]).write(to: tempDir.appendingPathComponent("00000000000000000002-\(id2).png"))
    try Data("{}".utf8).write(to: tempDir.appendingPathComponent("00000000000000000002-\(id2).json"))

    // Orphan .png only -> ignored
    try Data([7, 8]).write(to: tempDir.appendingPathComponent("00000000000000000003-\(id3).png"))
    // Orphan .json only -> ignored
    try Data("{}".utf8).write(to: tempDir.appendingPathComponent("00000000000000000004-\(id4).json"))
    // Non-sequence stem with both extensions -> ignored
    try Data([9]).write(to: tempDir.appendingPathComponent("notasequence-\(id5).png"))
    try Data("{}".utf8).write(to: tempDir.appendingPathComponent("notasequence-\(id5).json"))
    // Unrelated extension -> ignored
    try Data("hi".utf8).write(to: tempDir.appendingPathComponent("00000000000000000005-\(id5).txt"))

    #expect(ClosedPinDirectoryHelper.countEntries(in: tempDir) == 2)

    ClosedPinDirectoryHelper.removeDirectory(tempDir)
    #expect(!fm.fileExists(atPath: tempDir.path))
    #expect(ClosedPinDirectoryHelper.countEntries(in: tempDir) == 0)
}

// MARK: - Live SessionHostController End-to-End Lifecycle Test

@Test @MainActor func sessionHostControllerColdStartWarmPingIdleReapAndCrashRecovery() async throws {
    let sessionURL = try #require(
        findCompiledSessionExecutableURL(),
        "Expected compiled SnapSealSession executable under .build/"
    )

    let closedPinsDir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "snapseal-session-host-test-\(UUID().uuidString)",
        isDirectory: true
    )
    defer {
        ClosedPinDirectoryHelper.removeDirectory(closedPinsDir)
    }

    let controller = SessionHostController(
        executableURLProvider: { sessionURL },
        closedPinsDirectoryURL: closedPinsDir,
        idleTimeoutSeconds: 0.25,
        autoCopyProvider: { true }
    )
    defer {
        controller.shutdownSynchronously(timeoutSeconds: 2.0)
    }

    let observer = SessionTestObserver()
    observer.bind(to: controller)

    // 1. Cold initial state; sendIfRunning must NOT spawn a Session.
    #expect(controller.isSessionRunning == false)
    #expect(controller.currentSessionPID == nil)
    #expect(controller.canReopenClosedPin == false)
    controller.sendIfRunning(.setAutoCopyOnSelection(false))
    #expect(controller.isSessionRunning == false)

    // 2. Cold start via .ping(id: 1) -> spawns Session and returns .pong(id: 1).
    controller.send(.ping(id: 1))
    let gotPong1 = await observer.waitForPong(1, timeoutSeconds: 5.0)
    #expect(gotPong1 == true)
    #expect(controller.isSessionRunning == true)
    let pid1 = try #require(controller.currentSessionPID)
    #expect(pid1 > 0)

    // 3. Warm IPC via .ping(id: 2) -> < 20 ms round-trip on the SAME PID.
    let warmStart = ContinuousClock.now
    controller.send(.ping(id: 2))
    let gotPong2 = await observer.waitForPong(2, timeoutSeconds: 5.0)
    let warmElapsed = ContinuousClock.now - warmStart
    #expect(gotPong2 == true)
    #expect(warmElapsed < .milliseconds(20), "Expected warm ping < 20ms, got \(warmElapsed)")
    #expect(controller.currentSessionPID == pid1)

    // 4. Crash recovery: SIGKILL session -> Host detects death & self-heals -> next ping spawns NEW PID.
    let exitsBeforeCrash = observer.currentExitCount
    #expect(Darwin.kill(pid1, SIGKILL) == 0)
    let detectedCrash = await observer.waitForExitCount(atLeast: exitsBeforeCrash + 1, timeoutSeconds: 3.0)
    #expect(detectedCrash == true)
    #expect(controller.isSessionRunning == false)
    #expect(controller.currentSessionPID == nil)

    controller.send(.ping(id: 3))
    let gotPong3 = await observer.waitForPong(3, timeoutSeconds: 5.0)
    #expect(gotPong3 == true)
    #expect(controller.isSessionRunning == true)
    let pid2 = try #require(controller.currentSessionPID)
    #expect(pid2 != pid1)

    // 5. Idle auto-reap: stop sending commands and wait -> Session exits cleanly with zero orphan process!
    let exitsBeforeIdle = observer.currentExitCount
    let detectedIdleExit = await observer.waitForExitCount(atLeast: exitsBeforeIdle + 1, timeoutSeconds: 3.0)
    #expect(detectedIdleExit == true)
    #expect(controller.isSessionRunning == false)
    #expect(controller.currentSessionPID == nil)

    // Poll briefly (up to 500 ms) for kernel process reaping after approved idle shutdown.
    var processReaped = false
    for _ in 0..<50 {
        if Darwin.kill(pid2, 0) != 0 && errno == ESRCH {
            processReaped = true
            break
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(processReaped == true, "Expected idle-reaped SnapSealSession (pid \(pid2)) to have exited with zero orphan")
}

@Test @MainActor func twoPhaseIdleHandshakeRejectsStaleRequestAndNeverDropsBoundaryCommands() async throws {
    let sessionURL = try #require(
        findCompiledSessionExecutableURL(),
        "Expected compiled SnapSealSession executable under .build/"
    )

    let closedPinsDir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "snapseal-session-idle-race-\(UUID().uuidString)",
        isDirectory: true
    )
    defer {
        ClosedPinDirectoryHelper.removeDirectory(closedPinsDir)
    }

    let controller = SessionHostController(
        executableURLProvider: { sessionURL },
        closedPinsDirectoryURL: closedPinsDir,
        idleTimeoutSeconds: 0.12,
        autoCopyProvider: { true }
    )
    defer {
        controller.shutdownSynchronously(timeoutSeconds: 2.0)
    }

    let observer = SessionTestObserver()
    observer.bind(to: controller)

    // 1. Cold start with ping(1) -> seq == 1.
    controller.send(.ping(id: 1))
    #expect(await observer.waitForPong(1, timeoutSeconds: 5.0) == true)
    let pid1 = try #require(controller.currentSessionPID)
    let gen1 = try #require(controller.currentGenerationForTesting)

    // 2. Inject a stale `.requestIdleExit(lastCommandSeq: 0, ...)` while lastSentCommandSeq == 1:
    //    Host MUST ignore it and keep the live Session running on the same PID!
    let exitsBeforeStale = observer.currentExitCount
    controller.injectEventForTesting(
        .requestIdleExit(lastCommandSeq: 0, closedHistoryCount: 0),
        generation: gen1
    )
    #expect(controller.isSessionRunning == true)
    #expect(controller.currentSessionPID == pid1)
    #expect(observer.currentExitCount == exitsBeforeStale)

    // 3. Fire commands right across the 0.12s idle boundary: 100% of pongs MUST arrive with zero drops!
    for seqID in UInt64(10)...UInt64(15) {
        try? await Task.sleep(nanoseconds: 110_000_000) // right at the 0.12s idle boundary
        controller.send(.ping(id: seqID))
        let gotPong = await observer.waitForPong(seqID, timeoutSeconds: 3.0)
        #expect(gotPong == true, "Command ping(\(seqID)) across idle boundary must never be dropped")
    }

    // 4. Stop sending commands -> two-phase handshake approves idle exit and reaps cleanly.
    let finalPID = try #require(controller.currentSessionPID)
    let exitsBeforeFinal = observer.currentExitCount
    #expect(await observer.waitForExitCount(atLeast: exitsBeforeFinal + 1, timeoutSeconds: 3.0) == true)
    #expect(controller.isSessionRunning == false)

    var reaped = false
    for _ in 0..<50 {
        if Darwin.kill(finalPID, 0) != 0 && errno == ESRCH {
            reaped = true
            break
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(reaped == true, "Expected final SnapSealSession (pid \(finalPID)) to exit cleanly")
}

@Test @MainActor func hostControllerDispatchesSettingsAndQuitEventsFromActiveGenerationOnly() async throws {
    let sessionURL = try #require(
        findCompiledSessionExecutableURL(),
        "Expected compiled SnapSealSession executable under .build/"
    )
    let closedPinsDir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "snapseal-session-host-events-\(UUID().uuidString)",
        isDirectory: true
    )
    defer {
        ClosedPinDirectoryHelper.removeDirectory(closedPinsDir)
    }

    let controller = SessionHostController(
        executableURLProvider: { sessionURL },
        closedPinsDirectoryURL: closedPinsDir,
        idleTimeoutSeconds: 5.0,
        autoCopyProvider: { true }
    )
    defer {
        controller.shutdownSynchronously(timeoutSeconds: 2.0)
    }

    let observer = SessionTestObserver()
    observer.bind(to: controller)

    var autoCopyValues: [Bool] = []
    var toggleLoginCount = 0
    var refreshCount = 0
    var quitCount = 0

    controller.onRequestSetAutoCopyOnSelection = { autoCopyValues.append($0) }
    controller.onRequestToggleLaunchAtLogin = { toggleLoginCount += 1 }
    controller.onRequestRefreshHostSettings = { refreshCount += 1 }
    controller.onRequestQuitHost = { quitCount += 1 }

    controller.send(.ping(id: 1))
    #expect(await observer.waitForPong(1, timeoutSeconds: 5.0) == true)
    let gen = try #require(controller.currentGenerationForTesting)

    // Stale generation events MUST be ignored.
    controller.injectEventForTesting(.requestQuitHost, generation: gen + 99)
    #expect(quitCount == 0)

    // Active generation events MUST dispatch cleanly.
    controller.injectEventForTesting(.requestSetAutoCopyOnSelection(false), generation: gen)
    controller.injectEventForTesting(.requestToggleLaunchAtLogin, generation: gen)
    controller.injectEventForTesting(.requestRefreshHostSettings, generation: gen)
    controller.injectEventForTesting(.requestQuitHost, generation: gen)

    #expect(autoCopyValues == [false])
    #expect(toggleLoginCount == 1)
    #expect(refreshCount == 1)
    #expect(quitCount == 1)
}

@Test func closedPinDirectoryHelperCleansUpStaleDeadPIDDirectoriesOnly() throws {
    let fm = FileManager.default
    let baseDir = fm.temporaryDirectory.appendingPathComponent(
        "snapseal-stale-cleanup-test-\(UUID().uuidString)",
        isDirectory: true
    )
    try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: baseDir) }

    // Locate a PID guaranteed not to exist on this machine.
    var deadPID: pid_t = 999_991
    while Darwin.kill(deadPID, 0) == 0 || errno != ESRCH {
        deadPID -= 1
    }
    let livePID = getpid()

    let deadDir = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(deadPID)",
        isDirectory: true
    )
    let deadSidecar = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(deadPID)\(ClosedPinDirectoryHelper.pendingDeletesSuffix)",
        isDirectory: false
    )
    let deadLock = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(deadPID)\(ClosedPinDirectoryHelper.pendingDeletesLockSuffix)",
        isDirectory: false
    )
    let liveDir = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(livePID)",
        isDirectory: true
    )
    let liveSidecar = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(livePID)\(ClosedPinDirectoryHelper.pendingDeletesSuffix)",
        isDirectory: false
    )
    let liveLock = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(livePID)\(ClosedPinDirectoryHelper.pendingDeletesLockSuffix)",
        isDirectory: false
    )
    let unrelatedDir = baseDir.appendingPathComponent("unrelated-temp-dir", isDirectory: true)

    try fm.createDirectory(at: deadDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: liveDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: deadDir.appendingPathComponent("00000000000000000001-a.png"))
    try Data("[]".utf8).write(to: deadSidecar)
    try Data().write(to: deadLock)
    try Data("[]".utf8).write(to: liveSidecar)
    try Data().write(to: liveLock)

    // 1. When preserving livePID (opt-in disk mode), dead PID dir + sidecars are removed while livePID + unrelated stay.
    let removedWithPreserve = ClosedPinDirectoryHelper.cleanupStaleDirectories(
        in: baseDir,
        preservingHostPID: livePID
    )
    #expect(removedWithPreserve == 1)
    #expect(!fm.fileExists(atPath: deadDir.path))
    #expect(!fm.fileExists(atPath: deadSidecar.path))
    #expect(!fm.fileExists(atPath: deadLock.path))
    #expect(fm.fileExists(atPath: liveDir.path))
    #expect(fm.fileExists(atPath: liveSidecar.path))
    #expect(fm.fileExists(atPath: liveLock.path))
    #expect(fm.fileExists(atPath: unrelatedDir.path))

    // 2. When preservingHostPID == nil (default zero-disk mode), current PID dir + sidecars are also cleaned while unrelated stays.
    let removedWithoutPreserve = ClosedPinDirectoryHelper.cleanupStaleDirectories(
        in: baseDir,
        preservingHostPID: nil
    )
    #expect(removedWithoutPreserve == 1)
    #expect(!fm.fileExists(atPath: liveDir.path))
    #expect(!fm.fileExists(atPath: liveSidecar.path))
    #expect(!fm.fileExists(atPath: liveLock.path))
    #expect(fm.fileExists(atPath: unrelatedDir.path))
}

@Test func closedPinDirectoryHelperSkipsActiveFlockHeldArchiveWithoutChangingLockInode() throws {
    let fm = FileManager.default
    let baseDir = fm.temporaryDirectory.appendingPathComponent(
        "snapseal-active-flock-cleanup-\(UUID().uuidString)",
        isDirectory: true
    )
    try fm.createDirectory(at: baseDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: baseDir) }

    var deadPID: pid_t = 999_881
    while Darwin.kill(deadPID, 0) == 0 || errno != ESRCH {
        deadPID -= 1
    }

    let deadDir = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(deadPID)",
        isDirectory: true
    )
    let deadManifest = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(deadPID)\(ClosedPinDirectoryHelper.pendingDeletesSuffix)",
        isDirectory: false
    )
    let deadLock = baseDir.appendingPathComponent(
        "\(ClosedPinDirectoryHelper.directoryPrefix)\(deadPID)\(ClosedPinDirectoryHelper.pendingDeletesLockSuffix)",
        isDirectory: false
    )

    try fm.createDirectory(at: deadDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let payloadFile = deadDir.appendingPathComponent("00000000000000000001-active.png")
    try Data("active-session-drain".utf8).write(to: payloadFile)
    try Data("[]".utf8).write(to: deadManifest)

    // Hold an independent exclusive `flock` on the lock file (simulating a draining Session after Host exit).
    let lockFD: Int32 = deadLock.withUnsafeFileSystemRepresentation { path in
        guard let path else { return -1 }
        return open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    }
    #expect(lockFD >= 0)
    #expect(flock(lockFD, LOCK_EX) == 0)

    var beforeStat = stat()
    #expect(fstat(lockFD, &beforeStat) == 0)

    // Both `cleanupStaleDirectories` and `removeDirectory` MUST skip the locked group completely.
    let removedWhileLocked = ClosedPinDirectoryHelper.cleanupStaleDirectories(in: baseDir)
    #expect(removedWhileLocked == 0)
    ClosedPinDirectoryHelper.removeDirectory(deadDir)

    #expect(fm.fileExists(atPath: deadDir.path))
    #expect(fm.fileExists(atPath: payloadFile.path))
    #expect(fm.fileExists(atPath: deadManifest.path))
    #expect(fm.fileExists(atPath: deadLock.path))

    var afterPathStat = stat()
    let lstatOK: Bool = deadLock.withUnsafeFileSystemRepresentation { path in
        guard let path else { return false }
        return lstat(path, &afterPathStat) == 0
    }
    #expect(lstatOK == true)
    #expect(afterPathStat.st_dev == beforeStat.st_dev)
    #expect(afterPathStat.st_ino == beforeStat.st_ino)

    // Release the exclusive lock -> subsequent stale cleanup removes dir, manifest, and lock cleanly.
    #expect(flock(lockFD, LOCK_UN) == 0)
    close(lockFD)

    let removedAfterUnlock = ClosedPinDirectoryHelper.cleanupStaleDirectories(in: baseDir)
    #expect(removedAfterUnlock == 1)
    #expect(!fm.fileExists(atPath: deadDir.path))
    #expect(!fm.fileExists(atPath: deadManifest.path))
    #expect(!fm.fileExists(atPath: deadLock.path))
}

@Test func sessionHostControllerSanitizedChildEnvironmentStripsTestHarnessVars() {
    let tainted: [String: String] = [
        "PATH": "/usr/bin:/bin",
        "HOME": "/Users/example",
        "XCTestConfigurationFilePath": "/tmp/fake.xctestconfiguration",
        "XCTestBundlePath": "/tmp/fake.xctest",
        "XCTestSessionIdentifier": "session-123",
        "__XPC_XCTestBundlePath": "/tmp/fake.xctest",
        "SWIFT_TESTING_ENABLED": "1",
        "SWIFT_TESTING_XCTEST_COMPATIBILITY_MODE": "1"
    ]

    let sanitized = SessionHostController.sanitizedChildEnvironment(tainted)
    #expect(sanitized["PATH"] == "/usr/bin:/bin")
    #expect(sanitized["HOME"] == "/Users/example")
    #expect(sanitized["XCTestConfigurationFilePath"] == nil)
    #expect(sanitized["XCTestBundlePath"] == nil)
    #expect(sanitized["XCTestSessionIdentifier"] == nil)
    #expect(sanitized["__XPC_XCTestBundlePath"] == nil)
    #expect(sanitized["SWIFT_TESTING_ENABLED"] == nil)
    #expect(sanitized["SWIFT_TESTING_XCTEST_COMPATIBILITY_MODE"] == nil)
}

@Test @MainActor func defaultSessionHostControllerRunsZeroDiskAndCreatesNoClosedPinTempDirectory() async throws {
    let sessionURL = try #require(
        findCompiledSessionExecutableURL(),
        "Expected compiled SnapSealSession executable under .build/"
    )

    let tempRoot = FileManager.default.temporaryDirectory
    func closedPinDirs() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        return Set(names.filter { $0.hasPrefix(ClosedPinDirectoryHelper.directoryPrefix) })
    }

    let beforeDirs = closedPinDirs()

    // Default `closedPinsDirectoryURL` is nil -> zero disk archive directory passed or created.
    let controller = SessionHostController(
        executableURLProvider: { sessionURL },
        idleTimeoutSeconds: 0.45,
        autoCopyProvider: { true }
    )
    defer {
        controller.shutdownSynchronously(timeoutSeconds: 2.0)
    }

    #expect(controller.closedPinsDirectoryURL == nil)
    #expect(controller.canReopenClosedPin == false)

    let observer = SessionTestObserver()
    observer.bind(to: controller)

    controller.send(.ping(id: 77))
    #expect(await observer.waitForPong(77, timeoutSeconds: 5.0) == true)

    let exitsBeforeIdle = observer.currentExitCount
    #expect(await observer.waitForExitCount(atLeast: exitsBeforeIdle + 1, timeoutSeconds: 3.0) == true)
    #expect(controller.isSessionRunning == false)
    #expect(controller.canReopenClosedPin == false)
    #expect(closedPinDirs().subtracting(beforeDirs).isEmpty)
}
