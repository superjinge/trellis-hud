import Foundation

// MARK: - Document Loader State Machine

public enum DocumentLoadState: Sendable, Equatable {
    case idle
    case loading(path: String, taskDir: String, generation: Int)
    case loaded(path: String, taskDir: String, content: String)
    case missing(path: String, taskDir: String)
}

/// Pure generation-guarded document loader state distinguishing `.idle`, `.loading`, `.loaded`, and `.missing`.
public struct DocumentLoaderState: Sendable, Equatable {
    public private(set) var phase: DocumentLoadState
    public private(set) var nextGeneration: Int
    public private(set) var activeGeneration: Int?
    public var selectedPath: String?

    public init(
        phase: DocumentLoadState = .idle,
        nextGeneration: Int = 0,
        activeGeneration: Int? = nil,
        selectedPath: String? = nil
    ) {
        self.phase = phase
        self.nextGeneration = nextGeneration
        self.activeGeneration = activeGeneration
        self.selectedPath = selectedPath
    }

    public var content: String {
        if case .loaded(_, _, let text) = phase {
            return text
        }
        return ""
    }

    public var isLoading: Bool {
        if case .loading = phase {
            return true
        }
        return false
    }

    public var isMissing: Bool {
        if case .missing = phase {
            return true
        }
        return false
    }

    public var lastLoadedTaskDir: String? {
        switch phase {
        case .loaded(_, let taskDir, _), .missing(_, let taskDir):
            return taskDir
        case .idle, .loading:
            return nil
        }
    }

    public mutating func reset() {
        nextGeneration += 1
        activeGeneration = nil
        phase = .idle
        selectedPath = nil
    }

    @discardableResult
    public mutating func beginLoad(path: String, taskDir: String?, silentIfSamePath: Bool) -> Int? {
        selectedPath = path
        guard let taskDir, !taskDir.isEmpty else {
            nextGeneration += 1
            activeGeneration = nil
            phase = .idle
            return nil
        }

        let sameLoadedDoc: Bool
        if case .loaded(let loadedPath, let loadedTaskDir, _) = phase,
           loadedPath == path,
           loadedTaskDir == taskDir {
            sameLoadedDoc = true
        } else {
            sameLoadedDoc = false
        }

        nextGeneration += 1
        let gen = nextGeneration
        activeGeneration = gen
        if !(silentIfSamePath && sameLoadedDoc) {
            phase = .loading(path: path, taskDir: taskDir, generation: gen)
        }
        return gen
    }

    @discardableResult
    public mutating func completeLoad(
        generation: Int,
        path: String,
        taskDir: String,
        content: String?
    ) -> Bool {
        guard activeGeneration == generation, selectedPath == path else {
            return false
        }
        activeGeneration = nil
        if let content {
            phase = .loaded(path: path, taskDir: taskDir, content: content)
        } else {
            phase = .missing(path: path, taskDir: taskDir)
        }
        return true
    }

    /// Supports legacy direct writes to `selectedDocContent` without breaking the state invariant.
    public mutating func setContentOverride(_ content: String) {
        if content.isEmpty && selectedPath == nil {
            phase = .idle
            return
        }
        switch phase {
        case .loaded(let path, let taskDir, _):
            phase = .loaded(path: path, taskDir: taskDir, content: content)
        case .missing(let path, let taskDir):
            phase = .loaded(path: path, taskDir: taskDir, content: content)
        case .loading(let path, let taskDir, _):
            if !content.isEmpty {
                phase = .loaded(path: path, taskDir: taskDir, content: content)
            }
        case .idle:
            if let path = selectedPath, !content.isEmpty {
                phase = .loaded(path: path, taskDir: "", content: content)
            }
        }
    }

    /// Supports legacy direct writes to `isLoadingDoc`.
    public mutating func setLoadingOverride(_ loading: Bool) {
        if loading {
            if !isLoading {
                nextGeneration += 1
                activeGeneration = nextGeneration
                phase = .loading(path: selectedPath ?? "", taskDir: lastLoadedTaskDir ?? "", generation: nextGeneration)
            }
        } else if case .loading = phase {
            activeGeneration = nil
            phase = .idle
        }
    }
}

// MARK: - Incremental FSEvents Accumulator & Cancellation Matrix

