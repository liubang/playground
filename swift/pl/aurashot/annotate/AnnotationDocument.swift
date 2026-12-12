import Foundation

/// Value-semantic annotation state with snapshot-based undo/redo.
/// Swift Array CoW makes an untouched snapshot cheap; keeping history out
/// of SelectionView also makes geometry, text and mosaic edits testable.
struct AnnotationDocument {
    static let historyLimit = 100

    private struct Snapshot: Equatable {
        var annotations: [Annotation]
        var selection: CGRect?
    }

    private(set) var annotations: [Annotation] = []
    /// Selection geometry is restored with annotations, but changing it alone
    /// only enters history when wrapped in an explicit gesture transaction.
    var selection: CGRect?
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var pendingSnapshot: Snapshot?

    var isEmpty: Bool {
        annotations.isEmpty
    }

    var canUndo: Bool {
        !undoStack.isEmpty
    }

    var canRedo: Bool {
        !redoStack.isEmpty
    }

    var isTransacting: Bool {
        pendingSnapshot != nil
    }

    /// A direct mutation is one history item. No-op mutations do not
    /// invalidate an otherwise valid redo branch.
    mutating func perform(_ mutation: (inout [Annotation]) -> Void) {
        guard !isTransacting else { return }
        let before = snapshot
        mutation(&annotations)
        commitChange(from: before)
    }

    mutating func append(_ annotation: Annotation) {
        perform { $0.append(annotation) }
    }

    mutating func clear() {
        perform { $0.removeAll() }
    }

    /// Continuous gestures update the visible array immediately but only
    /// commit when the gesture ends. Nested begins are deliberately idempotent
    /// so AppKit duplicate mouse-down delivery cannot replace the checkpoint.
    mutating func beginTransaction() {
        guard !isTransacting else { return }
        pendingSnapshot = snapshot
    }

    mutating func updateTransaction(_ mutation: (inout [Annotation]) -> Void) {
        guard isTransacting else { return }
        mutation(&annotations)
    }

    @discardableResult
    mutating func commitTransaction() -> Bool {
        guard let before = pendingSnapshot else { return false }
        pendingSnapshot = nil
        return commitChange(from: before)
    }

    mutating func rollbackTransaction() {
        guard let before = pendingSnapshot else { return }
        pendingSnapshot = nil
        annotations = before.annotations
        selection = before.selection
    }

    @discardableResult
    mutating func undo() -> Bool {
        guard !isTransacting, let previous = undoStack.popLast() else { return false }
        redoStack.append(snapshot)
        restore(previous)
        return true
    }

    @discardableResult
    mutating func redo() -> Bool {
        guard !isTransacting, let next = redoStack.popLast() else { return false }
        undoStack.append(snapshot)
        restore(next)
        return true
    }

    @discardableResult
    private mutating func commitChange(from before: Snapshot) -> Bool {
        guard before != snapshot else { return false }
        undoStack.append(before)
        if undoStack.count > Self.historyLimit {
            undoStack.removeFirst(undoStack.count - Self.historyLimit)
        }
        redoStack.removeAll()
        return true
    }

    private var snapshot: Snapshot {
        Snapshot(annotations: annotations, selection: selection)
    }

    private mutating func restore(_ snapshot: Snapshot) {
        annotations = snapshot.annotations
        selection = snapshot.selection
    }
}
