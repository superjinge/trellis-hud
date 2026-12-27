import Foundation

public struct TaskChildrenProgress: Sendable, Equatable, Hashable {
    public var completed: Int
    public var total: Int

    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}

/// Resolves parent/child task hierarchy, effective display status, child completion progress,
/// umbrella phase/warning reconciliation, and cycle-safe tree display ordering.
public enum TaskHierarchy: Sendable {
    private static let emptyManifestWarning = "Context manifests (implement.jsonl / check.jsonl) have no real entries"

    /// Returns `true` when `task` declares child refs or has resolved child tasks in `allTasks`.
    public static func isUmbrellaParent(_ task: TaskSnapshot, in allTasks: [TaskSnapshot]) -> Bool {
        let hasDeclaredChildren = task.record.children.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if hasDeclaredChildren { return true }
        return !childTasks(for: task, in: allTasks).isEmpty
    }

    /// Counts non-archived child tasks currently in `in_progress` or `review`.
    public static func activeChildCount(for task: TaskSnapshot, in allTasks: [TaskSnapshot]) -> Int {
        childTasks(for: task, in: allTasks).filter { child in
            guard !child.archived else { return false }
            let lower = child.record.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "in_progress" || lower == "review"
        }.count
    }

    /// Reconciles phase and warning for umbrella parents across all active + archived tasks.
    public static func effectivePhaseAndWarning(
        for task: TaskSnapshot,
        allTasks: [TaskSnapshot]
    ) -> (phase: WorkflowPhase, warning: String?) {
        if task.archived {
            return (.archive, nil)
        }

        let isUmbrella = isUmbrellaParent(task, in: allTasks)
        var effectiveWarning = task.phaseWarning
        if isUmbrella,
           let currentWarning = effectiveWarning,
           currentWarning == emptyManifestWarning || currentWarning.contains(emptyManifestWarning) {
            effectiveWarning = task.workflowDefinition.warning
        }

        guard isUmbrella, task.record.status.lowercased() == "planning" else {
            return (task.phase, effectiveWarning)
        }

        if let progress = childrenProgress(for: task, in: allTasks),
           progress.total > 0,
           progress.completed == progress.total {
            return (.finish, effectiveWarning)
        }

        let effectiveStatus = displayStatus(for: task, allTasks: allTasks).lowercased()
        return (effectiveStatus == "active" ? .execute : .plan, effectiveWarning)
    }

    /// Returns `activeTasks` in cycle-safe tree order (each parent immediately followed by its children).
    /// Roots are sorted by subtree max `mtime` desc then `dir` desc; children are sorted by declared
    /// `parent.record.children` order then `mtime` desc then `dir` desc. Any remaining unvisited nodes
    /// (such as detached cycles) are appended so no task is ever lost.
    public static func orderedForDisplay(_ activeTasks: [TaskSnapshot]) -> [TaskSnapshot] {
        guard activeTasks.count > 1 else { return activeTasks }

        var resolvedParentByChildId: [String: TaskSnapshot] = [:]
        for task in activeTasks {
            if let parent = parentTask(for: task, in: activeTasks) {
                resolvedParentByChildId[task.id] = parent
            }
        }

        var childrenByParentId: [String: [TaskSnapshot]] = [:]
        for parent in activeTasks {
            let activeChildren = childTasks(for: parent, in: activeTasks).filter { child in
                guard !child.archived else { return false }
                if let explicitParent = resolvedParentByChildId[child.id] {
                    return explicitParent.id == parent.id
                }
                return true
            }
            guard !activeChildren.isEmpty else { continue }

            let declaredRefs = parent.record.children
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let sortedChildren = activeChildren.sorted { lhs, rhs in
                let lIdx = declaredRefs.firstIndex { matches(ref: $0, candidate: lhs) } ?? Int.max
                let rIdx = declaredRefs.firstIndex { matches(ref: $0, candidate: rhs) } ?? Int.max
                if lIdx != rIdx { return lIdx < rIdx }
                if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
                return lhs.dir > rhs.dir
            }
            childrenByParentId[parent.id] = sortedChildren
        }

        func subtreeMaxMtime(for root: TaskSnapshot) -> Date {
            var seen = Set<String>()
            var stack = [root]
            var maxDate = root.mtime
            while let current = stack.popLast() {
                guard seen.insert(current.id).inserted else { continue }
                if current.mtime > maxDate { maxDate = current.mtime }
                if let children = childrenByParentId[current.id] {
                    stack.append(contentsOf: children)
                }
            }
            return maxDate
        }

        let roots = activeTasks.filter { resolvedParentByChildId[$0.id] == nil }
        var maxMtimeByRootId: [String: Date] = [:]
        for root in roots {
            maxMtimeByRootId[root.id] = subtreeMaxMtime(for: root)
        }
        let sortedRoots = roots.sorted { lhs, rhs in
            let lDate = maxMtimeByRootId[lhs.id] ?? lhs.mtime
            let rDate = maxMtimeByRootId[rhs.id] ?? rhs.mtime
            if lDate != rDate { return lDate > rDate }
            return lhs.dir > rhs.dir
        }

        var ordered: [TaskSnapshot] = []
        ordered.reserveCapacity(activeTasks.count)
        var visited = Set<String>()

        func visit(_ node: TaskSnapshot) {
            guard visited.insert(node.id).inserted else { return }
            ordered.append(node)
            for child in childrenByParentId[node.id] ?? [] {
                visit(child)
            }
        }

        for root in sortedRoots {
            visit(root)
        }

        if ordered.count < activeTasks.count {
            let unvisited = activeTasks
                .filter { !visited.contains($0.id) }
                .sorted { lhs, rhs in
                    if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
                    return lhs.dir > rhs.dir
                }
            for node in unvisited {
                visit(node)
            }
        }

        return ordered
    }