/// Accumulates coalesced `WorkspaceRefreshPlan` deltas so rapid overlapping FSEvents
/// never drop active-task, archive, spec, or sidebar reloads.
public struct PendingIncrementalRefresh: Sendable, Equatable {
    public private(set) var plan: WorkspaceRefreshPlan

    public init(plan: WorkspaceRefreshPlan = WorkspaceRefreshPlan()) {
        self.plan = plan
    }

    public var isEmpty: Bool {
        plan.isEmpty
    }

    public mutating func enqueue(_ incoming: WorkspaceRefreshPlan) {
        plan = plan.merging(incoming)
    }

    public mutating func takeSelectedProjectPlan() -> WorkspaceRefreshPlan? {
        let hasSelectedWork = plan.refreshActiveTasks
            || plan.refreshArchivedTasks
            || plan.refreshSpecsAndGit
            || plan.markHistoryDirty
            || plan.refreshHistory
        guard hasSelectedWork else { return nil }

        let taken = WorkspaceRefreshPlan(
            refreshActiveTasks: plan.refreshActiveTasks,
            refreshArchivedTasks: plan.refreshArchivedTasks,
            refreshSpecsAndGit: plan.refreshSpecsAndGit,
            markHistoryDirty: plan.markHistoryDirty,
            refreshHistory: plan.refreshHistory
        )
        plan.refreshActiveTasks = false
        plan.refreshArchivedTasks = false
        plan.refreshSpecsAndGit = false
        plan.markHistoryDirty = false
        plan.refreshHistory = false
        return taken
    }

    public mutating func takeSidebarPaths() -> Set<String> {
        let paths = plan.refreshSidebarProjectPaths
        plan.refreshSidebarProjectPaths.removeAll()
        return paths
    }

    public mutating func clearAll() {
        plan = WorkspaceRefreshPlan()
    }
}

public enum RefreshOperation: Sendable, Equatable {
    case refreshAll
    case selectProject
    case projectDetails
    case incremental(WorkspaceRefreshPlan)
    case runtimeSessionsOnly
    case specsAndGit
    case sidebarOnly
}

public struct RefreshCancellationSet: OptionSet, Sendable, Equatable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let refreshAll = RefreshCancellationSet(rawValue: 1 << 0)
    public static let projectDetail = RefreshCancellationSet(rawValue: 1 << 1)
    public static let incremental = RefreshCancellationSet(rawValue: 1 << 2)
    public static let runtimeSession = RefreshCancellationSet(rawValue: 1 << 3)
    public static let git = RefreshCancellationSet(rawValue: 1 << 4)
    public static let sidebar = RefreshCancellationSet(rawValue: 1 << 5)
    public static let document = RefreshCancellationSet(rawValue: 1 << 6)

    public static func tasksToCancel(for op: RefreshOperation) -> RefreshCancellationSet {
        switch op {
        case .refreshAll:
            return [.refreshAll, .projectDetail, .incremental, .runtimeSession, .git, .sidebar]
        case .selectProject:
            return [.refreshAll, .projectDetail, .incremental, .runtimeSession, .git, .sidebar, .document]
        case .projectDetails:
            return [.refreshAll, .projectDetail, .incremental, .runtimeSession, .git, .sidebar]
        case .incremental(let plan):
            var set: RefreshCancellationSet = [.refreshAll, .incremental]
            if plan.refreshActiveTasks || plan.refreshRuntimeSessionOnly {
                set.insert(.runtimeSession)
            }
            if plan.refreshActiveTasks || plan.refreshSpecsAndGit {
                set.insert(.git)
            }
            return set
        case .runtimeSessionsOnly:
            return [.runtimeSession]
        case .specsAndGit:
            return [.git]
        case .sidebarOnly:
            return [.sidebar]
        }
    }
}

// MARK: - Project-Scoped Mutation Mutual Exclusion

/// Coordinates mutual exclusion across task actions, workflow checks, spec checks, and upgrades.
public struct ProjectScopedMutationState: Sendable, Equatable {
    public enum ActiveMutation: Sendable, Equatable {
        case idle
        case taskAction(ActionKind, projectPath: String, taskId: String, generation: Int)
        case workflowCheck(projectPath: String, generation: Int)
        case specCheck(projectPath: String, generation: Int)
        case singleUpgrade(TrellisUpdateMode, projectPath: String, generation: Int)
        case batchUpgrade(projectPaths: [String], generation: Int)
    }

