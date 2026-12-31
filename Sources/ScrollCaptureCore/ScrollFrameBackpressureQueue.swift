import Foundation
import os

/// Strictly bounded backpressure mailbox holding at most **1 frame in flight + 1 pending frame**.
///
/// Guarantees:
/// - Total retained frames never exceed 2 regardless of producer/consumer speed mismatch.
/// - Overload drops the older pending frame explicitly and reports `.droppedOlder(totalDropped:)`.
/// - `cancel()` is preemptive and irreversible: pending frames are discarded immediately and
///   never executed once cancelled.
public final class ScrollFrameBackpressureQueue<Element: Sendable>: @unchecked Sendable {
    public enum EnqueueResult: Sendable, Equatable {
        case accepted
        case queuedPending
        case droppedOlder(totalDropped: Int)
        case closed
    }

    private struct State {
        var isProcessing: Bool = false
        var isAccepting: Bool = true
        var isCancelled: Bool = false
        var pending: Element?
        var droppedCount: Int = 0
        var drainWaiters: [@Sendable () -> Void] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let workerQueue: DispatchQueue
    private let consumer: @Sendable (Element) -> Void

    public init(
        workerQueue: DispatchQueue,
        consumer: @escaping @Sendable (Element) -> Void
    ) {
        self.workerQueue = workerQueue
        self.consumer = consumer
    }

    public var isCancelled: Bool {
        lock.withLock { $0.isCancelled }
    }

    public var droppedFrameCount: Int {
        lock.withLock { $0.droppedCount }
    }

    @discardableResult
    public func enqueue(_ element: Element) -> EnqueueResult {
        let (result, firstElement): (EnqueueResult, Element?) = lock.withLock { state in
            guard state.isAccepting && !state.isCancelled else {
                return (.closed, nil)
            }
            if !state.isProcessing {
                state.isProcessing = true
                return (.accepted, element)
            }
            if state.pending == nil {
                state.pending = element
                return (.queuedPending, nil)
            }
            // Replace stale pending slot so memory stays strictly bounded at <= 2 frames.
            state.pending = element
            state.droppedCount += 1
            return (.droppedOlder(totalDropped: state.droppedCount), nil)
        }

        if let firstElement {
            workerQueue.async { [self] in
                self.drainLoop(startingWith: firstElement)
            }
        }
        return result
    }

    /// Preemptively and irreversibly cancels the queue, discarding any pending frame immediately
    /// without waiting behind an in-flight consumer.
    public func cancel() {
        let waiters: [@Sendable () -> Void] = lock.withLock { state in
            state.isCancelled = true
            state.isAccepting = false
            state.pending = nil
            if !state.isProcessing {
                let pendingWaiters = state.drainWaiters
                state.drainWaiters.removeAll()
                return pendingWaiters
            }
            return []
        }
        for waiter in waiters {
            waiter()
        }
    }

    /// Stops accepting new frames, drops any unstarted pending frame, and invokes `completion`
    /// on `workerQueue` immediately after any single currently-executing frame completes.
    public func finishAndDrain(completion: @escaping @Sendable () -> Void) {
        let runImmediately: Bool = lock.withLock { state in
            state.isAccepting = false
            state.pending = nil
            if !state.isProcessing {
                return true
            }
            state.drainWaiters.append(completion)
            return false
        }
        if runImmediately {
            workerQueue.async {
                completion()
            }
        }
    }

    private func drainLoop(startingWith initial: Element) {
        var current: Element? = initial
        while let element = current {
            let cancelledBeforeStep = lock.withLock { $0.isCancelled }
            if cancelledBeforeStep {
                break
            }
            consumer(element)

            current = lock.withLock { state -> Element? in
                guard !state.isCancelled else {
                    state.pending = nil
                    return nil
                }
                let next = state.pending
                state.pending = nil
                return next
            }
        }

        let waiters: [@Sendable () -> Void] = lock.withLock { state in
            state.isProcessing = false
            state.pending = nil
            let pendingWaiters = state.drainWaiters
            state.drainWaiters.removeAll()
            return pendingWaiters
        }
        for waiter in waiters {
            waiter()
        }
    }
}
