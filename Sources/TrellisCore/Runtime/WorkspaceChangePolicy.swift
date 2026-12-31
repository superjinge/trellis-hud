import Foundation

/// Bitmask describing which slice of a Trellis workspace or channel store changed.
public struct WorkspaceChangeScope: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let runtimeSession = WorkspaceChangeScope(rawValue: 1 << 0)
    public static let activeTasks = WorkspaceChangeScope(rawValue: 1 << 1)
    public static let archivedTasks = WorkspaceChangeScope(rawValue: 1 << 2)
    public static let specs = WorkspaceChangeScope(rawValue: 1 << 3)
    public static let journals = WorkspaceChangeScope(rawValue: 1 << 4)
    public static let channels = WorkspaceChangeScope(rawValue: 1 << 5)
    public static let discovery = WorkspaceChangeScope(rawValue: 1 << 6)
}

/// Coalesced set of workspace/channel changes produced by `FSEventsWatcher`.
public struct WorkspaceChangeBatch: Sendable, Equatable {
    public var scope: WorkspaceChangeScope
    public var affectedProjectPaths: Set<String>

    public init(scope: WorkspaceChangeScope = [], affectedProjectPaths: Set<String> = []) {
        self.scope = scope
        self.affectedProjectPaths = affectedProjectPaths
    }

    public var isEmpty: Bool {
        scope.isEmpty
    }

    public func merging(_ other: WorkspaceChangeBatch) -> WorkspaceChangeBatch {
        WorkspaceChangeBatch(
            scope: scope.union(other.scope),
            affectedProjectPaths: affectedProjectPaths.union(other.affectedProjectPaths)
        )
    }
}

/// Pure refresh plan telling `HUDStore` the minimal subset of state to reload.
public struct WorkspaceRefreshPlan: Sendable, Equatable {
    public var refreshProjects: Bool
    public var refreshChannels: Bool
    public var refreshRuntimeSessionOnly: Bool
    public var refreshActiveTasks: Bool
    public var refreshArchivedTasks: Bool
    public var refreshSpecsAndGit: Bool
    public var markHistoryDirty: Bool
    public var refreshHistory: Bool
    public var refreshSidebarProjectPaths: Set<String>

    public init(
        refreshProjects: Bool = false,
        refreshChannels: Bool = false,
        refreshRuntimeSessionOnly: Bool = false,
        refreshActiveTasks: Bool = false,
        refreshArchivedTasks: Bool = false,
        refreshSpecsAndGit: Bool = false,
        markHistoryDirty: Bool = false,
        refreshHistory: Bool = false,
        refreshSidebarProjectPaths: Set<String> = []
    ) {
        self.refreshProjects = refreshProjects
        self.refreshChannels = refreshChannels
        self.refreshRuntimeSessionOnly = refreshRuntimeSessionOnly
        self.refreshActiveTasks = refreshActiveTasks
        self.refreshArchivedTasks = refreshArchivedTasks
        self.refreshSpecsAndGit = refreshSpecsAndGit
        self.markHistoryDirty = markHistoryDirty
        self.refreshHistory = refreshHistory
        self.refreshSidebarProjectPaths = refreshSidebarProjectPaths
    }

    public var isEmpty: Bool {
        !refreshProjects
            && !refreshChannels
            && !refreshRuntimeSessionOnly
            && !refreshActiveTasks
            && !refreshArchivedTasks
            && !refreshSpecsAndGit
            && !markHistoryDirty
            && !refreshHistory
            && refreshSidebarProjectPaths.isEmpty
    }
}

/// Classifies raw FSEvents paths into granular `WorkspaceChangeBatch` values and derives minimal refresh plans.
public enum WorkspaceChangeClassifier: Sendable {
    private static let trellisSegment = "/.trellis/"

    public static func classify(paths: [String], channelsRoot: String) -> WorkspaceChangeBatch {
        let normalizedChannelsRoot = ConfigStore.normalizePath(channelsRoot)
        let channelsPrefix = normalizedChannelsRoot.hasSuffix("/")
            ? normalizedChannelsRoot
            : normalizedChannelsRoot + "/"

        var scope: WorkspaceChangeScope = []
        var affectedProjects = Set<String>()

        for rawPath in paths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let path = ConfigStore.normalizePath(trimmed)

            if isChannelPath(path, normalizedChannelsRoot: normalizedChannelsRoot, channelsPrefix: channelsPrefix) {
                scope.insert(.channels)
                continue
            }

            guard let projectRoot = extractProjectRoot(from: path) else { continue }
            guard let pathScope = classifyWorkspacePath(path) else { continue }
            scope.formUnion(pathScope)
            affectedProjects.insert(projectRoot)
        }

