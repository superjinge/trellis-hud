import AppKit
import Foundation
import Observation
import TrellisCore

// MARK: - HUDStore (Root Coordinator)

@Observable
@MainActor
public final class HUDStore {
    // MARK: Domain Sub-Stores

    public let workspace: HUDWorkspaceStore
    public let history: HUDHistoryStore
    public let upgrade: HUDUpgradeStore
    public let runtime: HUDRuntimeStore

    // MARK: Presentation & Window State

    public var config: HUDConfig
    public private(set) var presentationState: PresentationState
    public private(set) var mutationState = ProjectScopedMutationState()
    public var showActionOutput: Bool = false
    public private(set) var lastActionGeneration: Int = 0
    public var isAnyMutationRunning: Bool { mutationState.active != .idle }

    public var isExpanded: Bool {
        get { presentationState.isExpanded }
        set { dispatchPresentation(newValue ? .expandRequested : .collapseRequested) }
    }
    public var isHovered: Bool {
        get { presentationState.isHovered }
        set { dispatchPresentation(.hoverChanged(newValue)) }
    }
    public var isSettingsOpen: Bool {
        get { presentationState.isSettingsOpen }
        set {
            if newValue {
                dispatchPresentation(.setOverlay(.settings))
            } else if presentationState.activeOverlay == .settings {
                dispatchPresentation(.setOverlay(nil))
            }
        }
    }
    public var selectedTab: WorkbenchTab = .flow
    public var docsSubMode: DocsSubMode = .taskDocs
    public var pendingHistoryTaskSelectionId: String? = nil
    public var showMenuBarIcon: Bool
    public var launchAtLoginStatus: LaunchAtLoginStatus
    public var isUpdatingLaunchAtLogin: Bool = false
    public var workbenchSize: CGSize
    public var notchEarWidth: Double

    public var launchAtLogin: Bool { launchAtLoginStatus.isEnabled }
    public var language: AppLanguage { config.language }
    public var l10n: L10n { L10n(language: config.language) }
    public var presentationMode: PresentationMode { config.presentationMode }
    public var edgeAnchor: EdgeAnchor { config.edgeAnchor }
    public var edgeVerticalRatio: Double { config.edgeVerticalRatio }
    public var autoFollowFocus: Bool { config.autoFollowFocus }
    public var watchedRoots: [String] { config.roots }

    // MARK: Hooks, Actions & UI Feedback

    public var hookStatuses: [AgentHookStatusInfo] = []
    public var updatingHookAgent: AgentKind?
    public var runningAction: ActionKind?
    public var lastActionResult: ActionResult?
    public var statusToast: StatusToast?

    // MARK: App Shell Callbacks (wired by AppDelegate / HUDPanelController)

    public var onPresentationEffects: (([PresentationEffect]) -> Void)?
    public var onPresentationModeChanged: ((PresentationMode) -> Void)?
    public var onExpansionChanged: ((Bool) -> Void)?
    public var onEdgeAnchorChanged: ((EdgeAnchor) -> Void)?
    public var onNotchLayoutChanged: (() -> Void)?
    public var onMenuBarVisibilityChanged: ((Bool) -> Void)?
    public var onLaunchAtLoginChanged: ((LaunchAtLoginStatus) -> Void)?
    public var onLanguageChanged: ((L10n) -> Void)?
    public var onWatchedPathsChanged: (([String]) -> Void)?
    public var onAttentionAlert: ((AgentSessionState) -> Void)?
    public var onJumpToTerminal: ((AgentKind?, String?) -> Void)?
    public var onModalPresentationChanged: ((Bool) -> Void)?

    // MARK: Internal State

    private let provider: HUDDataProvider
    private var toastQueue = ToastQueueState()
    private var toastDismissTask: Task<Void, Never>?
    private var launchAtLoginRefreshTask: Task<Void, Never>?
    private var hookStatusRefreshTask: Task<Void, Never>?

    private static let showMenuBarIconDefaultsKey = "trellisHUD.showMenuBarIcon"
    private static let workbenchWidthDefaultsKey = "trellisHUD.workbenchWidth"
    private static let workbenchHeightDefaultsKey = "trellisHUD.workbenchHeight"
    private static let notchEarWidthDefaultsKey = "trellisHUD.notchEarWidth"

    // MARK: Init

