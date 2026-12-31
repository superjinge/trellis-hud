import AppKit
import Foundation
import Observation
import TrellisCore

/// Result of scanning a single project workspace off the main actor.
struct ProjectWorkspaceScanResult: Sendable {
    let activeTasks: [TaskSnapshot]
    let archivedTasks: [TaskSnapshot]
    let specs: [SpecDocument]
    let gitStatus: GitStatusSnapshot?
    let scannedWorktreePath: String?
    let runtimeTaskId: String?
    let journals: [WorkspaceJournal]?
    let memorySessions: [MemorySessionItem]?
}

/// Owns projects, active/archived tasks, specs, git status, document reader,
/// Campaign 1 incremental FSEvents refresh pipeline, and safe Markdown link resolution.
@Observable
@MainActor
public final class HUDWorkspaceStore {
    public var projects: [ProjectInfo] = []
    public var selectedProjectPath: String?

    public var activeTasks: [TaskSnapshot] = []
    public var archivedTasks: [TaskSnapshot] = []
    public var selectedTaskId: String?
    public var runtimeCurrentTaskId: String?

    public var specs: [SpecDocument] = []
    public var gitStatus: GitStatusSnapshot?

    public private(set) var documentLoader = DocumentLoaderState()
    public var documentLoadState: DocumentLoadState { documentLoader.phase }
    public var isSelectedDocMissing: Bool { documentLoader.isMissing }

    public var selectedDocPath: String? {
        get { documentLoader.selectedPath }
        set { documentLoader.selectedPath = newValue }
    }

    public var selectedDocContent: String {
        get { documentLoader.content }
        set { documentLoader.setContentOverride(newValue) }
    }

    public var isLoadingDoc: Bool {
        get { documentLoader.isLoading }
        set { documentLoader.setLoadingOverride(newValue) }
    }

    public var selectedSpecPath: String?
    public private(set) var specDeepLinkGeneration: Int = 0
    public var isRefreshing: Bool = false

    private let provider: HUDDataProvider
    private var refreshTask: Task<Void, Never>?
    private var projectDetailTask: Task<Void, Never>?
    private var gitRefreshTask: Task<Void, Never>?
    private var runtimeSessionTask: Task<Void, Never>?
    private var incrementalWorkspaceTask: Task<Void, Never>?
    private var sidebarRefreshTask: Task<Void, Never>?
    private var projectsCatalogTask: Task<Void, Never>?
    private var docLoadTask: Task<Void, Never>?
    private var pendingIncremental = PendingIncrementalRefresh()
    private var archivedLoadedForProject: String?
    private var lastObservedRuntimeTaskId: String?

    var l10n: @MainActor () -> L10n = { L10n(language: .system) }
    var getRoots: @MainActor () -> [String] = { [] }
    var getDynamicProjects: @MainActor () -> [String] = { [] }
    var getAutoFollowFocus: @MainActor () -> Bool = { false }
    var getIsExpanded: @MainActor () -> Bool = { false }
    var getIsHistoryTabSelected: @MainActor () -> Bool = { false }
    var getHistoryQuery: @MainActor () -> String = { "" }
    var onPersistSelectedProjectPath: (@MainActor (String?) -> Void)?
    var onWatchedPathsChanged: (@MainActor ([String]) -> Void)?
    var onCLIVersionProbed: (@MainActor (String?) -> Void)?
    var onChannelsScanned: (@MainActor ([ChannelInfo]) -> Void)?
    var onHistorySnapshotLoaded: (@MainActor ([WorkspaceJournal], [MemorySessionItem], String, String?) -> Void)?
    var onMarkHistoryDirty: (@MainActor () -> Void)?
    var onRefreshHistory: (@MainActor (String?) -> Void)?
    var onResetForProjectChange: (@MainActor () -> Void)?
    var onNavigateDocsTab: (@MainActor (DocsSubMode) -> Void)?
    var onToast: (@MainActor (String, Bool) -> Void)?

    public init(provider: HUDDataProvider, initialProjectPath: String?) {
        self.provider = provider
        self.selectedProjectPath = initialProjectPath
    }

    // MARK: Derived Workspace & Governance Properties

    public var selectedProject: ProjectInfo? {
        if let path = selectedProjectPath, let match = projects.first(where: { $0.path == path }) {
            return match
        }
        return projects.first
    }

    public var selectedTask: TaskSnapshot? {
        if let id = selectedTaskId, let match = activeTasks.first(where: { $0.id == id }) {
            return match
        }
        return activeTasks.first
    }

    public var allProjectTasks: [TaskSnapshot] {
        activeTasks + archivedTasks
    }

