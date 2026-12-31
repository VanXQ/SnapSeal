import Foundation

/// Immutable-snapshot Undo/Redo stack for `CanvasDocument`.
public struct CanvasUndoStack: Sendable, Equatable {
    public private(set) var current: CanvasDocument
    private var undoHistory: [CanvasDocument] = []
    private var redoHistory: [CanvasDocument] = []

    public var canUndo: Bool { !undoHistory.isEmpty }
    public var canRedo: Bool { !redoHistory.isEmpty }
    public var undoCount: Int { undoHistory.count }
    public var redoCount: Int { redoHistory.count }

    public init(initial: CanvasDocument) {
        self.current = initial
    }

    public mutating func commit(_ next: CanvasDocument) {
        guard next != current else { return }
        undoHistory.append(current)
        current = next
        redoHistory.removeAll()
    }

    @discardableResult
    public mutating func undo() -> CanvasDocument? {
        guard let previous = undoHistory.popLast() else { return nil }
        redoHistory.append(current)
        current = previous
        return current
    }

    @discardableResult
    public mutating func redo() -> CanvasDocument? {
        guard let next = redoHistory.popLast() else { return nil }
        undoHistory.append(current)
        current = next
        return current
    }

    /// Replaces `current` without modifying undo or redo history (e.g., ephemeral `selectedItemID` changes).
    public mutating func replaceCurrentWithoutHistory(_ document: CanvasDocument) {
        current = document
    }

    /// Synchronizes background-scanned redaction candidates (and optional scan state) across
    /// `current` and all undo/redo snapshots without altering undo/redo availability.
    public mutating func updateRedactionCandidates(
        _ candidates: [RedactionCandidate],
        scanState: RedactionScanState? = nil
    ) {
        current.redactionCandidates = candidates
        if let scanState {
            current.redactionScanState = scanState
        }
        for idx in undoHistory.indices {
            undoHistory[idx].redactionCandidates = candidates
            if let scanState {
                undoHistory[idx].redactionScanState = scanState
            }
        }
        for idx in redoHistory.indices {
            redoHistory[idx].redactionCandidates = candidates
            if let scanState {
                redoHistory[idx].redactionScanState = scanState
            }
        }
    }

    /// Synchronizes the redaction scan state across `current` and all undo/redo snapshots
    /// without pushing a new undo entry.
    public mutating func updateRedactionScanState(_ scanState: RedactionScanState) {
        current.redactionScanState = scanState
        for idx in undoHistory.indices {
            undoHistory[idx].redactionScanState = scanState
        }
        for idx in redoHistory.indices {
            redoHistory[idx].redactionScanState = scanState
        }
    }
}