        return WorkspaceChangeBatch(scope: scope, affectedProjectPaths: affectedProjects)
    }

    public static func planRefresh(
        batch: WorkspaceChangeBatch,
        selectedProjectPath: String?,
        selectedTabIsHistory: Bool
    ) -> WorkspaceRefreshPlan {
        guard !batch.isEmpty else { return WorkspaceRefreshPlan() }

        var plan = WorkspaceRefreshPlan()
        if batch.scope.contains(.discovery) {
            plan.refreshProjects = true
            plan.refreshChannels = batch.scope.contains(.channels)
            return plan
        }

        if batch.scope.contains(.channels) {
            plan.refreshChannels = true
        }

        let workspaceScope = batch.scope.subtracting([.channels, .discovery])
        guard !workspaceScope.isEmpty else {
            return plan
        }

        guard !batch.affectedProjectPaths.isEmpty else {
            plan.refreshProjects = true
            return plan
        }

        let normalizedSelected = selectedProjectPath
            .map { ConfigStore.normalizePath($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let normalizedAffected = Set(batch.affectedProjectPaths.map { ConfigStore.normalizePath($0) })

        let affectsSelected: Bool
        let otherProjects: Set<String>
        if let selected = normalizedSelected, normalizedAffected.contains(selected) {
            affectsSelected = true
            otherProjects = normalizedAffected.subtracting([selected])
        } else {
            affectsSelected = false
            otherProjects = normalizedAffected
        }

        if affectsSelected, let selected = normalizedSelected {
            if workspaceScope.contains(.activeTasks) {
                plan.refreshActiveTasks = true
                plan.refreshSpecsAndGit = true
                plan.refreshSidebarProjectPaths.insert(selected)
            }
            if workspaceScope.contains(.archivedTasks) {
                plan.refreshArchivedTasks = true
                plan.markHistoryDirty = true
                plan.refreshSidebarProjectPaths.insert(selected)
            }
            if workspaceScope.contains(.specs) {
                plan.refreshSpecsAndGit = true
            }
            if workspaceScope.contains(.journals) {
                plan.markHistoryDirty = true
            }
            if plan.markHistoryDirty && selectedTabIsHistory {
                plan.refreshHistory = true
            }
            if workspaceScope.contains(.runtimeSession)
                && !plan.refreshActiveTasks
                && !plan.refreshArchivedTasks
                && !plan.refreshSpecsAndGit {
                plan.refreshRuntimeSessionOnly = true
            }
        }

        if !otherProjects.isEmpty,
           workspaceScope.contains(.activeTasks) || workspaceScope.contains(.archivedTasks) {
            plan.refreshSidebarProjectPaths.formUnion(otherProjects)
        }

        return plan
    }

    // MARK: - Private Helpers

    private static func isChannelPath(
        _ path: String,
        normalizedChannelsRoot: String,
        channelsPrefix: String
    ) -> Bool {
        let inChannels = path == normalizedChannelsRoot
            || path.hasPrefix(channelsPrefix)
            || path.contains("/.trellis/channels/")
            || path.hasSuffix("/.trellis/channels")
        guard inChannels else { return false }
        return path.hasSuffix(".jsonl")
            || path.hasSuffix(".json")
            || path.hasSuffix("/channels")
            || path == normalizedChannelsRoot
    }

    private static func extractProjectRoot(from path: String) -> String? {
        guard let range = path.range(of: trellisSegment) else { return nil }
        let prefix = String(path[..<range.lowerBound])
        guard !prefix.isEmpty else { return nil }
        return ConfigStore.normalizePath(prefix)
    }

    private static func classifyWorkspacePath(_ path: String) -> WorkspaceChangeScope? {
        let fileName = (path as NSString).lastPathComponent
        if fileName == ".DS_Store" {
            return nil
        }

        if (path.contains("/.trellis/.runtime/sessions/") && path.hasSuffix(".json"))
            || path.hasSuffix("/.trellis/.current-task") {
            return .runtimeSession
        }

        if path.contains("/.trellis/tasks/archive/") || path.hasSuffix("/.trellis/tasks/archive") {
            if fileName.hasPrefix(".") && fileName != ".gitkeep" {
                return nil
            }
            if path.hasSuffix(".json")
                || path.hasSuffix(".jsonl")
                || path.hasSuffix(".md")
                || path.hasSuffix("/.trellis/tasks/archive")
                || isLikelyDirectoryPath(path) {
                return .archivedTasks
            }
            return nil
        }

        if path.contains("/.trellis/tasks/") {
            if fileName == "task.json"
                || fileName == "implement.jsonl"
                || fileName == "check.jsonl"
                || fileName.hasSuffix(".md") {
                return .activeTasks
            }
            // Capture direct task folder create/rename/delete (e.g. `.trellis/tasks/12-31-foo`).
            if let range = path.range(of: "/.trellis/tasks/") {
                let tail = String(path[range.upperBound...])
                if !tail.isEmpty && !tail.contains("/") && !tail.hasPrefix(".") && isLikelyDirectoryPath(path) {
                    return .activeTasks
                }
            }
            return nil
        }

        if path.contains("/.trellis/spec/") && path.hasSuffix(".md") {
            return .specs
        }

        if path.contains("/.trellis/workspace/") && path.hasSuffix(".md") {
            return .journals
        }

        if path.contains("/.trellis/workflows/") && path.hasSuffix(".md") {
            return .activeTasks
        }

        if path.hasSuffix("/.trellis/config.yaml")
            || path.hasSuffix("/.trellis/workflow.md")
            || path.hasSuffix("/.trellis/.developer")
            || path.hasSuffix("/.trellis/.version") {
            return .activeTasks
        }

        return nil
    }

    /// Distinguishes extensionless directory events from temporary editor/atomic-save junk files.
    private static func isLikelyDirectoryPath(_ path: String) -> Bool {
        let last = (path as NSString).lastPathComponent
        guard !last.isEmpty, !last.hasPrefix(".") else { return false }
        return (last as NSString).pathExtension.isEmpty
    }
}