    public var selectedSpec: SpecDocument? {
        if let path = selectedSpecPath, let match = specs.first(where: { $0.relativePath == path }) {
            return match
        }
        return specs.first
    }

    public var oversizedSpecCount: Int {
        specs.filter { $0.budgetStatus == .oversized }.count
    }

    public var softOversizedSpecCount: Int {
        specs.filter { $0.budgetStatus == .softOversized }.count
    }

    public var selectedTaskDirectoryPath: String? {
        selectedTask?.taskDirectoryPath
    }

    public func specsForModifiedFile(_ relativePath: String) -> [SpecDocument] {
        specs.filter { $0.matchedModifiedFiles.contains(relativePath) }
    }

    public var uncoveredModifiedFiles: [String] {
        guard let git = gitStatus else { return [] }
        let covered = Set(specs.flatMap(\.matchedModifiedFiles))
        return git.modifiedPaths.filter { path in
            let norm = path.replacingOccurrences(of: "\\", with: "/")
            if norm.hasPrefix(".trellis/") { return false }
            return !covered.contains(norm)
        }
    }

    public func applyArchivedTasks(for projectPath: String?, tasks: [TaskSnapshot]) {
        guard selectedProjectPath == projectPath else { return }
        if archivedTasks != tasks {
            archivedTasks = tasks
        }
        archivedLoadedForProject = projectPath
    }

    private func cancelTasks(for op: RefreshOperation) {
        let set = RefreshCancellationSet.tasksToCancel(for: op)
        if set.contains(.refreshAll) {
            refreshTask?.cancel()
            refreshTask = nil
            if isRefreshing { isRefreshing = false }
        }
        if set.contains(.projectDetail) {
            projectDetailTask?.cancel()
            projectDetailTask = nil
        }
        if set.contains(.incremental) {
            incrementalWorkspaceTask?.cancel()
            incrementalWorkspaceTask = nil
        }
        if set.contains(.runtimeSession) {
            runtimeSessionTask?.cancel()
            runtimeSessionTask = nil
        }
        if set.contains(.git) {
            gitRefreshTask?.cancel()
            gitRefreshTask = nil
        }
        if set.contains(.sidebar) {
            sidebarRefreshTask?.cancel()
            sidebarRefreshTask = nil
        }
        if set.contains(.document) {
            resetDocumentState()
        }
    }

    private func resetDocumentState() {
        docLoadTask?.cancel()
        docLoadTask = nil
        documentLoader.reset()
    }

    public func applySpecsAndGitIfCurrent(
        projectPath: String,
        gitPath: String?,
        specs: [SpecDocument],
        gitStatus: GitStatusSnapshot?
    ) {
        guard selectedTask?.existingWorktreePath == gitPath,
              selectedProject?.path == projectPath else { return }
        if self.specs != specs { self.specs = specs }
        if self.gitStatus != gitStatus { self.gitStatus = gitStatus }
    }

    // MARK: Selection & Cross-Tab Navigation

    public func selectProject(_ path: String?, preferredTaskDirToSelect: String? = nil) {
        guard selectedProjectPath != path else { return }
        cancelTasks(for: .selectProject)
        pendingIncremental.clearAll()
        selectedProjectPath = path
        onPersistSelectedProjectPath?(path)
        activeTasks = []
        specs = []
        gitStatus = nil
        selectedTaskId = nil
        runtimeCurrentTaskId = nil
        lastObservedRuntimeTaskId = nil
        selectedSpecPath = nil
        archivedTasks = []
        archivedLoadedForProject = nil
        onResetForProjectChange?()
        refreshSelectedProjectDetails(preferredTaskDirToSelect: preferredTaskDirToSelect)
    }

    public func selectTask(_ id: String?) {
        guard selectedTaskId != id else { return }
        selectedTaskId = id
        resetDocumentState()
        if let firstDoc = selectedTask?.artifacts.documentPaths.first {
            loadDocument(firstDoc)
        }
        refreshSpecsAndGitForSelectedTaskIfNeeded()
    }

    public func selectSpec(_ relativePath: String?) {
        guard selectedSpecPath != relativePath else { return }
        selectedSpecPath = relativePath
    }

    public func openSpecInDocsTab(_ specPath: String) {
        if let match = specs.first(where: { $0.relativePath == specPath || $0.absolutePath == specPath }) {
            selectedSpecPath = match.relativePath
        } else {
            selectedSpecPath = specPath
        }
        specDeepLinkGeneration += 1
        onNavigateDocsTab?(.projectSpecs)
    }

    public func openTaskDocInDocsTab(_ relativePath: String) {
        loadDocument(relativePath)
        onNavigateDocsTab?(.taskDocs)
    }

