import Foundation

public struct TaskChildrenProgress: Sendable, Equatable, Hashable {
    public var completed: Int
    public var total: Int

    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}

/// Resolves parent/child task hierarchy, effective display status, and child completion progress.
public enum TaskHierarchy: Sendable {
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
