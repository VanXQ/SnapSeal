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

    /// Synchronizes background-scanned redaction candidates across `current` and all undo/redo snapshots
    /// without altering undo/redo availability or pushing a new history entry.
    public mutating func updateRedactionCandidates(_ candidates: [RedactionCandidate]) {
        current.redactionCandidates = candidates
        for idx in undoHistory.indices {
            undoHistory[idx].redactionCandidates = candidates
        }
        for idx in redoHistory.indices {
            redoHistory[idx].redactionCandidates = candidates
        }
    }
}
