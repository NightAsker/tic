import Foundation

/// Pure, side-effect-free outline maths over a note's flat, `sortIndex`-ordered `[TaskItem]`.
///
/// The list is kept flat on purpose (see `TaskItem.indentLevel`): a task's **parent** is the
/// nearest preceding task with a smaller `indentLevel`, and its **subtree** is the contiguous run
/// of following tasks with a strictly greater level. Every function here preserves the *outline
/// invariant* — the first task is level 0 and no task is more than one level deeper than the task
/// above it — so the list always renders as a valid, gap-free tree.
///
/// Kept separate from `NoteController` (which owns the DB writes) so the tree logic is unit-testable
/// without a database or the main actor.
enum TaskOutline {
    // MARK: - Structure queries

    /// The half-open index range covering the task at `index` **and all of its descendants**
    /// (`index ..< end`). The descendants alone are `index + 1 ..< end`.
    static func subtreeRange(_ tasks: [TaskItem], at index: Int) -> Range<Int> {
        guard tasks.indices.contains(index) else { return index..<index }
        let level = tasks[index].indentLevel
        var end = index + 1
        while end < tasks.count, tasks[end].indentLevel > level { end += 1 }
        return index..<end
    }

    /// The index of the nearest preceding task one or more levels shallower — the implicit parent.
    /// `nil` for a top-level task (level 0) or when none is found.
    static func parentIndex(_ tasks: [TaskItem], of index: Int) -> Int? {
        guard tasks.indices.contains(index) else { return nil }
        let level = tasks[index].indentLevel
        guard level > 0 else { return nil }
        var i = index - 1
        while i >= 0 {
            if tasks[i].indentLevel < level { return i }
            i -= 1
        }
        return nil
    }

    /// Indices of the *direct* children of the task at `index` (level exactly one deeper).
    static func directChildren(_ tasks: [TaskItem], of index: Int) -> [Int] {
        let range = subtreeRange(tasks, at: index)
        let childLevel = tasks[index].indentLevel + 1
        return range.dropFirst().filter { tasks[$0].indentLevel == childLevel }
    }

    /// Where the next sibling of the task at `index` should go: directly below that task's whole
    /// subtree, at the *same* level — so a run of siblings added one after another builds downward in
    /// entry order. The level comes from the live row, so a mid-flow indent/outdent carries over.
    /// `nil` for an out-of-range index. A sibling matches a row already within the depth cap, so the
    /// returned level is always valid.
    static func siblingInsertion(_ tasks: [TaskItem], after index: Int) -> (index: Int, level: Int)? {
        guard tasks.indices.contains(index) else { return nil }
        return (subtreeRange(tasks, at: index).upperBound, tasks[index].indentLevel)
    }

    // MARK: - Completion

    /// Toggles the task identified by `id` and returns the updated list.
    ///
    /// Completion flows **both ways**:
    /// - *Top-down*: the toggled task and its whole subtree are set to the new state.
    /// - *Bottom-up*: each ancestor is then recomputed as done **iff all of its direct children
    ///   are done**, so finishing the last subtask auto-completes the parent and reopening any
    ///   subtask reopens it.
    ///
    /// `completedAt` is stamped with `now` only on the transition *into* done and cleared when
    /// leaving done; tasks already in the target state keep their existing timestamp.
    static func applyingToggle(_ tasks: [TaskItem], toggling id: UUID, now: Date) -> [TaskItem] {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return tasks }
        var out = tasks
        let target = !out[index].isDone

        // Top-down: the task plus every descendant.
        for j in subtreeRange(out, at: index) { setDone(&out[j], target, now: now) }