    public enum MutationRequest: Sendable, Equatable {
        case taskAction(ActionKind, projectPath: String, taskId: String)
        case workflowCheck(projectPath: String)
        case specCheck(projectPath: String)
        case singleUpgrade(TrellisUpdateMode, projectPath: String)
        case batchUpgrade(projectPaths: [String])
    }

    public private(set) var active: ActiveMutation
    public private(set) var nextGeneration: Int

    public init(active: ActiveMutation = .idle, nextGeneration: Int = 0) {
        self.active = active
        self.nextGeneration = nextGeneration
    }

    public var isIdle: Bool {
        active == .idle
    }

    public mutating func begin(_ request: MutationRequest) -> Int? {
        guard active == .idle else { return nil }
        nextGeneration += 1
        let gen = nextGeneration
        switch request {
        case .taskAction(let kind, let projectPath, let taskId):
            active = .taskAction(
                kind,
                projectPath: ConfigStore.normalizePath(projectPath),
                taskId: taskId,
                generation: gen
            )
        case .workflowCheck(let projectPath):
            active = .workflowCheck(
                projectPath: ConfigStore.normalizePath(projectPath),
                generation: gen
            )
        case .specCheck(let projectPath):
            active = .specCheck(
                projectPath: ConfigStore.normalizePath(projectPath),
                generation: gen
            )
        case .singleUpgrade(let mode, let projectPath):
            active = .singleUpgrade(
                mode,
                projectPath: ConfigStore.normalizePath(projectPath),
                generation: gen
            )
        case .batchUpgrade(let projectPaths):
            active = .batchUpgrade(
                projectPaths: projectPaths.map { ConfigStore.normalizePath($0) },
                generation: gen
            )
        }
        return gen
    }

    @discardableResult
    public mutating func finish(generation: Int) -> Bool {
        let activeGeneration: Int?
        switch active {
        case .idle:
            activeGeneration = nil
        case .taskAction(_, _, _, let gen),
             .workflowCheck(_, let gen),
             .specCheck(_, let gen),
             .singleUpgrade(_, _, let gen),
             .batchUpgrade(_, let gen):
            activeGeneration = gen
        }
        guard activeGeneration == generation else {
            return false
        }
        active = .idle
        return true
    }

    public mutating func cancel() {
        nextGeneration += 1
        active = .idle
    }
}

// MARK: - Error-Priority Toast Queue

public struct ToastEntry: Sendable, Equatable {
    public let id: UUID
    public let message: String
    public let isError: Bool

    public init(id: UUID = UUID(), message: String, isError: Bool = false) {
        self.id = id
        self.message = message
        self.isError = isError
    }
}

/// Ensures low-priority info toasts never clobber an active error toast,
/// and defers auto-dismiss timers while the HUD workbench is collapsed.
public struct ToastQueueState: Sendable, Equatable {
    public private(set) var current: ToastEntry?
    public private(set) var pendingInfo: ToastEntry?
    public private(set) var isDisplayVisible: Bool

    public init(
        current: ToastEntry? = nil,
        pendingInfo: ToastEntry? = nil,
        isDisplayVisible: Bool = false
    ) {
        self.current = current
        self.pendingInfo = pendingInfo
        self.isDisplayVisible = isDisplayVisible
    }

    public var dismissDurationSeconds: Double? {
        guard isDisplayVisible, let current else { return nil }
        return current.isError ? 4.5 : 2.2
    }

    /// Returns `true` when `current` changed and the caller should reschedule auto-dismiss.
    @discardableResult
    public mutating func enqueue(_ entry: ToastEntry) -> Bool {
        if entry.isError {
            current = entry
            pendingInfo = nil
            return true
        }
        if let active = current, active.isError {
            pendingInfo = entry
            return false
        }
        current = entry
        return true
    }

    /// Dismisses the active toast (if matching `id` when provided) and promotes any deferred info toast.
    @discardableResult
    public mutating func dismissCurrent(id: UUID? = nil) -> ToastEntry? {
        if let id, current?.id != id {
            return nil
        }
        let next = pendingInfo
        current = next
        pendingInfo = nil
        return next
    }

    /// Returns `true` if visibility changed while a toast is queued and the timer should start or cancel.
    @discardableResult
    public mutating func setDisplayVisible(_ visible: Bool) -> Bool {
        guard isDisplayVisible != visible else { return false }
        isDisplayVisible = visible
        return current != nil
    }
}