    /// Routes Markdown links safely in-app so schemeless relative URLs NEVER leak to macOS Finder (`-50` paramErr).
    public func handleMarkdownLink(
        _ url: URL,
        baseFilePath: String?,
        currentTask: TaskSnapshot? = nil,
        onSelectTaskDoc: ((String) -> Void)? = nil
    ) -> Bool {
        if let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
            return false
        }

        let rawString = url.absoluteString
        if rawString.hasPrefix("#") {
            return true
        }

        let rawPath: String
        if url.isFileURL {
            rawPath = url.path
        } else {
            let candidate = url.relativeString.isEmpty ? rawString : url.relativeString
            let withoutFragment = candidate.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? candidate
            let withoutQuery = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFragment
            rawPath = (withoutQuery.removingPercentEncoding ?? withoutQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !rawPath.isEmpty else {
            return true
        }

        var candidates: [String] = []
        func appendCandidate(_ path: String) {
            let norm = ConfigStore.normalizePath(path)
            if !norm.isEmpty && !candidates.contains(norm) {
                candidates.append(norm)
            }
        }

        if rawPath.hasPrefix("/") || rawPath.hasPrefix("~") {
            appendCandidate(rawPath)
        } else {
            if let baseFilePath, !baseFilePath.isEmpty {
                let baseDir = URL(fileURLWithPath: ConfigStore.normalizePath(baseFilePath)).deletingLastPathComponent()
                appendCandidate(baseDir.appendingPathComponent(rawPath).path)
            }
            if let taskDir = currentTask?.taskDirectoryPath, !taskDir.isEmpty {
                appendCandidate(URL(fileURLWithPath: taskDir).appendingPathComponent(rawPath).path)
            }
            if let projectPath = selectedProjectPath, !projectPath.isEmpty {
                appendCandidate(URL(fileURLWithPath: projectPath).appendingPathComponent(rawPath).path)
            }
        }

        for candidate in candidates {
            if let spec = specs.first(where: { ConfigStore.normalizePath($0.absolutePath) == candidate }) {
                openSpecInDocsTab(spec.relativePath)
                return true
            }
        }

        if let task = currentTask {
            let normalizedTaskDir = ConfigStore.normalizePath(task.taskDirectoryPath)
            let prefix = normalizedTaskDir.hasSuffix("/") ? normalizedTaskDir : normalizedTaskDir + "/"
            for candidate in candidates where candidate.hasPrefix(prefix) {
                if FileManager.default.fileExists(atPath: candidate) {
                    let relPath = String(candidate.dropFirst(prefix.count))
                    if let onSelectTaskDoc {
                        onSelectTaskDoc(relPath)
                    } else if task.id == selectedTask?.id {
                        loadDocument(relPath)
                    } else {
                        openInEditor(path: candidate)
                    }
                    return true
                }
            }
        }

        for candidate in candidates {
            if FileManager.default.fileExists(atPath: candidate) {
                openInEditor(path: candidate)
                return true
            }
        }

        let displayName = URL(fileURLWithPath: rawPath).lastPathComponent
        let label = displayName.isEmpty ? rawPath : displayName
        onToast?(l10n().t("Link target not found: \(label)", "未找到链接目标：\(label)"), true)
        return true
    }

    // MARK: Refresh Pipeline (Equality-Guarded, Incremental FSEvents Routing)

    public func refreshAll(forceVersionProbe: Bool = false) {
        cancelTasks(for: .refreshAll)
        projectsCatalogTask?.cancel()
        projectsCatalogTask = nil
        pendingIncremental.clearAll()
        if !isRefreshing { isRefreshing = true }
        let currentProvider = provider
        let roots = getRoots()
        let dynamicProjects = getDynamicProjects()
        let preferredProjectPath = selectedProjectPath
        let shouldLoadHistory = getIsHistoryTabSelected()
        let query = getHistoryQuery()

        refreshTask = Task { [weak self] in
            let (discovered, cliVersion) = await Task.detached(priority: .userInitiated) {
                if forceVersionProbe {
                    TrellisCLIResolver.invalidateVersionCache()
                    ProjectScanner.clearArchiveCache()
                }
                return (
                    currentProvider.discoverProjects(roots, dynamicProjects),
                    currentProvider.resolveCLIVersion()
                )
            }.value
            guard !Task.isCancelled, let self else { return }

            self.onCLIVersionProbed?(cliVersion)
            if self.projects != discovered {
                self.projects = discovered
            }
            let nextProjectPath = WorkspaceSelectionPolicy.resolvedProjectPath(
                scanPreferred: preferredProjectPath,
                livePreferred: self.selectedProjectPath,
                discoveredPaths: discovered.map(\.path)
            )
            if self.selectedProjectPath != nextProjectPath {
                self.selectedProjectPath = nextProjectPath
            }

            let watchedPaths = discovered.map { "\($0.path)/.trellis" }
            self.onWatchedPathsChanged?(watchedPaths)

            let targetProject = self.selectedProjectPath
            let preferredTaskId = self.selectedTaskId
            let (workspace, channels) = await Task.detached(priority: .userInitiated) {
                let workspace = Self.scanProjectWorkspace(
                    provider: currentProvider,
                    projectPath: targetProject,
                    preferredTaskId: preferredTaskId,
                    preferredTaskDirToSelect: nil,
                    shouldLoadHistory: shouldLoadHistory,
                    historyQuery: query
                )
                let channels = currentProvider.scanChannels()
                return (workspace, channels)
            }.value
            guard !Task.isCancelled else { return }

            self.onChannelsScanned?(channels)
            guard self.selectedProjectPath == targetProject else {
                if self.isRefreshing { self.isRefreshing = false }
                return
            }

            self.applyWorkspaceScanResult(
                workspace,
                projectPath: targetProject,
                historyQuery: query,
                preferredTaskDirToSelect: nil
            )
            if self.selectedSpecPath == nil || !self.specs.contains(where: { $0.relativePath == self.selectedSpecPath }) {
                self.selectedSpecPath = self.specs.first?.relativePath
            }

            let candidateDoc: String? = {
                if let current = self.selectedDocPath,
                   let docs = self.selectedTask?.artifacts.documentPaths,
                   docs.contains(current) {
                    return current
                }
                return self.selectedTask?.artifacts.documentPaths.first
            }()
            if let docPath = candidateDoc {
                self.loadDocument(docPath, silentIfSamePath: true)
            } else {
                self.resetDocumentState()
            }

            if self.isRefreshing { self.isRefreshing = false }
        }
    }

    public func refreshSelectedProjectDetails(preferredTaskDirToSelect: String? = nil) {
        cancelTasks(for: .projectDetails)
        pendingIncremental.clearAll()
        let currentProvider = provider
        let targetProject = selectedProjectPath
        let preferredTaskId = selectedTaskId
        let shouldLoadHistory = getIsHistoryTabSelected()
        let query = getHistoryQuery()

        projectDetailTask = Task { [weak self] in
            let workspace = await Task.detached(priority: .userInitiated) {
                Self.scanProjectWorkspace(
                    provider: currentProvider,
                    projectPath: targetProject,
                    preferredTaskId: preferredTaskId,
                    preferredTaskDirToSelect: preferredTaskDirToSelect,
                    shouldLoadHistory: shouldLoadHistory,
                    historyQuery: query
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.selectedProjectPath == targetProject else { return }

            self.applyWorkspaceScanResult(
                workspace,
                projectPath: targetProject,
                historyQuery: query,
                preferredTaskDirToSelect: preferredTaskDirToSelect
            )
            self.selectedSpecPath = self.specs.first?.relativePath
            if let doc = self.selectedTask?.artifacts.documentPaths.first {
                self.loadDocument(doc)
            } else {
                self.resetDocumentState()
            }
        }
    }

    func applyWorkspaceScanResult(
        _ workspace: ProjectWorkspaceScanResult,
        projectPath: String?,
        historyQuery: String,
        preferredTaskDirToSelect: String? = nil
    ) {
        if activeTasks != workspace.activeTasks { activeTasks = workspace.activeTasks }
        if archivedTasks != workspace.archivedTasks { archivedTasks = workspace.archivedTasks }
        archivedLoadedForProject = projectPath
        if specs != workspace.specs { specs = workspace.specs }
        if gitStatus != workspace.gitStatus { gitStatus = workspace.gitStatus }

        if let journals = workspace.journals,
           let memory = workspace.memorySessions {
            onHistorySnapshotLoaded?(journals, memory, historyQuery, projectPath)
        } else {
            onMarkHistoryDirty?()
        }

        let runtimeTaskId = workspace.runtimeTaskId
        let previousRuntimeTaskId = lastObservedRuntimeTaskId
        if runtimeCurrentTaskId != runtimeTaskId {
            runtimeCurrentTaskId = runtimeTaskId
        }
        lastObservedRuntimeTaskId = runtimeTaskId

        let availableIds = activeTasks.map(\.id)
        let preferredDirMatchId = preferredTaskDirToSelect.flatMap { target in
            activeTasks.first(where: { $0.dir == target || $0.record.id == target })?.id
        }
        let runtimeChanged = runtimeTaskId != nil && runtimeTaskId != previousRuntimeTaskId
        if let preferredDirMatchId {
            selectedTaskId = preferredDirMatchId
        } else if getAutoFollowFocus(), !getIsExpanded(), runtimeChanged, let runtimeTaskId, availableIds.contains(runtimeTaskId) {
            selectedTaskId = runtimeTaskId
        } else {
            selectedTaskId = WorkspaceSelectionPolicy.resolvedTaskId(
                preferred: selectedTaskId,
                currentTaskId: runtimeTaskId,
                availableIds: availableIds
            )
        }
        if selectedTask?.existingWorktreePath != workspace.scannedWorktreePath {
            refreshSpecsAndGitForSelectedTaskIfNeeded()
        }
    }

    private nonisolated static func scanProjectWorkspace(
        provider: HUDDataProvider,
        projectPath: String?,
        preferredTaskId: String?,
        preferredTaskDirToSelect: String?,
        shouldLoadHistory: Bool,
        historyQuery: String
    ) -> ProjectWorkspaceScanResult {
        let rawActive = projectPath.map { provider.scanActiveTasks($0) } ?? []
        let runtimeTaskDir = projectPath.flatMap { ProjectScanner.resolveCurrentTaskDir(projectPath: $0) }
        let runtimeTaskId = runtimeTaskDir.flatMap { dirName in
            rawActive.first(where: { $0.dir == dirName || $0.record.id == dirName })?.id
        }
        let explicitTaskId = preferredTaskDirToSelect.flatMap { target in
            rawActive.first(where: { $0.dir == target || $0.record.id == target })?.id
        }
        let resolvedTaskId = explicitTaskId ?? WorkspaceSelectionPolicy.resolvedTaskId(
            preferred: preferredTaskId,
            currentTaskId: runtimeTaskId,
            availableIds: rawActive.map(\.id)
        )
        let preferredGitPath = resolvedTaskId
            .flatMap { id in rawActive.first(where: { $0.id == id }) }?
            .existingWorktreePath
        let specRefs = rawActive.flatMap(\.artifacts.specRefs)
        let specsAndGit = projectPath.map {
            provider.scanSpecsAndGit($0, preferredGitPath, specRefs)
        } ?? ([], nil)
        let gitEnriched = projectPath.map {
            ProjectScanner.enrichTasksWithGit(rawActive, gitStatus: specsAndGit.1, projectPath: $0)
        } ?? rawActive
        let archived = projectPath.map { provider.scanArchivedTasks($0) } ?? []
        let active = TaskHierarchy.applyHierarchySignals(to: gitEnriched, archivedTasks: archived)
        let journals = shouldLoadHistory ? (projectPath.map { provider.scanJournals($0) } ?? []) : nil
        let memory = shouldLoadHistory ? provider.searchMemory(historyQuery, projectPath) : nil
        return ProjectWorkspaceScanResult(
            activeTasks: active,
            archivedTasks: archived,
            specs: specsAndGit.0,
            gitStatus: specsAndGit.1,
            scannedWorktreePath: preferredGitPath,
            runtimeTaskId: runtimeTaskId,
            journals: journals,
            memorySessions: memory
        )
    }

    public func refreshRuntimeSessionsOnly() {
        guard let targetProject = selectedProjectPath else { return }
        cancelTasks(for: .runtimeSessionsOnly)

        runtimeSessionTask = Task { [weak self] in
            let (runtimeTaskDir, sessionsByTask) = await Task.detached(priority: .userInitiated) {
                (
                    ProjectScanner.resolveCurrentTaskDir(projectPath: targetProject),
                    ProjectScanner.scanRuntimeSessions(projectPath: targetProject)
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.selectedProjectPath == targetProject else { return }

            let updatedTasks = self.activeTasks.map { task in
                var copy = task
                let dirName = (task.dir as NSString).lastPathComponent
                let nextSessions = task.archived
                    ? []
                    : (sessionsByTask[dirName] ?? sessionsByTask[task.record.id] ?? [])
                copy.activeSessionIds = nextSessions
                return copy
            }
            if self.activeTasks != updatedTasks {
                self.activeTasks = updatedTasks
            }

            let runtimeTaskId = runtimeTaskDir.flatMap { dirName in
                self.activeTasks.first(where: { $0.dir == dirName || $0.record.id == dirName })?.id
            }
            let previousRuntimeTaskId = self.lastObservedRuntimeTaskId
            if self.runtimeCurrentTaskId != runtimeTaskId {
                self.runtimeCurrentTaskId = runtimeTaskId
            }
            self.lastObservedRuntimeTaskId = runtimeTaskId

            let previousWorktree = self.selectedTask?.existingWorktreePath
            let availableIds = self.activeTasks.map(\.id)
            let runtimeChanged = runtimeTaskId != nil && runtimeTaskId != previousRuntimeTaskId
            if self.getAutoFollowFocus(), !self.getIsExpanded(), runtimeChanged, let runtimeTaskId, availableIds.contains(runtimeTaskId) {
                self.selectedTaskId = runtimeTaskId
            } else {
                self.selectedTaskId = WorkspaceSelectionPolicy.resolvedTaskId(
                    preferred: self.selectedTaskId,
                    currentTaskId: runtimeTaskId,
                    availableIds: availableIds
                )
            }
            if self.selectedTask?.existingWorktreePath != previousWorktree {
                self.refreshSpecsAndGitForSelectedTaskIfNeeded()
            }
        }
    }

    public func refreshSelectedProjectIncremental(
        refreshActiveTasks: Bool,
        refreshArchivedTasks: Bool,
        refreshSpecsAndGit: Bool,
        markHistoryDirty: Bool,
        refreshHistory shouldRefreshHistory: Bool
    ) {
        guard let targetProject = selectedProjectPath else { return }
        let incoming = WorkspaceRefreshPlan(
            refreshActiveTasks: refreshActiveTasks,
            refreshArchivedTasks: refreshArchivedTasks,
            refreshSpecsAndGit: refreshSpecsAndGit,
            markHistoryDirty: markHistoryDirty,
            refreshHistory: shouldRefreshHistory
        )
        pendingIncremental.enqueue(incoming)
        let merged = pendingIncremental.plan
        cancelTasks(for: .incremental(merged))

        let currentProvider = provider
        let preferredTaskId = selectedTaskId
        let shouldScanArchive = merged.refreshArchivedTasks || archivedLoadedForProject != targetProject
        let cachedArchived = archivedTasks
        let existingSpecs = specs
        let existingGit = gitStatus

        incrementalWorkspaceTask = Task { [weak self] in
            if merged.refreshActiveTasks {
                let result = await Task.detached(priority: .userInitiated) {
                    let rawActive = currentProvider.scanActiveTasks(targetProject)
                    let runtimeTaskDir = ProjectScanner.resolveCurrentTaskDir(projectPath: targetProject)
                    let runtimeTaskId = runtimeTaskDir.flatMap { dirName in
                        rawActive.first(where: { $0.dir == dirName || $0.record.id == dirName })?.id
                    }
                    let resolvedTaskId = WorkspaceSelectionPolicy.resolvedTaskId(
                        preferred: preferredTaskId,
                        currentTaskId: runtimeTaskId,
                        availableIds: rawActive.map(\.id)
                    )
                    let preferredGitPath = resolvedTaskId
                        .flatMap { id in rawActive.first(where: { $0.id == id }) }?
                        .existingWorktreePath
                    let specRefs = rawActive.flatMap(\.artifacts.specRefs)
                    let specsAndGit = merged.refreshSpecsAndGit
                        ? currentProvider.scanSpecsAndGit(targetProject, preferredGitPath, specRefs)
                        : (existingSpecs, existingGit)
                    let gitEnriched = ProjectScanner.enrichTasksWithGit(
                        rawActive,
                        gitStatus: specsAndGit.1,
                        projectPath: targetProject
                    )
                    let archived = shouldScanArchive
                        ? currentProvider.scanArchivedTasks(targetProject)
                        : cachedArchived
                    let active = TaskHierarchy.applyHierarchySignals(to: gitEnriched, archivedTasks: archived)
                    return (
                        active: active,
                        archived: archived,
                        specs: specsAndGit.0,
                        gitStatus: specsAndGit.1,
                        scannedWorktreePath: preferredGitPath,
                        runtimeTaskId: runtimeTaskId
                    )
                }.value
                guard !Task.isCancelled, let self else { return }
                guard self.selectedProjectPath == targetProject else { return }

                if self.activeTasks != result.active { self.activeTasks = result.active }
                if shouldScanArchive {
                    if self.archivedTasks != result.archived { self.archivedTasks = result.archived }
                    self.archivedLoadedForProject = targetProject
                }
                if merged.refreshSpecsAndGit {
                    if self.specs != result.specs { self.specs = result.specs }
                    if self.gitStatus != result.gitStatus { self.gitStatus = result.gitStatus }
                }

                let runtimeTaskId = result.runtimeTaskId
                let previousRuntimeTaskId = self.lastObservedRuntimeTaskId
                if self.runtimeCurrentTaskId != runtimeTaskId {
                    self.runtimeCurrentTaskId = runtimeTaskId
                }
                self.lastObservedRuntimeTaskId = runtimeTaskId

                let availableIds = self.activeTasks.map(\.id)
                let runtimeChanged = runtimeTaskId != nil && runtimeTaskId != previousRuntimeTaskId
                if self.getAutoFollowFocus(), !self.getIsExpanded(), runtimeChanged, let runtimeTaskId, availableIds.contains(runtimeTaskId) {
                    self.selectedTaskId = runtimeTaskId
                } else {
                    self.selectedTaskId = WorkspaceSelectionPolicy.resolvedTaskId(
                        preferred: self.selectedTaskId,
                        currentTaskId: runtimeTaskId,
                        availableIds: availableIds
                    )
                }

                if self.selectedSpecPath == nil || !self.specs.contains(where: { $0.relativePath == self.selectedSpecPath }) {
                    self.selectedSpecPath = self.specs.first?.relativePath
                }
                let candidateDoc: String? = {
                    if let current = self.selectedDocPath,
                       let docs = self.selectedTask?.artifacts.documentPaths,
                       docs.contains(current) {
                        return current
                    }
                    return self.selectedTask?.artifacts.documentPaths.first
                }()
                if let docPath = candidateDoc {
                    self.loadDocument(docPath, silentIfSamePath: true)
                } else {
                    self.resetDocumentState()
                }
                if self.selectedTask?.existingWorktreePath != result.scannedWorktreePath {
                    self.refreshSpecsAndGitForSelectedTaskIfNeeded()
                }
                self.patchSelectedProjectSummary(projectPath: targetProject)
            } else {
                if merged.refreshArchivedTasks {
                    let archived = await Task.detached(priority: .userInitiated) {
                        currentProvider.scanArchivedTasks(targetProject)
                    }.value
                    guard !Task.isCancelled, let self else { return }
                    guard self.selectedProjectPath == targetProject else { return }

                    if self.archivedTasks != archived { self.archivedTasks = archived }
                    self.archivedLoadedForProject = targetProject
                    let reconciled = TaskHierarchy.applyHierarchySignals(
                        to: self.activeTasks,
                        archivedTasks: archived
                    )
                    if self.activeTasks != reconciled { self.activeTasks = reconciled }
                    self.patchSelectedProjectSummary(projectPath: targetProject)
                }
                guard !Task.isCancelled, let self else { return }
                if merged.refreshSpecsAndGit {
                    self.refreshSpecsAndGitForSelectedTask(force: true)
                }
            }

            guard !Task.isCancelled, let self else { return }
            let finished = self.pendingIncremental.takeSelectedProjectPlan() ?? merged
            if finished.markHistoryDirty {
                self.onMarkHistoryDirty?()
                if finished.refreshHistory {
                    self.onRefreshHistory?(self.selectedProjectPath)
                }
            }
        }
    }

    private func patchSelectedProjectSummary(projectPath: String) {
        let normalizedTarget = ConfigStore.normalizePath(projectPath)
        guard let idx = projects.firstIndex(where: { ConfigStore.normalizePath($0.path) == normalizedTarget }) else {
            return
        }
        var updated = projects[idx]
        updated.activeTaskCount = activeTasks.count
        if archivedLoadedForProject == projectPath {
            updated.archivedTaskCount = archivedTasks.count
        }
        updated.lastActivity = activeTasks.map(\.mtime).max()
        if projects[idx] != updated {
            var nextProjects = projects
            nextProjects[idx] = updated
            projects = nextProjects
        }
    }

    public func refreshProjectsCatalog() {
        projectsCatalogTask?.cancel()
        let currentProvider = provider
        let roots = getRoots()
        let dynamicProjects = getDynamicProjects()
        projectsCatalogTask = Task { [weak self] in
            let discovered = await Task.detached(priority: .utility) {
                currentProvider.discoverProjects(roots, dynamicProjects)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.projectsCatalogTask = nil
            if self.projects != discovered {
                self.projects = discovered
            }
            self.onWatchedPathsChanged?(discovered.map { "\($0.path)/.trellis" })
        }
    }

    public func refreshSidebarProjects(paths: Set<String>) {
        guard !paths.isEmpty else { return }
        pendingIncremental.enqueue(WorkspaceRefreshPlan(refreshSidebarProjectPaths: paths))
        let existingByPath = Dictionary(
            uniqueKeysWithValues: projects.map { (ConfigStore.normalizePath($0.path), $0) }
        )
        let targetPaths = pendingIncremental.plan.refreshSidebarProjectPaths
            .map { ConfigStore.normalizePath($0) }
            .filter { existingByPath[$0] != nil }
        guard !targetPaths.isEmpty else {
            _ = pendingIncremental.takeSidebarPaths()
            return
        }

        cancelTasks(for: .sidebarOnly)
        sidebarRefreshTask = Task { [weak self] in
            let updatedInfos = await Task.detached(priority: .utility) {
                var infos: [String: ProjectInfo] = [:]
                for path in targetPaths {
                    infos[path] = ProjectScanner.scanProjectInfo(projectPath: path)
                }
                return infos
            }.value
            guard !Task.isCancelled, let self else { return }
            _ = self.pendingIncremental.takeSidebarPaths()

            var nextProjects = self.projects
            var changed = false
            for idx in nextProjects.indices {
                let key = ConfigStore.normalizePath(nextProjects[idx].path)
                if let info = updatedInfos[key], nextProjects[idx] != info {
                    nextProjects[idx] = info
                    changed = true
                }
            }
            if changed {
                self.projects = nextProjects
            }
        }
    }

    public func refreshSpecsAndGitForSelectedTaskIfNeeded() {
        refreshSpecsAndGitForSelectedTask(force: false)
    }

    public func refreshSpecsAndGitForSelectedTask(force: Bool) {
        guard let targetProject = selectedProjectPath else { return }
        let desiredWorktree = selectedTask?.existingWorktreePath
        let desiredGitDir = desiredWorktree ?? ConfigStore.normalizePath(targetProject)
        cancelTasks(for: .specsAndGit)
        if !force, let current = gitStatus, current.projectPath == desiredGitDir {
            return
        }

        let currentProvider = provider
        let targetTaskId = selectedTask?.id
        let specRefs = activeTasks.flatMap(\.artifacts.specRefs)
        gitRefreshTask = Task { [weak self] in
            let specsAndGit = await Task.detached(priority: .userInitiated) {
                currentProvider.scanSpecsAndGit(targetProject, desiredWorktree, specRefs)
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.selectedProjectPath == targetProject, self.selectedTask?.id == targetTaskId else {
                return
            }
            if self.specs != specsAndGit.0 { self.specs = specsAndGit.0 }
            if self.gitStatus != specsAndGit.1 { self.gitStatus = specsAndGit.1 }
        }
    }

    // MARK: Documents & Editor Actions

    public func loadDocument(_ relativePath: String, silentIfSamePath: Bool = false) {
        docLoadTask?.cancel()
        docLoadTask = nil
        let taskDir = selectedTaskDirectoryPath
        guard let generation = documentLoader.beginLoad(
            path: relativePath,
            taskDir: taskDir,
            silentIfSamePath: silentIfSamePath
        ), let taskDir else {
            return
        }
        let currentProvider = provider
        docLoadTask = Task { [weak self] in
            let content = await Task.detached(priority: .userInitiated) {
                currentProvider.loadDocument(taskDir, relativePath)
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.selectedTaskDirectoryPath == taskDir else { return }
            self.documentLoader.completeLoad(
                generation: generation,
                path: relativePath,
                taskDir: taskDir,
                content: content
            )
            self.docLoadTask = nil
        }
    }

    public func loadDocument(for task: TaskSnapshot, relativePath: String) async -> String {
        let currentProvider = provider
        let taskDir = task.taskDirectoryPath
        let content = await Task.detached(priority: .userInitiated) {
            currentProvider.loadDocument(taskDir, relativePath)
        }.value
        return content ?? ""
    }

    public func reloadCurrentDocument() {
        guard let docPath = selectedDocPath else { return }
        loadDocument(docPath, silentIfSamePath: false)
    }

    public func openDocumentInEditor(_ relativePath: String) {
        guard let taskDir = selectedTaskDirectoryPath else { return }
        let fullPath = URL(fileURLWithPath: taskDir).appendingPathComponent(relativePath).path
        openInEditor(path: fullPath)
    }

    public func openDocumentInEditor(for task: TaskSnapshot, relativePath: String) {
        let fullPath = URL(fileURLWithPath: task.taskDirectoryPath).appendingPathComponent(relativePath).path
        openInEditor(path: fullPath)
    }

    public func openSpecInEditor(_ spec: SpecDocument) {
        openInEditor(path: spec.absolutePath)
    }

    public func openInEditor(path: String) {
        let url = URL(fileURLWithPath: path)
        if !NSWorkspace.shared.open(url) {
            onToast?(l10n().t("Could not open \(url.lastPathComponent)", "无法打开 \(url.lastPathComponent)"), true)
        }
    }

    public func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