    /// Reconciles hierarchy-derived phase/warning across `activeTasks + archivedTasks` and returns tree-ordered active tasks.
    public static func applyHierarchySignals(
        to activeTasks: [TaskSnapshot],
        archivedTasks: [TaskSnapshot]
    ) -> [TaskSnapshot] {
        guard !activeTasks.isEmpty else { return activeTasks }
        let allTasks = activeTasks + archivedTasks
        let reconciled = activeTasks.map { task in
            var updated = task
            let (phase, warning) = effectivePhaseAndWarning(for: task, allTasks: allTasks)
            updated.phase = phase
            updated.phaseWarning = warning
            return updated
        }
        return orderedForDisplay(reconciled)
    }

    /// Matches Trellis `common/tasks.py::display_task_status`:
    /// a non-archived `"planning"` task whose children include at least one archived or non-planning task displays as `"active"`.
    public static func displayStatus(for task: TaskSnapshot, allTasks: [TaskSnapshot]) -> String {
        guard !task.archived,
              task.record.status.lowercased() == "planning" else {
            return task.record.status
        }
        let children = childTasks(for: task, in: allTasks)
        let hasActiveOrDoneChild = children.contains { child in
            child.archived || child.record.status.lowercased() != "planning"
        }
        return hasActiveOrDoneChild ? "active" : task.record.status
    }

    /// Combines forward `task.record.children` refs and reverse `candidate.record.parent` links,
    /// excluding `task` itself, deduplicating by `id`, and sorting active before archived.
    public static func childTasks(for task: TaskSnapshot, in allTasks: [TaskSnapshot]) -> [TaskSnapshot] {
        var seenIds = Set<String>()
        var collected: [TaskSnapshot] = []

        func appendIfUnique(_ candidate: TaskSnapshot) {
            guard candidate.id != task.id,
                  candidate.projectPath == task.projectPath,
                  seenIds.insert(candidate.id).inserted else {
                return
            }
            collected.append(candidate)
        }

        for rawRef in task.record.children {
            let ref = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ref.isEmpty else { continue }
            for candidate in allTasks where candidate.id != task.id && candidate.projectPath == task.projectPath {
                if matches(ref: ref, candidate: candidate) {
                    appendIfUnique(candidate)
                }
            }
        }

        for candidate in allTasks {
            guard candidate.id != task.id,
                  candidate.projectPath == task.projectPath,
                  let rawParent = candidate.record.parent?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawParent.isEmpty else {
                continue
            }
            if matches(ref: rawParent, candidate: task) {
                appendIfUnique(candidate)
            }
        }

        let active = collected.filter { !$0.archived }
        let archived = collected.filter(\.archived)
        return active + archived
    }

    /// Resolves `task.record.parent` (trimmed non-empty) in `allTasks`, excluding `task` itself.
    public static func parentTask(for task: TaskSnapshot, in allTasks: [TaskSnapshot]) -> TaskSnapshot? {
        guard let rawParent = task.record.parent?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawParent.isEmpty else {
            return nil
        }
        return allTasks.first { candidate in
            candidate.id != task.id
                && candidate.projectPath == task.projectPath
                && matches(ref: rawParent, candidate: candidate)
        }
    }

    /// Resolves child completion progress across matched children and any unresolved declared `children` refs.
    public static func childrenProgress(for task: TaskSnapshot, in allTasks: [TaskSnapshot]) -> TaskChildrenProgress? {
        let resolved = childTasks(for: task, in: allTasks)
        let declaredRefs = task.record.children
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if declaredRefs.isEmpty && resolved.isEmpty {
            return nil
        }

        var unresolvedRefs = Set<String>()
        for ref in declaredRefs where !matches(ref: ref, candidate: task) {
            if !resolved.contains(where: { matches(ref: ref, candidate: $0) }) {
                unresolvedRefs.insert(ref)
            }
        }

        let total = resolved.count + unresolvedRefs.count
        guard total > 0 else { return nil }
        let completed = resolved.filter(\.isDone).count
        return TaskChildrenProgress(completed: completed, total: total)
    }

    private static func matches(ref: String, candidate: TaskSnapshot) -> Bool {
        if candidate.dir == ref {
            return true
        }
        if (candidate.dir as NSString).lastPathComponent == ref {
            return true
        }
        return candidate.record.id == ref
    }
}