    public init(provider: HUDDataProvider = .live()) {
        self.provider = provider
        let loaded = provider.loadConfig()
        self.config = loaded
        self.presentationState = PresentationState(presentationMode: loaded.presentationMode)
        self.workspace = HUDWorkspaceStore(provider: provider, initialProjectPath: loaded.selectedProjectPath)
        self.history = HUDHistoryStore(provider: provider)
        self.upgrade = HUDUpgradeStore(provider: provider)
        self.runtime = HUDRuntimeStore(provider: provider)
        let bundleSupported = (Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            && Bundle.main.bundlePath.hasSuffix(".app")
            && (Bundle.main.executablePath.map { FileManager.default.isExecutableFile(atPath: $0) } ?? false)
        self.launchAtLoginStatus = LaunchAtLoginStatus(isSupported: bundleSupported, isEnabled: loaded.launchAtLogin)

        if UserDefaults.standard.object(forKey: Self.showMenuBarIconDefaultsKey) != nil {
            self.showMenuBarIcon = UserDefaults.standard.bool(forKey: Self.showMenuBarIconDefaultsKey)
        } else {
            self.showMenuBarIcon = true
        }
        let savedW = UserDefaults.standard.double(forKey: Self.workbenchWidthDefaultsKey)
        let savedH = UserDefaults.standard.double(forKey: Self.workbenchHeightDefaultsKey)
        self.workbenchSize = CGSize(
            width: savedW >= 640 ? savedW : 840,
            height: savedH >= 420 ? savedH : 580
        )
        if UserDefaults.standard.object(forKey: Self.notchEarWidthDefaultsKey) != nil {
            self.notchEarWidth = Double(
                ScreenGeometry.clampNotchEarWidth(
                    CGFloat(UserDefaults.standard.double(forKey: Self.notchEarWidthDefaultsKey))
                )
            )
        } else {
            self.notchEarWidth = Double(ScreenGeometry.defaultNotchEarWidth)
        }

        wireSubStoreCallbacks()
        // Hook statuses are loaded asynchronously on launch / Settings open to keep init non-blocking.
    }

    private func wireSubStoreCallbacks() {
        history.getSelectedProjectPath = { [weak self] in self?.workspace.selectedProjectPath }
        history.onArchivedTasksLoaded = { [weak self] projectPath, tasks in
            self?.workspace.applyArchivedTasks(for: projectPath, tasks: tasks)
        }

        workspace.l10n = { [weak self] in self?.l10n ?? L10n(language: .system) }
        workspace.getRoots = { [weak self] in self?.config.roots ?? [] }
        workspace.getDynamicProjects = { [weak self] in self?.config.dynamicProjects ?? [] }
        workspace.getAutoFollowFocus = { [weak self] in self?.config.autoFollowFocus ?? false }
        workspace.getIsExpanded = { [weak self] in self?.isExpanded ?? false }
        workspace.getIsHistoryTabSelected = { [weak self] in self?.selectedTab == .history }
        workspace.getHistoryQuery = { [weak self] in self?.history.historyQuery ?? "" }
        workspace.onPersistSelectedProjectPath = { [weak self] path in
            guard let self else { return }
            self.config.selectedProjectPath = path
            self.persistConfig()
        }
        workspace.onWatchedPathsChanged = { [weak self] paths in
            self?.onWatchedPathsChanged?(paths)
        }
        workspace.onCLIVersionProbed = { [weak self] version in
            guard let self, self.upgrade.installedCLIVersion != version else { return }
            self.upgrade.installedCLIVersion = version
        }
        workspace.onChannelsScanned = { [weak self] channels in
            self?.runtime.applyChannels(channels, ensureSelection: true)
        }
        workspace.onHistorySnapshotLoaded = { [weak self] journals, memory, query, projectPath in
            self?.history.applyLoadedSnapshot(
                journals: journals,
                memorySessions: memory,
                query: query,
                projectPath: projectPath
            )
        }
        workspace.onMarkHistoryDirty = { [weak self] in
            self?.history.markDirty()
        }
        workspace.onRefreshHistory = { [weak self] projectPath in
            self?.history.refreshHistory(for: projectPath)
        }
        workspace.onResetForProjectChange = { [weak self] in
            guard let self else { return }
            self.upgrade.resetForProjectChange()
            self.history.resetForProjectChange()
            self.lastActionResult = nil
            self.showActionOutput = false
        }
        workspace.onNavigateDocsTab = { [weak self] mode in
            guard let self else { return }
            self.docsSubMode = mode
            self.selectedTab = .docsSpecs
        }
        workspace.onToast = { [weak self] message, isError in
            self?.showToast(message, isError: isError)
        }

        upgrade.l10n = { [weak self] in self?.l10n ?? L10n(language: .system) }
        upgrade.onToast = { [weak self] message, isError in
            self?.showToast(message, isError: isError)
        }
        upgrade.onRefreshAll = { [weak self] forceVersionProbe in
            self?.refreshAll(forceVersionProbe: forceVersionProbe)
        }
        upgrade.onSpecsAndGitUpdated = { [weak self] projectPath, gitPath, specs, gitStatus in
            self?.workspace.applySpecsAndGitIfCurrent(
                projectPath: projectPath,
                gitPath: gitPath,
                specs: specs,
                gitStatus: gitStatus
            )
        }
        upgrade.onSpecsReplaced = { [weak self] freshSpecs in
            guard let self, self.workspace.specs != freshSpecs else { return }
            self.workspace.specs = freshSpecs
        }
        upgrade.beginMutation = { [weak self] request in
            self?.mutationState.begin(request)
        }
        upgrade.finishMutation = { [weak self] generation in
            _ = self?.mutationState.finish(generation: generation)
        }
        upgrade.onCloseUpgradePopover = { [weak self] in
            guard let self, self.presentationState.activeOverlay == .upgrade else { return }
            self.dispatchPresentation(.setOverlay(nil))
        }
        upgrade.onToggleUpgradePopover = { [weak self] in
            guard let self else { return }
            self.dispatchPresentation(.setOverlay(self.presentationState.isUpgradePopoverOpen ? nil : .upgrade))
        }
        upgrade.getProjects = { [weak self] in self?.workspace.projects ?? [] }
        upgrade.getSelectedProject = { [weak self] in self?.workspace.selectedProject }
        upgrade.getSelectedTaskWorktreePath = { [weak self] in self?.workspace.selectedTask?.existingWorktreePath }
        upgrade.getActiveSpecRefs = { [weak self] in self?.workspace.activeTasks.flatMap(\.artifacts.specRefs) ?? [] }
        upgrade.getCurrentSpecs = { [weak self] in self?.workspace.specs ?? [] }
        upgrade.getCurrentGitStatus = { [weak self] in self?.workspace.gitStatus }
    }

    // MARK: Forwarded Sub-Store State (Preserves 100% View & Test Compatibility)

    public var projects: [ProjectInfo] {
        get { workspace.projects }
        set { workspace.projects = newValue }
    }
    public var selectedProjectPath: String? {
        get { workspace.selectedProjectPath }
        set { workspace.selectedProjectPath = newValue }
    }
    public var activeTasks: [TaskSnapshot] {
        get { workspace.activeTasks }
        set { workspace.activeTasks = newValue }
    }
    public var archivedTasks: [TaskSnapshot] {
        get { workspace.archivedTasks }
        set { workspace.archivedTasks = newValue }
    }
    public var selectedTaskId: String? {
        get { workspace.selectedTaskId }
        set { workspace.selectedTaskId = newValue }
    }
    public var runtimeCurrentTaskId: String? {
        get { workspace.runtimeCurrentTaskId }
        set { workspace.runtimeCurrentTaskId = newValue }
    }
    public var specs: [SpecDocument] {
        get { workspace.specs }
        set { workspace.specs = newValue }
    }
    public var gitStatus: GitStatusSnapshot? {
        get { workspace.gitStatus }
        set { workspace.gitStatus = newValue }
    }
    public var selectedDocPath: String? {
        get { workspace.selectedDocPath }
        set { workspace.selectedDocPath = newValue }
    }
    public var selectedDocContent: String {
        get { workspace.selectedDocContent }
        set { workspace.selectedDocContent = newValue }
    }
    public var isLoadingDoc: Bool {
        get { workspace.isLoadingDoc }
        set { workspace.isLoadingDoc = newValue }
    }
    public var selectedSpecPath: String? {
        get { workspace.selectedSpecPath }
        set { workspace.selectedSpecPath = newValue }
    }
    public var isRefreshing: Bool {
        get { workspace.isRefreshing }
        set { workspace.isRefreshing = newValue }
    }

    public var journals: [WorkspaceJournal] {
        get { history.journals }
        set { history.journals = newValue }
    }
    public var memorySessions: [MemorySessionItem] {
        get { history.memorySessions }
        set { history.memorySessions = newValue }
    }
    public var historyQuery: String {
        get { history.historyQuery }
        set { history.historyQuery = newValue }
    }
    public var completedMemoryQuery: String {
        get { history.completedMemoryQuery }
        set { history.completedMemoryQuery = newValue }
    }
    public var isLoadingHistory: Bool {
        get { history.isLoadingHistory }
        set { history.isLoadingHistory = newValue }
    }

    public var focusSnapshot: FocusSnapshot {
        get { runtime.focusSnapshot }
        set { runtime.focusSnapshot = newValue }
    }
    public var activeSessions: [AgentSessionState] {
        get { runtime.activeSessions }
        set { runtime.activeSessions = newValue }
    }
    public var recentActivities: [ActivityEntry] {
        get { runtime.recentActivities }
        set { runtime.recentActivities = newValue }
    }
    public var channels: [ChannelInfo] {
        get { runtime.channels }
        set { runtime.channels = newValue }
    }
    public var selectedChannelId: String? {
        get { runtime.selectedChannelId }
        set { runtime.selectedChannelId = newValue }
    }

    public var installedCLIVersion: String? {
        get { upgrade.installedCLIVersion }
        set { upgrade.installedCLIVersion = newValue }
    }
    public var isUpgradePopoverOpen: Bool {
        get { presentationState.isUpgradePopoverOpen }
        set {
            if newValue {
                dispatchPresentation(.setOverlay(.upgrade))
            } else if presentationState.activeOverlay == .upgrade {
                dispatchPresentation(.setOverlay(nil))
            }
        }
    }
    public var upgradePopoverMode: UpgradePopoverMode {
        get { upgrade.upgradePopoverMode }
        set { upgrade.upgradePopoverMode = newValue }
    }
    public var isRunningUpgradeAction: Bool {
        get { upgrade.isRunningUpgradeAction }
        set { upgrade.isRunningUpgradeAction = newValue }
    }
    public var upgradeActionResult: ActionResult? {
        get { upgrade.upgradeActionResult }
        set { upgrade.upgradeActionResult = newValue }
    }
    public var batchExcludedProjectPaths: Set<String> {
        get { upgrade.batchExcludedProjectPaths }
        set { upgrade.batchExcludedProjectPaths = newValue }
    }
    public var batchUpdateItems: [BatchProjectUpdateItem] {
        get { upgrade.batchUpdateItems }
        set { upgrade.batchUpdateItems = newValue }
    }
    public var isRunningBatchUpgrade: Bool {
        get { upgrade.isRunningBatchUpgrade }
        set { upgrade.isRunningBatchUpgrade = newValue }
    }
    public var inspectedBatchProjectPath: String? {
        get { upgrade.inspectedBatchProjectPath }
        set { upgrade.inspectedBatchProjectPath = newValue }
    }
    public var isRunningSpecCheck: Bool {
        get { upgrade.isRunningSpecCheck }
        set { upgrade.isRunningSpecCheck = newValue }
    }
    public var specCheckResult: ActionResult? {
        get { upgrade.specCheckResult }
        set { upgrade.specCheckResult = newValue }
    }

    // MARK: Derived Properties for UI

    public var selectedProject: ProjectInfo? { workspace.selectedProject }
    public var selectedTask: TaskSnapshot? { workspace.selectedTask }
    public var allProjectTasks: [TaskSnapshot] { workspace.allProjectTasks }
    public var selectedSpec: SpecDocument? { workspace.selectedSpec }
    public var oversizedSpecCount: Int { workspace.oversizedSpecCount }
    public var softOversizedSpecCount: Int { workspace.softOversizedSpecCount }
    public var uncoveredModifiedFiles: [String] { workspace.uncoveredModifiedFiles }
    public var selectedTaskDirectoryPath: String? { workspace.selectedTaskDirectoryPath }
    public func specsForModifiedFile(_ relativePath: String) -> [SpecDocument] {
        workspace.specsForModifiedFile(relativePath)
    }

    public func versionDrift(for project: ProjectInfo) -> TrellisVersionDrift { upgrade.versionDrift(for: project) }
    public var selectedProjectVersionDrift: TrellisVersionDrift { upgrade.selectedProjectVersionDrift }
    public var selectedProjectNeedsUpdate: Bool { upgrade.selectedProjectNeedsUpdate }
    public var outdatedProjects: [ProjectInfo] { upgrade.outdatedProjects }
    public var hasAnyOutdatedProjects: Bool { upgrade.hasAnyOutdatedProjects }
    public var selectedBatchProjects: [ProjectInfo] { upgrade.selectedBatchProjects }
    public var batchConflictItems: [BatchProjectUpdateItem] { upgrade.batchConflictItems }
    public var upgradeConflictPaths: [String] { upgrade.upgradeConflictPaths }
    public var upgradeCreatedNewPaths: [String] { upgrade.upgradeCreatedNewPaths }

    public var selectedChannel: ChannelInfo? { runtime.selectedChannel }
    public var attentionSessions: [AgentSessionState] { runtime.attentionSessions }
    public var attentionCount: Int { runtime.attentionCount }
    public var activeChannelWorkerCount: Int {
        runtime.liveChannelWorkerCount(projectPath: selectedProject?.path)
    }
    public var ghostChannelWorkerCount: Int {
        runtime.ghostChannelWorkerCount(projectPath: selectedProject?.path)
    }
    public var activeAgentCount: Int {
        runtime.activeAgentCount + activeChannelWorkerCount
    }

    public var globalStatus: RuntimeStatus {
        if let top = activeSessions.max(by: { lhs, rhs in
            if lhs.status.priorityRank != rhs.status.priorityRank {
                return lhs.status.priorityRank < rhs.status.priorityRank
            }
            return lhs.updatedAt < rhs.updatedAt
        }) {
            return top.status
        }
        if activeChannelWorkerCount > 0 {
            return .working
        }
        if let task = selectedTask {
            return task.isDone ? .done : .idle
        }
        return .idle
    }

    public var ambientPhaseLabel: String {
        let loc = l10n
        if let alert = attentionSessions.first {
            return loc.statusLabel(alert.status)
        }
        guard let task = selectedTask else {
            return activeAgentCount > 0 ? loc.statusLabel(.working) : loc.statusLabel(.idle)
        }
        let shortPhase = loc.shortPhaseLabel(task.phase)
        if task.totalChecklistCount > 0 {
            return "\(shortPhase) \(task.completedChecklistCount)/\(task.totalChecklistCount)"
        }
        if let prog = TaskHierarchy.childrenProgress(for: task, in: allProjectTasks) {
            return "\(shortPhase) \(prog.completed)/\(prog.total)"
        }
        return shortPhase
    }

    public var ambientTaskTitle: String {
        if let task = selectedTask {
            return task.record.title.isEmpty ? task.dir : task.record.title
        }
        if let project = selectedProject {
            return project.name
        }
        return "Trellis HUD"
    }

    public var currentTaskActivities: [ActivityEntry] {
        guard let task = selectedTask else { return recentActivities }
        let normalizedTaskProject = ConfigStore.normalizePath(task.projectPath)
        let projectMatches = recentActivities.filter {
            ConfigStore.normalizePath($0.projectPath) == normalizedTaskProject
        }
        let taskMatches = projectMatches.filter { entry in
            entry.taskId == task.dir || entry.taskId == task.record.id
        }
        return taskMatches.isEmpty ? projectMatches : taskMatches
    }

    public var taskExecutionProjection: TaskExecutionProjection {
        TaskExecutionProjector.project(
            task: selectedTask,
            projectPath: selectedProject?.path,
            allTasks: allProjectTasks,
            channels: channels,
            activeSessions: activeSessions,
            recentActivities: recentActivities,
            specs: specs,
            gitStatus: gitStatus
        )
    }

    // MARK: Single FSEvents Ingress Seam

    public func handleWorkspaceChange(_ batch: WorkspaceChangeBatch) {
        let plan = WorkspaceChangeClassifier.planRefresh(
            batch: batch,
            selectedProjectPath: workspace.selectedProjectPath,
            selectedTabIsHistory: selectedTab == .history
        )
        guard !plan.isEmpty else { return }

        if plan.refreshProjects {
            refreshAll()
            return
        }

        if plan.refreshChannels {
            runtime.refreshChannelsOnly()
        }

        if plan.refreshRuntimeSessionOnly {
            workspace.refreshRuntimeSessionsOnly()
        } else if plan.refreshActiveTasks || plan.refreshArchivedTasks {
            workspace.refreshSelectedProjectIncremental(
                refreshActiveTasks: plan.refreshActiveTasks,
                refreshArchivedTasks: plan.refreshArchivedTasks,
                refreshSpecsAndGit: plan.refreshSpecsAndGit,
                markHistoryDirty: plan.markHistoryDirty,
                refreshHistory: plan.refreshHistory
            )
        } else {
            if plan.refreshSpecsAndGit {
                workspace.refreshSpecsAndGitForSelectedTask(force: true)
            }
            if plan.markHistoryDirty {
                history.markDirty()
                if plan.refreshHistory {
                    history.refreshHistory(for: workspace.selectedProjectPath)
                }
            }
        }

        let normalizedSelected = workspace.selectedProjectPath
            .map { ConfigStore.normalizePath($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let otherSidebarPaths: Set<String>
        if plan.refreshActiveTasks || plan.refreshArchivedTasks, let normalizedSelected {
            otherSidebarPaths = plan.refreshSidebarProjectPaths.subtracting([normalizedSelected])
        } else {
            otherSidebarPaths = plan.refreshSidebarProjectPaths
        }
        if !otherSidebarPaths.isEmpty {
            workspace.refreshSidebarProjects(paths: otherSidebarPaths)
        }
    }

    // MARK: Forwarded Operations

    public func selectProject(_ path: String?) { workspace.selectProject(path) }
    public func selectTask(_ id: String?) { workspace.selectTask(id) }
    public func selectChannel(_ id: String?) { runtime.selectChannel(id) }
    public func openChannelInLiveTab(_ channelId: String, workerId: String? = nil, threadId: String? = nil) {
        runtime.selectChannel(channelId)
        runtime.focusedWorkerId = workerId
        runtime.focusedThreadId = threadId
        selectedTab = .live
    }

    /// Resolves a task slug or relative `.trellis/tasks/...` ref across active & archived tasks and switches tab cleanly.
    public func openTaskReference(_ rawRef: String, projectHint: String? = nil) {
        let trimmed = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let slug = URL(fileURLWithPath: trimmed).lastPathComponent.lowercased()

        if let hint = projectHint, !hint.isEmpty {
            let normHint = ConfigStore.normalizePath(hint)
            if selectedProject?.path != normHint, projects.contains(where: { $0.path == normHint }) {
                selectProject(normHint)
            }
        }

        if let activeMatch = activeTasks.first(where: { task in
            task.dir.lowercased() == slug
                || (task.dir as NSString).lastPathComponent.lowercased() == slug
                || task.record.id.lowercased() == slug
                || trimmed.lowercased().hasSuffix("/\((task.dir as NSString).lastPathComponent.lowercased())")
        }) {
            selectTask(activeMatch.id)
            selectedTab = .flow
            return
        }

        if let archivedMatch = archivedTasks.first(where: { task in
            task.dir.lowercased() == slug
                || (task.dir as NSString).lastPathComponent.lowercased() == slug
                || task.record.id.lowercased() == slug
                || trimmed.lowercased().hasSuffix("/\((task.dir as NSString).lastPathComponent.lowercased())")
        }) {
            pendingHistoryTaskSelectionId = archivedMatch.id
            selectedTab = .history
            return
        }

        // Archived tasks may not be scanned yet; route to History with slug hint
        history.refreshHistoryIfNeeded(for: selectedProjectPath)
        pendingHistoryTaskSelectionId = slug
        selectedTab = .history
        showToast(l10n.t("Opening task in History: \(slug)", "正在「历史」中查找任务：\(slug)"))
    }

    public func loadContextManifests(for task: TaskSnapshot) async -> [ContextManifestItem] {
        let currentProvider = provider
        return await Task.detached(priority: .userInitiated) {
            currentProvider.loadContextManifests(task)
        }.value
    }

    public func loadWorkerLog(channel: ChannelInfo, workerId: String) async -> ChannelWorkerLogSnapshot {
        await runtime.loadWorkerLog(channel: channel, workerId: workerId)
    }

    public func interruptChannelWorker(
        channel: ChannelInfo,
        workerId: String,
        message: String,
        asSender: String = "hud"
    ) {
        guard !runtime.isChannelActionRunning else { return }
        let cwd = channel.cwd ?? selectedProject?.path ?? NSHomeDirectory()
        runtime.isChannelActionRunning = true
        let currentProvider = provider
        Task { [weak self] in
            let result = await currentProvider.interruptChannelWorker(
                cwd,
                channel.name,
                channel.scope,
                workerId,
                asSender,
                message
            )
            guard let self else { return }
            self.runtime.isChannelActionRunning = false
            self.showToast(
                result.success
                    ? self.l10n.t("Interrupt sent to \(workerId)", "已向 \(workerId) 发送中断指令")
                    : (result.message.isEmpty ? result.stderr : result.message),
                isError: !result.success
            )
            self.refreshChannelsOnly()
        }
    }

    public func killChannelWorker(
        channel: ChannelInfo,
        workerId: String,
        force: Bool = false
    ) {
        guard !runtime.isChannelActionRunning else { return }
        let cwd = channel.cwd ?? selectedProject?.path ?? NSHomeDirectory()
        runtime.isChannelActionRunning = true
        let currentProvider = provider
        Task { [weak self] in
            let result = await currentProvider.killChannelWorker(
                cwd,
                channel.name,
                channel.scope,
                workerId,
                force
            )
            guard let self else { return }
            self.runtime.isChannelActionRunning = false
            self.showToast(
                result.success
                    ? self.l10n.t(
                        force ? "Force-killed \(workerId)" : "Stopped \(workerId)",
                        force ? "已强制终止 \(workerId)" : "已终止 \(workerId)"
                    )
                    : (result.message.isEmpty ? result.stderr : result.message),
                isError: !result.success
            )
            self.refreshChannelsOnly()
        }
    }

    public func sendChannelMessage(
        channel: ChannelInfo,
        toWorkers: [String],
        text: String,
        asSender: String = "hud"
    ) {
        guard !runtime.isChannelActionRunning else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cwd = channel.cwd ?? selectedProject?.path ?? NSHomeDirectory()
        runtime.isChannelActionRunning = true
        let currentProvider = provider
        Task { [weak self] in
            let result = await currentProvider.sendChannelMessage(
                cwd,
                channel.name,
                channel.scope,
                asSender,
                toWorkers,
                trimmed
            )
            guard let self else { return }
            self.runtime.isChannelActionRunning = false
            self.showToast(
                result.success
                    ? self.l10n.t("Message sent to \(channel.name)", "已发送消息至 \(channel.name)")
                    : (result.message.isEmpty ? result.stderr : result.message),
                isError: !result.success
            )
            self.refreshChannelsOnly()
        }
    }

    public func postChannelThread(
        channel: ChannelInfo,
        thread: String,
        action: String,
        status: String? = nil,
        summary: String? = nil,
        text: String? = nil,
        asSender: String = "hud"
    ) {
        guard !runtime.isChannelActionRunning else { return }
        let cwd = channel.cwd ?? selectedProject?.path ?? NSHomeDirectory()
        runtime.isChannelActionRunning = true
        let currentProvider = provider
        Task { [weak self] in
            let result = await currentProvider.postChannelThread(
                cwd,
                channel.name,
                channel.scope,
                asSender,
                thread,
                action,
                status,
                summary,
                text
            )
            guard let self else { return }
            self.runtime.isChannelActionRunning = false
            self.showToast(
                result.success
                    ? self.l10n.t("Posted to \(thread)", "已更新讨论 \(thread)")
                    : (result.message.isEmpty ? result.stderr : result.message),
                isError: !result.success
            )
            self.refreshChannelsOnly()
        }
    }
    public func selectSpec(_ relativePath: String?) { workspace.selectSpec(relativePath) }
    public func openSpecInDocsTab(_ specPath: String) { workspace.openSpecInDocsTab(specPath) }
    public func openTaskDocInDocsTab(_ relativePath: String) { workspace.openTaskDocInDocsTab(relativePath) }
    public func handleMarkdownLink(
        _ url: URL,
        baseFilePath: String?,
        currentTask: TaskSnapshot? = nil,
        onSelectTaskDoc: ((String) -> Void)? = nil
    ) -> Bool {
        workspace.handleMarkdownLink(url, baseFilePath: baseFilePath, currentTask: currentTask, onSelectTaskDoc: onSelectTaskDoc)
    }

    public func refreshAll(forceVersionProbe: Bool = false) { workspace.refreshAll(forceVersionProbe: forceVersionProbe) }
    public func refreshSelectedProjectDetails() { workspace.refreshSelectedProjectDetails() }
    public func refreshHistoryIfNeeded() { history.refreshHistoryIfNeeded(for: workspace.selectedProjectPath) }
    public func refreshHistory() { history.refreshHistory(for: workspace.selectedProjectPath) }
    public func refreshChannelsOnly() { runtime.refreshChannelsOnly() }
    public func searchHistory(_ query: String) { history.searchHistory(query, projectPath: workspace.selectedProjectPath) }
    public func loadMemorySession(for session: MemorySessionItem) async -> [MemoryExcerpt] { await history.loadMemorySession(for: session) }

    public func loadDocument(_ relativePath: String, silentIfSamePath: Bool = false) {
        workspace.loadDocument(relativePath, silentIfSamePath: silentIfSamePath)
    }
    public func loadDocument(for task: TaskSnapshot, relativePath: String) async -> String {
        await workspace.loadDocument(for: task, relativePath: relativePath)
    }
    public func reloadCurrentDocument() { workspace.reloadCurrentDocument() }
    public func openDocumentInEditor(_ relativePath: String) { workspace.openDocumentInEditor(relativePath) }
    public func openDocumentInEditor(for task: TaskSnapshot, relativePath: String) {
        workspace.openDocumentInEditor(for: task, relativePath: relativePath)
    }
    public func openSpecInEditor(_ spec: SpecDocument) { workspace.openSpecInEditor(spec) }
    public func openInEditor(path: String) { workspace.openInEditor(path: path) }
    public func revealInFinder(path: String) { workspace.revealInFinder(path: path) }

    public func runSpecCheck() { upgrade.runSpecCheck() }
    public func dismissSpecCheckResult() { upgrade.dismissSpecCheckResult() }
    public func copySpecCleanupPrompt() { upgrade.copySpecCleanupPrompt() }
    public func runUpdateDryRun() { upgrade.runUpdateDryRun() }
    public func runSafeProjectUpdate() { upgrade.runSafeProjectUpdate() }
    public func runCreateNewAndCopyMergePrompt() { upgrade.runCreateNewAndCopyMergePrompt() }
    public func copyMergeNewFilesPrompt(overridePaths: [String]? = nil) { upgrade.copyMergeNewFilesPrompt(overridePaths: overridePaths) }
    public func openUpgradePopover() { upgrade.openUpgradePopover() }
    public func resetBatchUpgrade() { upgrade.resetBatchUpgrade() }
    public func toggleBatchProjectSelection(_ projectPath: String) { upgrade.toggleBatchProjectSelection(projectPath) }
    public func runBatchUpgrade(createNew: Bool = true) { upgrade.runBatchUpgrade(createNew: createNew) }
    public func copyBatchMergeNewFilesPrompt() { upgrade.copyBatchMergeNewFilesPrompt() }
    public func copySingleBatchItemMergePrompt(_ item: BatchProjectUpdateItem) { upgrade.copySingleBatchItemMergePrompt(item) }
    public func copyInteractiveUpdateCommand() { upgrade.copyInteractiveUpdateCommand() }

    // MARK: Presentation & Preference Controls

    public func dispatchPresentation(_ event: PresentationEvent) {
        let wasExpanded = presentationState.isExpanded
        let wasModal = presentationState.isModalOpen
        let wasMode = presentationState.presentationMode

        let effects = HUDPresentationMachine.reduce(state: &presentationState, event: event)

        let upgradeOpen = presentationState.isUpgradePopoverOpen
        if upgrade.isUpgradePopoverOpen != upgradeOpen {
            upgrade.isUpgradePopoverOpen = upgradeOpen
        }

        if toastQueue.setDisplayVisible(presentationState.isExpanded) {
            rescheduleToastDismissTimer()
        }

        if effects.contains(.refreshSettingsStatus) {
            refreshHookStatuses()
            refreshLaunchAtLoginStatus()
        }

        if !effects.isEmpty {
            onPresentationEffects?(effects)
        }
        if wasMode != presentationState.presentationMode {
            onPresentationModeChanged?(presentationState.presentationMode)
        }
        if wasExpanded != presentationState.isExpanded {
            onExpansionChanged?(presentationState.isExpanded)
        }
        if wasModal != presentationState.isModalOpen {
            onModalPresentationChanged?(presentationState.isModalOpen)
        }
    }

    public func handleEscapeKey(inTextField: Bool) -> Bool {
        let before = presentationState
        dispatchPresentation(.escapePressed(inTextField: inTextField))
        return presentationState != before
    }

    public func expand() {
        dispatchPresentation(.expandRequested)
    }

    public func collapse() {
        dispatchPresentation(.collapseRequested)
    }

    public func toggleExpanded() {
        dispatchPresentation(.toggleExpanded)
    }

    public func openSettings() {
        dispatchPresentation(.setOverlay(.settings))
    }

    public func toggleSettings() {
        if isSettingsOpen {
            dispatchPresentation(.setOverlay(nil))
        } else {
            dispatchPresentation(.setOverlay(.settings))
        }
    }

    public func setPresentationMode(_ mode: PresentationMode) {
        guard config.presentationMode != mode else { return }
        config.presentationMode = mode
        persistConfig()
        dispatchPresentation(.presentationModeChanged(mode))
        showToast(l10n.t(
            mode == .notch ? "Switched to Notch HUD" : "Switched to Edge Pill",
            mode == .notch ? "已切换至刘海 HUD" : "已切换至吸边胶囊"
        ))
    }

    public func togglePresentationMode() {
        setPresentationMode(presentationMode == .notch ? .edgePill : .notch)
    }

    public func setEdgeAnchor(_ anchor: EdgeAnchor) {
        guard config.edgeAnchor != anchor else { return }
        config.edgeAnchor = anchor
        persistConfig()
        onEdgeAnchorChanged?(anchor)
    }

    public func setNotchEarWidth(_ width: Double) {
        let clamped = Double(ScreenGeometry.clampNotchEarWidth(CGFloat(width)))
        guard abs(notchEarWidth - clamped) >= 0.5 else { return }
        notchEarWidth = clamped
        UserDefaults.standard.set(clamped, forKey: Self.notchEarWidthDefaultsKey)
        onNotchLayoutChanged?()
    }

    public func setEdgeVerticalRatio(_ ratio: Double) {
        let clamped = min(max(ratio, 0.08), 0.92)
        guard abs(config.edgeVerticalRatio - clamped) > 0.002 else { return }
        config.edgeVerticalRatio = clamped
        persistConfig()
    }

    public func setShowMenuBarIcon(_ visible: Bool) {
        guard showMenuBarIcon != visible else { return }
        showMenuBarIcon = visible
        UserDefaults.standard.set(visible, forKey: Self.showMenuBarIconDefaultsKey)
        onMenuBarVisibilityChanged?(visible)
    }

    public func syncLaunchAtLoginOnLaunch() {
        launchAtLoginRefreshTask?.cancel()
        let currentProvider = provider
        launchAtLoginRefreshTask = Task { [weak self] in
            let status = await Task.detached(priority: .utility) {
                currentProvider.syncLaunchAtLogin()
            }.value
            guard !Task.isCancelled, let self, !self.isUpdatingLaunchAtLogin else { return }
            self.applyLaunchAtLoginStatus(status, persistIfChanged: true)
        }
    }

    public func refreshLaunchAtLoginStatus() {
        guard !isUpdatingLaunchAtLogin else { return }
        launchAtLoginRefreshTask?.cancel()
        let currentProvider = provider
        launchAtLoginRefreshTask = Task { [weak self] in
            let status = await Task.detached(priority: .utility) {
                currentProvider.getLaunchAtLoginStatus()
            }.value
            guard !Task.isCancelled, let self, !self.isUpdatingLaunchAtLogin else { return }
            self.applyLaunchAtLoginStatus(status, persistIfChanged: true)
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        guard !isUpdatingLaunchAtLogin else { return }
        launchAtLoginRefreshTask?.cancel()
        launchAtLoginRefreshTask = nil
        isUpdatingLaunchAtLogin = true
        let currentProvider = provider
        Task { [weak self] in
            let outcome: Result<LaunchAtLoginStatus, Error> = await Task.detached(priority: .userInitiated) {
                Result { try currentProvider.setLaunchAtLogin(enabled) }
            }.value
            guard let self else { return }
            self.isUpdatingLaunchAtLogin = false
            switch outcome {
            case .success(let status):
                self.applyLaunchAtLoginStatus(status, persistIfChanged: true)
                if enabled && status.isDisabledBySystem {
                    self.showToast(
                        self.l10n.t(
                            "Disabled in System Settings → Login Items. Re-enable Trellis HUD there.",
                            "已在「系统设置 → 登录项与扩展」中被禁用，请在系统设置中重新允许。"
                        ),
                        isError: true
                    )
                } else {
                    self.showToast(self.l10n.t(
                        status.isEnabled ? "Launch at login enabled" : "Launch at login disabled",
                        status.isEnabled ? "已开启开机自动启动" : "已关闭开机自动启动"
                    ))
                }
            case .failure(let error):
                self.refreshLaunchAtLoginStatus()
                let message: String
                if let loginError = error as? LaunchAtLoginError, loginError == .notBundledApp {
                    message = self.l10n.t(
                        "Launch at login requires the packaged TrellisHUD.app bundle.",
                        "开机自动启动仅在打包后的 TrellisHUD.app 中可用。"
                    )
                } else {
                    message = self.l10n.t(
                        "Failed to update launch at login: \(error.localizedDescription)",
                        "更新开机自启失败：\(error.localizedDescription)"
                    )
                }
                self.showToast(message, isError: true)
            }
        }
    }

    public func toggleLaunchAtLogin() { setLaunchAtLogin(!launchAtLogin) }

    private func applyLaunchAtLoginStatus(_ status: LaunchAtLoginStatus, persistIfChanged: Bool) {
        if launchAtLoginStatus != status {
            launchAtLoginStatus = status
        }
        onLaunchAtLoginChanged?(status)
        if persistIfChanged, status.isSupported, config.launchAtLogin != status.isEnabled {
            config.launchAtLogin = status.isEnabled
            persistConfig()
        }
    }

    public func setAutoFollowFocus(_ enabled: Bool) {
        guard config.autoFollowFocus != enabled else { return }
        config.autoFollowFocus = enabled
        persistConfig()
    }

    public func setLanguage(_ newLanguage: AppLanguage) {
        guard config.language != newLanguage else { return }
        config.language = newLanguage
        persistConfig()
        onLanguageChanged?(l10n)
    }

    public func setWorkbenchSize(_ size: CGSize) {
        let clamped = CGSize(width: max(640, size.width.rounded()), height: max(420, size.height.rounded()))
        guard abs(workbenchSize.width - clamped.width) >= 1 || abs(workbenchSize.height - clamped.height) >= 1 else {
            return
        }
        workbenchSize = clamped
        UserDefaults.standard.set(Double(clamped.width), forKey: Self.workbenchWidthDefaultsKey)
        UserDefaults.standard.set(Double(clamped.height), forKey: Self.workbenchHeightDefaultsKey)
    }

    // MARK: Human-Gate Actions

    public func jumpToTerminal(agent: AgentKind? = nil) {
        let preferredAgent = agent ?? activeSessions.first?.agent
        let projectPath = selectedTask?.existingWorktreePath ?? selectedProjectPath ?? activeSessions.first?.projectPath
        onJumpToTerminal?(preferredAgent, projectPath)
    }

    public func jumpToSession(_ session: AgentSessionState) {
        if let match = projects.first(where: { $0.path == session.projectPath }) {
            selectProject(match.path)
        }
        onJumpToTerminal?(session.agent, session.projectPath)
    }

    public func runValidate() { runAction(.validate) }
    public func runStartTask() { runAction(.start) }
    public func runArchiveTask() { runAction(.archive) }

    public func runWorkflowCheck() {
        guard runningAction == nil else { return }
        guard let projectPath = selectedProject?.path else {
            showToast(l10n.t("Select a Trellis project first", "请先选择一个 Trellis 项目"), isError: true)
            return
        }
        guard let mutationGen = mutationState.begin(.workflowCheck(projectPath: projectPath)) else {
            return
        }
        runningAction = .workflowCheck
        let currentProvider = provider
        Task { [weak self] in
            let result = await currentProvider.runWorkflowCheck(projectPath)
            guard let self else { return }
            _ = self.mutationState.finish(generation: mutationGen)
            self.runningAction = nil
            guard self.selectedProject?.path == projectPath else { return }
            self.lastActionResult = result
            self.lastActionGeneration += 1
            self.showActionOutput = true
            if result.success {
                let firstLine = result.message
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map(String.init)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = self.l10n.t("Workflow check passed", "工作流校验通过")
                if let firstLine, !firstLine.isEmpty {
                    self.showToast(firstLine)
                } else {
                    self.showToast(fallback)
                }
            } else {
                let detail = result.message.isEmpty ? result.stderr : result.message
                let firstLine = detail
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map(String.init) ?? self.l10n.t("Workflow check failed", "工作流校验失败")
                self.showToast(firstLine, isError: true)
            }
        }
    }

    private func runAction(_ action: ActionKind) {
        guard runningAction == nil else { return }
        guard let task = selectedTask else {
            showToast(l10n.t("Select an active task first", "请先选择一个活跃任务"), isError: true)
            return
        }
        let projectPath = task.projectPath
        let taskId = task.id
        let taskDir = task.dir
        guard let mutationGen = mutationState.begin(.taskAction(action, projectPath: projectPath, taskId: taskId)) else {
            return
        }
        runningAction = action
        let currentProvider = provider
        let allowEmptyContext = (action == .start) && !task.workflowDefinition.requiresContextCuration

        Task { [weak self] in
            let result = await currentProvider.runTaskAction(action, projectPath, taskDir, allowEmptyContext)
            guard let self else { return }
            _ = self.mutationState.finish(generation: mutationGen)
            self.runningAction = nil
            let isStillCurrentProject = (self.selectedProject?.path == projectPath)
            let isStillCurrentTask = isStillCurrentProject && (self.selectedTask?.id == taskId)
            if isStillCurrentTask {
                self.lastActionResult = result
                self.lastActionGeneration += 1
                self.showActionOutput = true
            }
            if result.success {
                if isStillCurrentProject {
                    let verb: String = switch action {
                    case .validate: self.l10n.t("Validation passed", "校验通过")
                    case .start: self.l10n.t("Task started", "任务已启动")
                    case .archive: self.l10n.t("Task archived", "任务已归档")
                    default: self.l10n.t("Action succeeded", "操作成功")
                    }
                    self.showToast(result.message.isEmpty ? verb : result.message)
                }
                self.history.markDirty()
                self.refreshAll()
            } else if isStillCurrentProject {
                let detail = result.message.isEmpty ? result.stderr : result.message
                let firstLine = detail.split(whereSeparator: \.isNewline).first.map(String.init)
                    ?? self.l10n.t("Action failed", "操作失败")
                self.showToast(firstLine, isError: true)
            }
        }
    }

    // MARK: Hook Event Ingestion

    public func ingestHookEvent(_ event: HookEvent) {
        let rawProject = event.project
        let isKnownCanonicalProject = workspace.projects.contains(where: { $0.path == rawProject })
        let normalizedProject = isKnownCanonicalProject
            ? rawProject
            : (WorktreeResolver.resolveTrellisProject(for: rawProject)?.trellisRoot
                ?? ConfigStore.normalizePath(rawProject))

        var didDiscoverNewProject = false
        if !isKnownCanonicalProject,
           !workspace.projects.contains(where: { $0.path == normalizedProject }),
           !config.dynamicProjects.contains(normalizedProject),
           !normalizedProject.isEmpty {
            let trellisTasksPath = URL(fileURLWithPath: normalizedProject).appendingPathComponent(".trellis/tasks").path
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: trellisTasksPath, isDirectory: &isDir), isDir.boolValue {
                config.dynamicProjects.append(normalizedProject)
                persistConfig()
                didDiscoverNewProject = true
            }
        }

        let outcome = runtime.ingestHookEvent(
            event,
            normalizedProject: normalizedProject,
            activeTasks: workspace.activeTasks,
            selectedTaskId: workspace.selectedTaskId
        )
        guard outcome.applied else {
            if didDiscoverNewProject {
                refreshAll()
            }
            return
        }

        if let alert = outcome.attentionSession {
            onAttentionAlert?(alert)
        }

        let knownProjectPaths = didDiscoverNewProject
            ? workspace.projects.map(\.path) + [normalizedProject]
            : workspace.projects.map(\.path)

        let didFollowProject: Bool
        if WorkspaceSelectionPolicy.shouldFollowHookFocus(
            autoFollowFocus: config.autoFollowFocus,
            isInspecting: isExpanded,
            currentProjectPath: workspace.selectedProjectPath,
            hookProjectPath: outcome.normalizedProject,
            knownProjectPaths: knownProjectPaths
        ) {
            workspace.selectProject(outcome.normalizedProject, preferredTaskDirToSelect: event.taskId)
            didFollowProject = true
        } else {
            didFollowProject = false
            if config.autoFollowFocus,
               !isExpanded,
               outcome.normalizedProject == workspace.selectedProjectPath,
               let taskId = event.taskId,
               let match = workspace.activeTasks.first(where: { $0.dir == taskId || $0.record.id == taskId }),
               workspace.selectedTaskId != match.id {
                workspace.selectTask(match.id)
            }
        }

        if didDiscoverNewProject {
            if didFollowProject {
                workspace.refreshProjectsCatalog()
            } else {
                refreshAll()
            }
        }
    }

    @discardableResult
    public func pruneStaleSessions(now: Date = Date()) -> Bool {
        runtime.pruneStaleSessions(now: now, activeTasks: workspace.activeTasks, selectedTaskId: workspace.selectedTaskId)
    }

    // MARK: Watched Roots & Hook Configuration (Settings)

    public func addRootFolderInteractive() {
        guard !presentationState.isModalOpen else { return }
        dispatchPresentation(.openSystemModal)
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = l10n.t("Watch Folder", "添加监听目录")
        panel.message = l10n.t(
            "Select a project or workspace folder containing .trellis projects.",
            "选择包含 .trellis 项目的工程或工作区目录。"
        )
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.dispatchPresentation(.closeSystemModal)
                if response == .OK, let url = panel.url {
                    self.addRootFolder(url.path)
                }
            }
        }
    }

    public func addRootFolder(_ path: String) {
        let expanded = ConfigStore.expandHome(path)
        guard !config.roots.contains(expanded) else {
            showToast(l10n.t("Folder already watched", "该目录已在监听列表中"))
            return
        }
        config.roots.append(expanded)
        config.initialized = true
        persistConfig()
        showToast(l10n.t(
            "Added \(URL(fileURLWithPath: expanded).lastPathComponent)",
            "已添加 \(URL(fileURLWithPath: expanded).lastPathComponent)"
        ))
        refreshAll()
    }

    public func removeRootFolder(_ path: String) {
        config.roots.removeAll { $0 == path }
        persistConfig()
        showToast(l10n.t("Removed watched folder", "已移除监听目录"))
        refreshAll()
    }

    public func rediscoverProjects() {
        history.markDirty()
        refreshAll()
        showToast(l10n.t("Scanning watched folders…", "正在重新扫描目录…"))
    }

    public func refreshHookStatuses() {
        guard updatingHookAgent == nil else { return }
        hookStatusRefreshTask?.cancel()
        let currentProvider = provider
        hookStatusRefreshTask = Task { [weak self] in
            let latest = await Task.detached(priority: .utility) {
                currentProvider.getHookStatuses()
            }.value
            guard !Task.isCancelled, let self, self.updatingHookAgent == nil else { return }
            if self.hookStatuses != latest {
                self.hookStatuses = latest
            }
        }
    }

    public func setHookEnabled(_ enabled: Bool, for agent: AgentKind) {
        guard updatingHookAgent == nil else { return }
        hookStatusRefreshTask?.cancel()
        hookStatusRefreshTask = nil
        updatingHookAgent = agent
        let currentProvider = provider
        Task { [weak self] in
            let outcome: Result<AgentHookStatusInfo, Error> = await Task.detached(priority: .userInitiated) {
                Result { try currentProvider.configureHook(agent, enabled) }
            }.value
            guard let self else { return }
            self.updatingHookAgent = nil
            switch outcome {
            case .success(let updated):
                if let idx = self.hookStatuses.firstIndex(where: { $0.agent == agent }) {
                    self.hookStatuses[idx] = updated
                } else {
                    self.hookStatuses.append(updated)
                }
                self.showToast(self.l10n.t(
                    "\(agent.displayName) hook \(enabled ? "installed" : "removed")",
                    "\(agent.displayName) Hook 已\(enabled ? "安装" : "卸载")"
                ))
            case .failure(let error):
                self.showToast("\(agent.displayName): \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: Toast Helpers & Config Persistence

    public func showToast(_ message: String, isError: Bool = false) {
        let entry = ToastEntry(message: message, isError: isError)
        let changed = toastQueue.enqueue(entry)
        guard changed else { return }
        statusToast = toastQueue.current.map { StatusToast(id: $0.id, message: $0.message, isError: $0.isError) }
        rescheduleToastDismissTimer()
    }

    public func dismissToast() {
        dismissToast(matchingId: nil)
    }

    private func dismissToast(matchingId: UUID?) {
        _ = toastQueue.dismissCurrent(id: matchingId)
        statusToast = toastQueue.current.map { StatusToast(id: $0.id, message: $0.message, isError: $0.isError) }
        rescheduleToastDismissTimer()
    }

    private func rescheduleToastDismissTimer() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        guard let seconds = toastQueue.dismissDurationSeconds,
              let activeId = toastQueue.current?.id else {
            return
        }
        let ms = Int((seconds * 1000).rounded())
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self else { return }
            self.dismissToast(matchingId: activeId)
        }
    }

    private func persistConfig() {
        do {
            try provider.saveConfig(config)
        } catch {
            showToast(l10n.t(
                "Failed to save config: \(error.localizedDescription)",
                "保存配置失败：\(error.localizedDescription)"
            ), isError: true)
        }
    }
}
