import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

@Test func undoStackCommitUndoRedoLifecycle() {
    let base = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    var stack = CanvasUndoStack(initial: base)

    #expect(!stack.canUndo)
    #expect(!stack.canRedo)
    #expect(stack.undoCount == 0)
    #expect(stack.redoCount == 0)
    #expect(stack.undo() == nil)
    #expect(stack.redo() == nil)

    var doc1 = base
    let item1 = AnnotationItem(payload: .rectangle(rect: CGRect(x: 10, y: 10, width: 100, height: 50), cornerRadius: 4))
    doc1.items.append(item1)
    stack.commit(doc1)

    var doc2 = doc1
    let item2 = AnnotationItem(payload: .ellipse(rect: CGRect(x: 200, y: 100, width: 80, height: 80)))
    doc2.items.append(item2)
    stack.commit(doc2)

    #expect(stack.current == doc2)
    #expect(stack.canUndo)
    #expect(!stack.canRedo)
    #expect(stack.undoCount == 2)
    #expect(stack.redoCount == 0)

    // Undo to doc1
    let afterUndo1 = stack.undo()
    #expect(afterUndo1 == doc1)
    #expect(stack.current == doc1)
    #expect(stack.undoCount == 1)
    #expect(stack.redoCount == 1)

    // Undo to base
    let afterUndo2 = stack.undo()
    #expect(afterUndo2 == base)
    #expect(stack.current == base)
    #expect(!stack.canUndo)
    #expect(stack.canRedo)
    #expect(stack.undoCount == 0)
    #expect(stack.redoCount == 2)

    // Undo past empty returns nil
    #expect(stack.undo() == nil)
    #expect(stack.current == base)

    // Redo back to doc1, then doc2
    #expect(stack.redo() == doc1)
    #expect(stack.current == doc1)
    #expect(stack.redo() == doc2)
    #expect(stack.current == doc2)
    #expect(!stack.canRedo)
    #expect(stack.redo() == nil)
}

@Test func undoStackBranchingClearsRedoAndSuppressesDuplicates() {
    let base = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    var stack = CanvasUndoStack(initial: base)

    // Duplicate commit of initial state is ignored
    stack.commit(base)
    #expect(stack.undoCount == 0)

    var docA = base
    docA.items.append(AnnotationItem(payload: .rectangle(rect: CGRect(x: 10, y: 10, width: 50, height: 50), cornerRadius: 0)))
    stack.commit(docA)

    var docB = docA
    docB.items.append(AnnotationItem(payload: .ellipse(rect: CGRect(x: 80, y: 80, width: 60, height: 60))))
    stack.commit(docB)

    // Undo once so redo stack has docB
    #expect(stack.undo() == docA)
    #expect(stack.redoCount == 1)

    // Duplicate commit of current (docA) does not push history or wipe redo
    stack.commit(docA)
    #expect(stack.undoCount == 1)
    #expect(stack.redoCount == 1)

    // New substantive branch clears redo
    var docC = docA
    docC.items.append(AnnotationItem(payload: .spotlight(rect: CGRect(x: 100, y: 100, width: 200, height: 120), dimOpacity: 0.5)))
    stack.commit(docC)

    #expect(stack.current == docC)
    #expect(!stack.canRedo)
    #expect(stack.redoCount == 0)
    #expect(stack.undoCount == 2)
    #expect(stack.undo() == docA)
    #expect(stack.redo() == docC)
}

@Test func replaceCurrentWithoutHistoryPreservesUndoAndRedoStacks() {
    let base = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    var stack = CanvasUndoStack(initial: base)

    let item = AnnotationItem(payload: .rectangle(rect: CGRect(x: 20, y: 20, width: 100, height: 80), cornerRadius: 4))
    var doc1 = base
    doc1.items = [item]
    stack.commit(doc1)

    var doc2 = doc1
    doc2.items.append(AnnotationItem(payload: .ellipse(rect: CGRect(x: 200, y: 200, width: 60, height: 60))))
    stack.commit(doc2)

    // Undo to doc1 -> undoCount = 1, redoCount = 1
    _ = stack.undo()
    #expect(stack.undoCount == 1)
    #expect(stack.redoCount == 1)
    #expect(stack.current.selectedItemID == nil)

    // Ephemeral selection change does not touch undo/redo stacks
    var selectedDoc = stack.current
    selectedDoc.selectedItemID = item.id
    stack.replaceCurrentWithoutHistory(selectedDoc)

    #expect(stack.current.selectedItemID == item.id)
    #expect(stack.undoCount == 1)
    #expect(stack.redoCount == 1)
    #expect(stack.canUndo)
    #expect(stack.canRedo)

    // Deselecting also preserves stacks
    var deselectedDoc = stack.current
    deselectedDoc.selectedItemID = nil
    stack.replaceCurrentWithoutHistory(deselectedDoc)
    #expect(stack.current.selectedItemID == nil)
    #expect(stack.undoCount == 1)
    #expect(stack.redoCount == 1)

    // Redo still restores doc2
    #expect(stack.redo() == doc2)
}

@Test func stepBadgeNumberingRestoresAccuratelyAcrossUndoAndRedo() {
    let initial = CanvasDocument(baseImageSize: CGSize(width: 1000, height: 800), baseScaleFactor: 2.0)
    var stack = CanvasUndoStack(initial: initial)

    var d1 = stack.current
    _ = d1.appendStepBadge(center: CGPoint(x: 100, y: 100), tail: nil, style: .defaultAnnotation)
    stack.commit(d1)

    var d2 = stack.current
    let badge2 = d2.appendStepBadge(center: CGPoint(x: 200, y: 200), tail: nil, style: .defaultAnnotation)
    stack.commit(d2)

    var d3 = stack.current
    _ = d3.appendStepBadge(center: CGPoint(x: 300, y: 300), tail: CGPoint(x: 360, y: 360), style: .defaultAnnotation)
    stack.commit(d3)

    #expect(stack.current.stepBadgeNumbers() == [1, 2, 3])
    #expect(stack.current.nextStepBadgeNumber() == 4)

    // Delete middle badge -> renumbers to [1, 2]
    var d4 = stack.current
    d4.removeItem(id: badge2.id)
    stack.commit(d4)

    #expect(stack.current.stepBadgeNumbers() == [1, 2])
    #expect(stack.current.nextStepBadgeNumber() == 3)

    // Undo deletion -> restores [1, 2, 3]
    _ = stack.undo()
    #expect(stack.current.stepBadgeNumbers() == [1, 2, 3])
    #expect(stack.current.nextStepBadgeNumber() == 4)

    // Redo deletion -> restores [1, 2]
    _ = stack.redo()
    #expect(stack.current.stepBadgeNumbers() == [1, 2])
    #expect(stack.current.nextStepBadgeNumber() == 3)
}