        // Bottom-up: walk parent → root, deriving each ancestor's state from its children.
        var child = index
        while let parent = parentIndex(out, of: child) {
            let allChildrenDone = directChildren(out, of: parent).allSatisfy { out[$0].isDone }
            setDone(&out[parent], allChildrenDone, now: now)
            child = parent
        }
        return out
    }

    /// Sets a task's done state only when it actually changes, stamping/clearing `completedAt`.
    private static func setDone(_ task: inout TaskItem, _ done: Bool, now: Date) {
        guard task.isDone != done else { return }
        task.isDone = done
        task.completedAt = done ? now : nil
    }

    // MARK: - Indenting

    /// Indents the task at `id` one level deeper (Shift-Tab), carrying its subtree with it.
    /// A no-op when the task is the first row or is already as deep as the row above allows.
    static func indenting(_ tasks: [TaskItem], id: UUID) -> [TaskItem] {
        guard let index = tasks.firstIndex(where: { $0.id == id }), index > 0 else { return tasks }
        let maxAllowed = min(TaskItem.maxIndentLevel, tasks[index - 1].indentLevel + 1)
        guard tasks[index].indentLevel < maxAllowed else { return tasks }
        return shiftingSubtree(tasks, at: index, by: 1)
    }

    /// Outdents the task at `id` one level (Ctrl-Shift-Tab), carrying its subtree with it.
    /// A no-op when the task is already top-level.
    static func outdenting(_ tasks: [TaskItem], id: UUID) -> [TaskItem] {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return tasks }
        guard tasks[index].indentLevel > 0 else { return tasks }
        return shiftingSubtree(tasks, at: index, by: -1)
    }

    /// Shifts a task and its descendants by `delta` levels (clamped to `0…maxIndentLevel`), then
    /// renormalises so the result is always a valid outline.
    private static func shiftingSubtree(_ tasks: [TaskItem], at index: Int, by delta: Int) -> [TaskItem] {
        var out = tasks
        for j in subtreeRange(out, at: index) {
            out[j].indentLevel = clamp(out[j].indentLevel + delta)
        }
        return normalizedLevels(out)
    }

    // MARK: - Moving

    /// Moves the task at `id` — together with its whole subtree — so it lands at `insertionIndex`
    /// (an index into the *current* ordering, `0...count`). Mirrors indent/outdent in carrying the
    /// nested rows along, so dragging a parent never strands its children.
    ///
    /// When `targetLevel` is given (a horizontal drag-to-nest), the moved block's head is shifted to
    /// that depth and its descendants shift by the same delta, so the drag can re-nest as well as
    /// reorder. Returns the reordered list (levels carried/shifted — caller should `normalizedLevels`
    /// afterwards to guarantee a valid tree).
    static func movingSubtree(
        _ tasks: [TaskItem], id: UUID, toInsertionIndex insertionIndex: Int, targetLevel: Int? = nil
    ) -> [TaskItem] {
        guard let from = tasks.firstIndex(where: { $0.id == id }) else { return tasks }
        let range = subtreeRange(tasks, at: from)
        var block = Array(tasks[range])
        if let targetLevel {
            let delta = clamp(targetLevel) - block[0].indentLevel
            for i in block.indices { block[i].indentLevel = clamp(block[i].indentLevel + delta) }
        }
        var remainder = tasks
        remainder.removeSubrange(range)
        // Translate the drop index (into the original list) into the post-removal list: subtract the
        // count of removed rows that sat before it.
        let removedBefore = max(0, min(range.upperBound, insertionIndex) - range.lowerBound)
        let target = min(max(insertionIndex - removedBefore, 0), remainder.count)
        remainder.insert(contentsOf: block, at: target)
        return remainder
    }

    // MARK: - Drop targeting

    /// The levels a dragged block may land at when dropped at `slot` in `rest` (the list without the
    /// block): at most one deeper than the row above (top level when there's none), and never
    /// shallower than the row below — or that row would silently become the dropped task's child.
    /// `blockDepth` (how far the block's deepest row sits below its head) keeps it within the cap.
    static func dropLevels(_ rest: [TaskItem], slot: Int, blockDepth: Int) -> ClosedRange<Int> {
        let deepest = slot > 0 ? rest[slot - 1].indentLevel + 1 : 0
        let upper = max(0, min(deepest, TaskItem.maxIndentLevel - blockDepth))
        let lower = slot < rest.count ? min(rest[slot].indentLevel, upper) : 0
        return lower...upper
    }

    /// The row in `rest` that would parent a block dropped at `slot` with `level`: the nearest row
    /// above the slot that is shallower. `nil` for a top-level drop.
    static func dropParentIndex(_ rest: [TaskItem], slot: Int, level: Int) -> Int? {
        guard level > 0 else { return nil }
        return rest[..<min(slot, rest.count)].lastIndex { $0.indentLevel < level }
    }

    /// Resolves a displayed drop slot against the stored siblings of the intended parent. Completed
    /// tasks can have different positions in the display, and hidden descendants still occupy slots
    /// in the stored outline, so use task IDs and the boundaries of their complete subtrees.
    static func dropInsertionIndex(
        _ tasks: [TaskItem], moving id: UUID, displayed rest: [TaskItem], slot: Int,
        level: Int, sortsCompleted: Bool
    ) -> Int? {
        guard let source = tasks.firstIndex(where: { $0.id == id }), (0...rest.count).contains(slot) else { return nil }
        let moving = subtreeRange(tasks, at: source)
        guard canPlace(tasks, moving: moving, atLevel: level) else { return nil }

        let displayedParent = dropParentIndex(rest, slot: slot, level: level)
        let displayedSiblings: Range<Int>
        let storedGroupEnd: Int
        if let displayedParent {
            guard let parent = tasks.firstIndex(where: { $0.id == rest[displayedParent].id }),
                  !moving.contains(parent), tasks[parent].indentLevel == level - 1 else { return nil }
            displayedSiblings = (displayedParent + 1)..<subtreeRange(rest, at: displayedParent).upperBound
            storedGroupEnd = subtreeRange(tasks, at: parent).upperBound
        } else {
            guard level == 0 else { return nil }
            displayedSiblings = rest.indices
            storedGroupEnd = tasks.count
        }

        let siblings = displayedSiblings.filter { index in
            let task = rest[index]
            return task.indentLevel == level && (!sortsCompleted || task.isDone == tasks[source].isDone)
        }
        if let next = siblings.first(where: { $0 >= slot }) {
            return tasks.firstIndex { $0.id == rest[next].id }
        }
        if let previous = siblings.last, let index = tasks.firstIndex(where: { $0.id == rest[previous].id }) {
            return subtreeRange(tasks, at: index).upperBound
        }
        return storedGroupEnd
    }

    /// The slot and level for a direct drop onto the parent, after all of its current descendants.
    static func childDrop(_ tasks: [TaskItem], moving id: UUID, under parentID: UUID) -> (index: Int, level: Int)? {
        guard let source = tasks.firstIndex(where: { $0.id == id }),
              let parent = tasks.firstIndex(where: { $0.id == parentID }) else { return nil }
        let moving = subtreeRange(tasks, at: source)
        let level = tasks[parent].indentLevel + 1
        guard !moving.contains(parent), canPlace(tasks, moving: moving, atLevel: level) else { return nil }
        return (subtreeRange(tasks, at: parent).upperBound, level)
    }

    private static func canPlace(_ tasks: [TaskItem], moving range: Range<Int>, atLevel level: Int) -> Bool {
        let sourceLevel = tasks[range.lowerBound].indentLevel
        return level >= 0 && tasks[range].allSatisfy { $0.indentLevel - sourceLevel + level <= TaskItem.maxIndentLevel }
    }

    /// Maps a drop `slot` (an index into the list without the dragged `block`) to the insertion
    /// index into the full list that `movingSubtree` expects.
    static func insertionIndex(forSlot slot: Int, removing block: Range<Int>) -> Int {
        slot < block.lowerBound ? slot : slot + block.count
    }

    /// Whole levels a horizontal drag of `distance` asks for at `step` points per level. A level needs
    /// ~70% of a step, so a vertical drag that drifts sideways a little doesn't re-nest.
    static func levelSteps(forDrag distance: Double, step: Double) -> Int {
        let steps = distance / step
        return Int(steps > 0 ? (steps + 0.3).rounded(.down) : (steps - 0.3).rounded(.up))
    }

    // MARK: - Normalisation

    /// Forces the outline invariant: first task at level 0, every other task at most one level
    /// deeper than its predecessor, all within `0…maxIndentLevel`. Used after any structural change
    /// (indent, outdent, reorder, delete) so an orphaned or jumped level can never render.
    static func normalizedLevels(_ tasks: [TaskItem]) -> [TaskItem] {
        guard !tasks.isEmpty else { return tasks }
        var out = tasks
        out[0].indentLevel = 0
        for i in 1..<out.count {
            out[i].indentLevel = min(clamp(out[i].indentLevel), out[i - 1].indentLevel + 1)
        }
        return out
    }

    private static func clamp(_ level: Int) -> Int {
        min(max(level, 0), TaskItem.maxIndentLevel)
    }

    // MARK: - Diffing

    /// The `indentLevel` changes needed to turn `old` into `new`, matched **by id** (not position).
    /// Matching by id is what lets a reorder that also re-nests persist correctly: the new list is in
    /// a different order than the old one, so a positional diff would miss the level change.
    /// The `isDone`/`completedAt` deltas between two same-ordered task lists — the rows a
    /// completion write must touch. Shared by the controller (a checkbox) and the MCP tools.
    static func completionChanges(from before: [TaskItem], to after: [TaskItem]) -> [TaskCompletionUpdate] {
        zip(before, after).compactMap { b, a in
            guard b.isDone != a.isDone || b.completedAt != a.completedAt else { return nil }
            return TaskCompletionUpdate(id: a.id, isDone: a.isDone, completedAt: a.completedAt)
        }
    }

    static func indentLevelChanges(from old: [TaskItem], to new: [TaskItem]) -> [(id: UUID, level: Int)] {
        let oldLevel = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0.indentLevel) })
        return new.compactMap { task in
            guard let previous = oldLevel[task.id], previous != task.indentLevel else { return nil }
            return (task.id, task.indentLevel)
        }
    }

    // MARK: - Display ordering

    /// Hides completed rows except those needed to retain a visible open descendant's ancestry.
    /// Reparenting preserves checkbox state, so an open task can be under a completed heading.
    static func hidingCompleted(_ tasks: [TaskItem]) -> [TaskItem] {
        var visible: [TaskItem] = []
        var requiredAncestorLevel: Int?
        // Walking backward, the next row one level shallower is this visible row's parent.
        for task in tasks.reversed() where !task.isDone || task.indentLevel == requiredAncestorLevel {
            visible.append(task)
            requiredAncestorLevel = task.indentLevel - 1
        }
        return visible.reversed()
    }

    /// Stable, subtree-aware reorder that sinks completed work to the bottom **within every sibling
    /// group** — top level, and recursively inside each subtree. Not-done subtrees keep their relative
    /// order and stay on top; done subtrees keep their relative order and sink below. Whole subtrees
    /// move as blocks, so `indentLevel`s and contiguity are preserved and the outline invariant holds.
    ///
    static func sortedCompletedToBottom(_ tasks: [TaskItem]) -> [TaskItem] {
        sortingSiblings(tasks)
    }

    /// Reorders one sibling run (all sharing the run's shallowest level): splits it into subtree
    /// blocks headed by that level, recurses into each block's children, then stably partitions the
    /// blocks so not-done heads precede done heads.
    private static func sortingSiblings(_ block: [TaskItem]) -> [TaskItem] {
        guard let baseLevel = block.first?.indentLevel else { return block }
        var subtrees: [[TaskItem]] = []
        var i = 0
        while i < block.count {
            var end = i + 1
            while end < block.count, block[end].indentLevel > baseLevel { end += 1 }
            var subtree = Array(block[i..<end])
            if subtree.count > 1 {
                subtree = [subtree[0]] + sortingSiblings(Array(subtree[1...]))   // recurse into children
            }
            subtrees.append(subtree)
            i = end
        }
        // Stable partition (filter preserves order): not-done heads first, done heads last.
        return (subtrees.filter { !$0[0].isDone } + subtrees.filter { $0[0].isDone }).flatMap { $0 }
    }
}
