import AppKit
import Foundation
import Observation
import TrellisCore

// MARK: - Supporting UI Contracts

public enum WorkbenchTab: String, CaseIterable, Identifiable, Sendable {
    case flow
    case live
    case docsSpecs
    case history

    public var id: String { rawValue }

    public var title: String {
        L10n(language: .system).tabTitle(self)
    }

    public var systemImage: String {
        switch self {
        case .flow: return "point.3.connected.trianglepath.dotted"
        case .live: return "waveform.path.ecg"
        case .docsSpecs: return "doc.text.magnifyingglass"
        case .history: return "clock.arrow.circlepath"
        }
    }
}

public enum DocsSubMode: String, CaseIterable, Identifiable, Sendable {
    case taskDocs
    case projectSpecs

    public var id: String { rawValue }
}

public enum UpgradePopoverMode: String, CaseIterable, Identifiable, Sendable {
    case current
    case batch

    public var id: String { rawValue }
}

public struct StatusToast: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let message: String
    public let isError: Bool

    public init(id: UUID = UUID(), message: String, isError: Bool = false) {
        self.id = id
        self.message = message
        self.isError = isError
    }
}

public struct AgentHookStatusInfo: Sendable, Equatable, Identifiable, Hashable {
    public var id: String { agent.rawValue }
    public var agent: AgentKind
    public var installed: Bool
    public var configExists: Bool
    public var configPath: String
    public var isSupported: Bool
    public var detail: String?

    public init(
        agent: AgentKind,
        installed: Bool,
        configExists: Bool,
        configPath: String,
        isSupported: Bool = true,
        detail: String? = nil
    ) {
        self.agent = agent
        self.installed = installed
        self.configExists = configExists
        self.configPath = configPath
        self.isSupported = isSupported
        self.detail = detail
    }
}

// MARK: - Pluggable Backend Provider (wired to TrellisCore Scanner / Runtime / IPC)

public struct HUDDataProvider: Sendable {
    public var loadConfig: @Sendable () -> HUDConfig
    public var saveConfig: @Sendable (HUDConfig) throws -> Void
    public var discoverProjects: @Sendable ([String], [String]) -> [ProjectInfo]
    public var scanActiveTasks: @Sendable (String) -> [TaskSnapshot]
    public var scanArchivedTasks: @Sendable (String) -> [TaskSnapshot]
    public var loadDocument: @Sendable (String, String) -> String?
    public var scanSpecsAndGit: @Sendable (String, String?, [String]) -> ([SpecDocument], GitStatusSnapshot?)
    public var scanChannels: @Sendable () -> [ChannelInfo]
    public var scanJournals: @Sendable (String) -> [WorkspaceJournal]
    public var searchMemory: @Sendable (String, String?) -> [MemorySessionItem]
    public var loadMemorySession: @Sendable (MemorySessionItem) -> [MemoryExcerpt]
    public var runTaskAction: @Sendable (ActionKind, String, String, Bool) async -> ActionResult
    public var resolveCLIVersion: @Sendable () -> String?
    public var runSpecCheck: @Sendable (String) async -> ActionResult
    public var runWorkflowCheck: @Sendable (String) async -> ActionResult
    public var runProjectUpdate: @Sendable (String, TrellisUpdateMode) async -> ActionResult
    public var getHookStatuses: @Sendable () -> [AgentHookStatusInfo]
    public var configureHook: @Sendable (AgentKind, Bool) throws -> AgentHookStatusInfo
    public var getLaunchAtLoginStatus: @Sendable () -> LaunchAtLoginStatus
    public var setLaunchAtLogin: @Sendable (Bool) throws -> LaunchAtLoginStatus
    public var syncLaunchAtLogin: @Sendable () -> LaunchAtLoginStatus

    public init(
        loadConfig: @escaping @Sendable () -> HUDConfig,
        saveConfig: @escaping @Sendable (HUDConfig) throws -> Void,
        discoverProjects: @escaping @Sendable ([String], [String]) -> [ProjectInfo],
        scanActiveTasks: @escaping @Sendable (String) -> [TaskSnapshot],
        scanArchivedTasks: @escaping @Sendable (String) -> [TaskSnapshot],
        loadDocument: @escaping @Sendable (String, String) -> String?,
        scanSpecsAndGit: @escaping @Sendable (String, String?, [String]) -> ([SpecDocument], GitStatusSnapshot?),
        scanChannels: @escaping @Sendable () -> [ChannelInfo],
        scanJournals: @escaping @Sendable (String) -> [WorkspaceJournal],
        searchMemory: @escaping @Sendable (String, String?) -> [MemorySessionItem],
        loadMemorySession: @escaping @Sendable (MemorySessionItem) -> [MemoryExcerpt] = {
            MemoryReader.loadSessionExcerpts(for: $0)
        },
        runTaskAction: @escaping @Sendable (ActionKind, String, String, Bool) async -> ActionResult,
        resolveCLIVersion: @escaping @Sendable () -> String? = { nil },
        runSpecCheck: @escaping @Sendable (String) async -> ActionResult = { _ in
            ActionResult(success: false, action: .specCheck, exitCode: 1, message: "Not configured")
        },
        runWorkflowCheck: @escaping @Sendable (String) async -> ActionResult = { _ in
            ActionResult(success: false, action: .workflowCheck, exitCode: 1, message: "Not configured")
        },
        runProjectUpdate: @escaping @Sendable (String, TrellisUpdateMode) async -> ActionResult = { _, mode in
            let kind: ActionKind = switch mode {
            case .dryRunDiff: .trellisUpdateDryRun
            case .safeSkip: .trellisUpdateSafe
            case .safeCreateNew: .trellisUpdateCreateNew
            }
            return ActionResult(
                success: false,
                action: kind,
                exitCode: 1,
                message: "Not configured"
            )
        },
        getHookStatuses: @escaping @Sendable () -> [AgentHookStatusInfo],
        configureHook: @escaping @Sendable (AgentKind, Bool) throws -> AgentHookStatusInfo,
        getLaunchAtLoginStatus: @escaping @Sendable () -> LaunchAtLoginStatus = { LaunchAtLoginStatus() },
        setLaunchAtLogin: @escaping @Sendable (Bool) throws -> LaunchAtLoginStatus = { _ in
            throw LaunchAtLoginError.notBundledApp
        },
        syncLaunchAtLogin: @escaping @Sendable () -> LaunchAtLoginStatus = { LaunchAtLoginStatus() }
    ) {
        self.loadConfig = loadConfig
        self.saveConfig = saveConfig
        self.discoverProjects = discoverProjects
        self.scanActiveTasks = scanActiveTasks
        self.scanArchivedTasks = scanArchivedTasks
        self.loadDocument = loadDocument
        self.scanSpecsAndGit = scanSpecsAndGit
        self.scanChannels = scanChannels
        self.scanJournals = scanJournals
        self.searchMemory = searchMemory
        self.loadMemorySession = loadMemorySession
        self.runTaskAction = runTaskAction
        self.resolveCLIVersion = resolveCLIVersion
        self.runSpecCheck = runSpecCheck
        self.runWorkflowCheck = runWorkflowCheck
        self.runProjectUpdate = runProjectUpdate
        self.getHookStatuses = getHookStatuses
        self.configureHook = configureHook
        self.getLaunchAtLoginStatus = getLaunchAtLoginStatus
        self.setLaunchAtLogin = setLaunchAtLogin
        self.syncLaunchAtLogin = syncLaunchAtLogin
    }

    /// Production data provider wired directly to all `TrellisCore` Scanner, Runtime, and IPC engines.
    public static func live(
        configStore: ConfigStore = ConfigStore(),
        actionRunner: TaskActionRunner = TaskActionRunner(),
        launchAtLoginManager: LaunchAtLoginManager = LaunchAtLoginManager.live()
    ) -> HUDDataProvider {
        let installer = HookInstaller(configStore: configStore)
        return HUDDataProvider(
            loadConfig: { configStore.load() },
            saveConfig: { try configStore.save($0) },
            discoverProjects: { roots, dynamicProjects in
                var projects = ProjectScanner.discoverProjects(roots: roots, maxDepth: 3)
                var seen = Set(projects.map(\.path))
                for rawPath in dynamicProjects {
                    let normalized = WorktreeResolver.resolveTrellisProject(for: rawPath)?.trellisRoot
                        ?? ConfigStore.normalizePath(rawPath)
                    guard !seen.contains(normalized) else { continue }
                    let tasksDir = URL(fileURLWithPath: normalized).appendingPathComponent(".trellis/tasks").path
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: tasksDir, isDirectory: &isDir), isDir.boolValue {
                        seen.insert(normalized)
                        projects.append(ProjectScanner.scanProjectInfo(projectPath: normalized))
                    }
                }
                return projects.sorted { lhs, rhs in
                    let lDate = lhs.lastActivity ?? .distantPast
                    let rDate = rhs.lastActivity ?? .distantPast
                    if lDate != rDate { return lDate > rDate }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
            },
            scanActiveTasks: { projectPath in
                ProjectScanner.scanActiveTasks(projectPath: projectPath)
            },
            scanArchivedTasks: { projectPath in
                ProjectScanner.scanArchivedTasks(projectPath: projectPath)
            },
            loadDocument: { taskDir, relativePath in
                ProjectScanner.loadTaskDocument(taskDir: taskDir, relativePath: relativePath)
            },
            scanSpecsAndGit: { projectPath, gitPath, specRefs in
                let report = SpecAndGitAnalyzer.analyzeGovernance(
                    projectPath: projectPath,
                    gitPath: gitPath,
                    referencedSpecPaths: specRefs
                )
                return (report.specs, report.gitStatus)
            },
            scanChannels: {
                ChannelReader.scanChannels(projectPath: nil, includeEphemeral: false, maxRecentMessages: 50)
            },
            scanJournals: { projectPath in
                MemoryReader.scanJournals(projectPath: projectPath)
            },
            searchMemory: { query, projectPath in
                MemoryReader.searchMemory(query: query, projectPath: projectPath, limit: 35)
            },
            loadMemorySession: { session in
                MemoryReader.loadSessionExcerpts(for: session, maxTurns: 60, maxCharsPerTurn: 2000)
            },
            runTaskAction: { action, projectPath, taskDir, allowEmptyContext in
                switch action {
                case .validate:
                    return await actionRunner.validateTask(projectPath: projectPath, taskDir: taskDir)
                case .start:
                    return await actionRunner.startTask(
                        projectPath: projectPath,
                        taskDir: taskDir,
                        allowEmptyContext: allowEmptyContext
                    )
                case .archive:
                    return await actionRunner.archiveTask(projectPath: projectPath, taskDir: taskDir)
                default:
                    return ActionResult(success: false, action: action, exitCode: 1, message: "Unsupported action")
                }
            },
            resolveCLIVersion: {
                TaskActionRunner.resolveInstalledTrellisVersion()
            },
            runSpecCheck: { projectPath in
                await actionRunner.runSpecCheck(projectPath: projectPath)
            },
            runWorkflowCheck: { projectPath in
                await actionRunner.runWorkflowCheck(projectPath: projectPath)
            },
            runProjectUpdate: { projectPath, mode in
                switch mode {
                case .dryRunDiff:
                    return await actionRunner.previewTrellisUpdate(projectPath: projectPath, includeDiff: true)
                case .safeSkip:
                    return await actionRunner.runSafeTrellisUpdate(projectPath: projectPath)
                case .safeCreateNew:
                    return await actionRunner.runCreateNewTrellisUpdate(projectPath: projectPath)
                }
            },
            getHookStatuses: {
                installer.allStatuses().map { st in
                    AgentHookStatusInfo(
                        agent: st.agent,
                        installed: st.installed,
                        configExists: st.configExists,
                        configPath: st.configPath,
                        isSupported: true,
                        detail: st.agent == .antigravity ? "Hooks + trellis mem" : nil
                    )
                }
            },
            configureHook: { agent, enabled in
                _ = try installer.install(agent: agent, uninstall: !enabled)
                let st = installer.status(for: agent)
                return AgentHookStatusInfo(
                    agent: st.agent,
                    installed: st.installed,
                    configExists: st.configExists,
                    configPath: st.configPath,
                    isSupported: true,
                    detail: st.agent == .antigravity ? "Hooks + trellis mem" : nil
                )
            },
            getLaunchAtLoginStatus: {
                launchAtLoginManager.currentStatus()
            },
            setLaunchAtLogin: { enabled in
                try launchAtLoginManager.setEnabled(enabled)
            },
            syncLaunchAtLogin: {
                launchAtLoginManager.syncExistingAgentIfNeeded()
            }
        )
    }
}

// MARK: - HUDStore

@Observable
@MainActor
public final class HUDStore {
    // MARK: Presentation & Window State

    public var config: HUDConfig
    public var isExpanded: Bool = false
    public var isHovered: Bool = false
    public var isSettingsOpen: Bool = false
    public var selectedTab: WorkbenchTab = .flow
    public var docsSubMode: DocsSubMode = .taskDocs
    public var showMenuBarIcon: Bool
    public var launchAtLoginStatus: LaunchAtLoginStatus
    public var isUpdatingLaunchAtLogin: Bool = false
    public var workbenchSize: CGSize
    public var notchEarWidth: Double

    public var launchAtLogin: Bool {
        launchAtLoginStatus.isEnabled
    }

    public var language: AppLanguage {
        config.language
    }

    public var l10n: L10n {
        L10n(language: config.language)
    }

    public var presentationMode: PresentationMode {
        config.presentationMode
    }

    public var edgeAnchor: EdgeAnchor {
        config.edgeAnchor
    }

    public var edgeVerticalRatio: Double {
        config.edgeVerticalRatio
    }

    public var autoFollowFocus: Bool {
        config.autoFollowFocus
    }

    public var watchedRoots: [String] {
        config.roots
    }

    // MARK: Workspace & Task State (Tab 1: Flow + Tab 3: Docs & Specs + Tab 4: History)

    public var projects: [ProjectInfo] = []
    public var selectedProjectPath: String?

    public var activeTasks: [TaskSnapshot] = []
    public var archivedTasks: [TaskSnapshot] = []
    public var selectedTaskId: String?
    public var runtimeCurrentTaskId: String?

    public var specs: [SpecDocument] = []
    public var gitStatus: GitStatusSnapshot?

    public var selectedDocPath: String?
    public var selectedDocContent: String = ""
    public var isLoadingDoc: Bool = false

    public var selectedSpecPath: String?

    public var journals: [WorkspaceJournal] = []
    public var memorySessions: [MemorySessionItem] = []
    public var historyQuery: String = ""
    public var completedMemoryQuery: String = ""
    public var isLoadingHistory: Bool = false

    // MARK: Live Runtime & Channels (Tab 2: Live + Ambient)

    public var focusSnapshot: FocusSnapshot = FocusSnapshot()
    public var activeSessions: [AgentSessionState] = []
    public var recentActivities: [ActivityEntry] = []
    public var channels: [ChannelInfo] = []
    public var selectedChannelId: String?

    // MARK: Hooks, Actions & UI Feedback

    public var hookStatuses: [AgentHookStatusInfo] = []
    public var updatingHookAgent: AgentKind?
    public var isRefreshing: Bool = false
    public var runningAction: ActionKind?
    public var lastActionResult: ActionResult?
    public var installedCLIVersion: String?
    public var isUpgradePopoverOpen: Bool = false
    public var upgradePopoverMode: UpgradePopoverMode = .current
    public var isRunningUpgradeAction: Bool = false
    public var upgradeActionResult: ActionResult?
    public var batchExcludedProjectPaths: Set<String> = []
    public var batchUpdateItems: [BatchProjectUpdateItem] = []
    public var isRunningBatchUpgrade: Bool = false
    public var inspectedBatchProjectPath: String?
    public var isRunningSpecCheck: Bool = false
    public var specCheckResult: ActionResult?
    public var statusToast: StatusToast?

    // MARK: App Shell Callbacks (wired by AppDelegate / HUDPanelController)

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
    private var toastDismissTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var projectDetailTask: Task<Void, Never>?
    private var gitRefreshTask: Task<Void, Never>?
    private var runtimeSessionTask: Task<Void, Never>?
    private var incrementalWorkspaceTask: Task<Void, Never>?
    private var sidebarRefreshTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var sessionRegistry: SessionRegistry = SessionRegistry()
    private var alertedSessionTimestamps: [String: Date] = [:]
    private var historyLoadedForProject: String?
    private var archivedLoadedForProject: String?
    private var historyDirty: Bool = true
    private var lastLoadedDocTaskDir: String?
    private var lastObservedRuntimeTaskId: String?

    private static let showMenuBarIconDefaultsKey = "trellisHUD.showMenuBarIcon"
    private static let workbenchWidthDefaultsKey = "trellisHUD.workbenchWidth"
    private static let workbenchHeightDefaultsKey = "trellisHUD.workbenchHeight"
    private static let notchEarWidthDefaultsKey = "trellisHUD.notchEarWidth"
    private static let maxActivityHistory = 60

    // MARK: Init

    public init(provider: HUDDataProvider = .live()) {
        self.provider = provider
        let loaded = provider.loadConfig()
        self.config = loaded
        self.selectedProjectPath = loaded.selectedProjectPath
        self.launchAtLoginStatus = LaunchAtLoginStatus(
            isSupported: false,
            isEnabled: loaded.launchAtLogin
        )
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
        // Hook statuses are loaded asynchronously on launch / Settings open to keep init non-blocking.
    }

    // MARK: Derived Properties for UI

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

    public func versionDrift(for project: ProjectInfo) -> TrellisVersionDrift {
        TrellisVersionComparator.compare(
            projectVersion: project.trellisVersion,
            cliVersion: installedCLIVersion
        )
    }

    public var selectedProjectVersionDrift: TrellisVersionDrift {
        guard let project = selectedProject else { return .unknown }
        return versionDrift(for: project)
    }

    public var selectedProjectNeedsUpdate: Bool {
        let drift = selectedProjectVersionDrift
        return drift == .outdated || drift == .differentChannel
    }

    public var outdatedProjects: [ProjectInfo] {
        projects.filter { project in
            let drift = versionDrift(for: project)
            return drift == .outdated || drift == .differentChannel
        }
    }

    public var hasAnyOutdatedProjects: Bool {
        !outdatedProjects.isEmpty
    }

    public var selectedBatchProjects: [ProjectInfo] {
        outdatedProjects.filter { !batchExcludedProjectPaths.contains($0.path) }
    }

    public var batchConflictItems: [BatchProjectUpdateItem] {
        batchUpdateItems.filter { !$0.conflictPaths.isEmpty }
    }

    public var selectedChannel: ChannelInfo? {
        if let id = selectedChannelId, let match = channels.first(where: { $0.id == id }) {
            return match
        }
        return channels.first
    }

    public var attentionSessions: [AgentSessionState] {
        activeSessions.filter { $0.status.isAttentionRequired }
    }

    public var attentionCount: Int {
        attentionSessions.count
    }

    public var activeAgentCount: Int {
        activeSessions.filter { $0.status == .working || $0.status.isAttentionRequired }.count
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

    /// Activities scoped to the currently selected task/project (falls back to global recent activities).
    public var currentTaskActivities: [ActivityEntry] {
        guard let task = selectedTask else { return recentActivities }
        let taskMatches = recentActivities.filter { entry in
            entry.projectPath == task.projectPath && (entry.taskId == task.dir || entry.taskId == task.record.id)
        }
        if !taskMatches.isEmpty { return taskMatches }
        let projectMatches = recentActivities.filter { $0.projectPath == task.projectPath }
        return projectMatches.isEmpty ? recentActivities : projectMatches
    }

    /// Specs that cover the given modified file path.
    public func specsForModifiedFile(_ relativePath: String) -> [SpecDocument] {
        specs.filter { $0.matchedModifiedFiles.contains(relativePath) }
    }

    /// Modified git files with zero matching `.trellis/spec/` path globs (ignoring `.trellis/` metadata files).
    public var uncoveredModifiedFiles: [String] {
        guard let git = gitStatus else { return [] }
        let covered = Set(specs.flatMap(\.matchedModifiedFiles))
        return git.modifiedPaths.filter { path in
            let norm = path.replacingOccurrences(of: "\\", with: "/")
            if norm.hasPrefix(".trellis/") { return false }
            return !covered.contains(norm)
        }
    }

    /// Active task directory absolute path on disk.
    public var selectedTaskDirectoryPath: String? {
        selectedTask?.taskDirectoryPath
    }

    // MARK: Presentation & Preference Controls

    public func expand() {
        guard !isExpanded else { return }
        isExpanded = true
        onExpansionChanged?(true)
    }

    public func collapse() {
        guard isExpanded || isSettingsOpen else { return }
        isSettingsOpen = false
        isExpanded = false
        onExpansionChanged?(false)
    }

    public func toggleExpanded() {
        if isExpanded { collapse() } else { expand() }
    }

    public func toggleSettings() {
        isSettingsOpen.toggle()
        if isSettingsOpen {
            refreshHookStatuses()
            refreshLaunchAtLoginStatus()
        }
    }

    public func setPresentationMode(_ mode: PresentationMode) {
        guard config.presentationMode != mode else { return }
        config.presentationMode = mode
        persistConfig()
        onPresentationModeChanged?(mode)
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

    /// Persists the hardware-notch wing width. The camera cutout in the middle does not change.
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
        let currentProvider = provider
        Task { [weak self] in
            let status = await Task.detached(priority: .utility) {
                currentProvider.syncLaunchAtLogin()
            }.value
            guard let self else { return }
            self.applyLaunchAtLoginStatus(status, persistIfChanged: true)
        }
    }

    public func refreshLaunchAtLoginStatus() {
        let currentProvider = provider
        Task { [weak self] in
            let status = await Task.detached(priority: .utility) {
                currentProvider.getLaunchAtLoginStatus()
            }.value
            guard let self else { return }
            self.applyLaunchAtLoginStatus(status, persistIfChanged: true)
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        guard !isUpdatingLaunchAtLogin else { return }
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

    public func toggleLaunchAtLogin() {
        setLaunchAtLogin(!launchAtLogin)
    }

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

    /// Persists the user-resized expanded Workbench window dimensions without triggering frame animations.
    public func setWorkbenchSize(_ size: CGSize) {
        let clamped = CGSize(
            width: max(640, size.width.rounded()),
            height: max(420, size.height.rounded())
        )
        guard abs(workbenchSize.width - clamped.width) >= 1 || abs(workbenchSize.height - clamped.height) >= 1 else {
            return
        }
        workbenchSize = clamped
        UserDefaults.standard.set(Double(clamped.width), forKey: Self.workbenchWidthDefaultsKey)
        UserDefaults.standard.set(Double(clamped.height), forKey: Self.workbenchHeightDefaultsKey)
    }

    // MARK: Selection & Cross-Tab Navigation

    public func selectProject(_ path: String?) {
        guard selectedProjectPath != path else { return }
        runtimeSessionTask?.cancel()
        incrementalWorkspaceTask?.cancel()
        sidebarRefreshTask?.cancel()
        selectedProjectPath = path
        config.selectedProjectPath = path
        persistConfig()
        selectedTaskId = nil
        runtimeCurrentTaskId = nil
        lastObservedRuntimeTaskId = nil
        selectedDocPath = nil
        selectedDocContent = ""
        lastLoadedDocTaskDir = nil
        selectedSpecPath = nil
        specCheckResult = nil
        upgradeActionResult = nil
        isUpgradePopoverOpen = false
        archivedTasks = []
        archivedLoadedForProject = nil
        journals = []
        memorySessions = []
        historyDirty = true
        historyLoadedForProject = nil
        refreshSelectedProjectDetails()
    }

    public func selectTask(_ id: String?) {
        guard selectedTaskId != id else { return }
        selectedTaskId = id
        selectedDocPath = nil
        selectedDocContent = ""
        lastLoadedDocTaskDir = nil
        if let firstDoc = selectedTask?.artifacts.documentPaths.first {
            loadDocument(firstDoc)
        }
        refreshSpecsAndGitForSelectedTaskIfNeeded()
    }

    public func selectChannel(_ id: String?) {
        guard selectedChannelId != id else { return }
        selectedChannelId = id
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
        docsSubMode = .projectSpecs
        selectedTab = .docsSpecs
    }

    public func openTaskDocInDocsTab(_ relativePath: String) {
        loadDocument(relativePath)
        docsSubMode = .taskDocs
        selectedTab = .docsSpecs
    }

    /// Routes Markdown links safely in-app so schemeless relative URLs NEVER leak to macOS Finder (`-50` paramErr).
    /// Returns `true` when handled internally (or gracefully suppressed with toast), `false` when SwiftUI should delegate
    /// to the system browser (`http`, `https`, `mailto`).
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

        // Extract raw filesystem/relative path without fragment or query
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

        // Build candidate normalized absolute paths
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

        // 1. Check if any candidate matches a known Project Spec
        for candidate in candidates {
            if let spec = specs.first(where: { ConfigStore.normalizePath($0.absolutePath) == candidate }) {
                openSpecInDocsTab(spec.relativePath)
                return true
            }
        }

        // 2. Check if any candidate lies inside the current task directory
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

        // 3. Open existing local file cleanly via URL(fileURLWithPath:)
        for candidate in candidates {
            if FileManager.default.fileExists(atPath: candidate) {
                openInEditor(path: candidate)
                return true
            }
        }

        // 4. Missing target: show localized toast and return true so Finder never receives a bad URL
        let displayName = URL(fileURLWithPath: rawPath).lastPathComponent
        let label = displayName.isEmpty ? rawPath : displayName
        showToast(l10n.t("Link target not found: \(label)", "未找到链接目标：\(label)"), isError: true)
        return true
    }

    // MARK: Refresh Pipeline (Equality-Guarded, Incremental FSEvents Routing, Lazy History)

    public func handleWorkspaceChange(_ batch: WorkspaceChangeBatch) {
        let plan = WorkspaceChangeClassifier.planRefresh(
            batch: batch,
            selectedProjectPath: selectedProjectPath,
            selectedTabIsHistory: selectedTab == .history
        )
        guard !plan.isEmpty else { return }

        if plan.refreshProjects {
            refreshAll()
            return
        }

        if plan.refreshChannels {
            refreshChannelsOnly()
        }

        if plan.refreshRuntimeSessionOnly {
            refreshRuntimeSessionsOnly()
        } else if plan.refreshActiveTasks || plan.refreshArchivedTasks {
            refreshSelectedProjectIncremental(
                refreshActiveTasks: plan.refreshActiveTasks,
                refreshArchivedTasks: plan.refreshArchivedTasks,
                refreshSpecsAndGit: plan.refreshSpecsAndGit,
                markHistoryDirty: plan.markHistoryDirty,
                refreshHistory: plan.refreshHistory
            )
        } else {
            if plan.refreshSpecsAndGit {
                refreshSpecsAndGitForSelectedTask(force: true)
            }
            if plan.markHistoryDirty {
                historyDirty = true
                if plan.refreshHistory {
                    refreshHistory()
                }
            }
        }

        let normalizedSelected = selectedProjectPath
            .map { ConfigStore.normalizePath($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let otherSidebarPaths: Set<String>
        if plan.refreshActiveTasks || plan.refreshArchivedTasks, let normalizedSelected {
            otherSidebarPaths = plan.refreshSidebarProjectPaths.subtracting([normalizedSelected])
        } else {
            otherSidebarPaths = plan.refreshSidebarProjectPaths
        }
        if !otherSidebarPaths.isEmpty {
            refreshSidebarProjects(paths: otherSidebarPaths)
        }
    }

    public func refreshAll(forceVersionProbe: Bool = false) {
        refreshTask?.cancel()
        projectDetailTask?.cancel()
        gitRefreshTask?.cancel()
        runtimeSessionTask?.cancel()
        incrementalWorkspaceTask?.cancel()
        sidebarRefreshTask?.cancel()
        if !isRefreshing { isRefreshing = true }
        let currentProvider = provider
        let roots = config.roots
        let dynamicProjects = config.dynamicProjects
        let preferredProjectPath = selectedProjectPath
        let shouldLoadHistory = (selectedTab == .history)
        let query = historyQuery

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

            if self.installedCLIVersion != cliVersion {
                self.installedCLIVersion = cliVersion
            }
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
                    shouldLoadHistory: shouldLoadHistory,
                    historyQuery: query
                )
                let channels = currentProvider.scanChannels()
                return (workspace, channels)
            }.value
            guard !Task.isCancelled else { return }

            if self.channels != channels { self.channels = channels }
            guard self.selectedProjectPath == targetProject else {
                if self.isRefreshing { self.isRefreshing = false }
                return
            }

            self.applyWorkspaceScanResult(workspace, projectPath: targetProject, historyQuery: query)
            if self.selectedSpecPath == nil || !self.specs.contains(where: { $0.relativePath == self.selectedSpecPath }) {
                self.selectedSpecPath = self.specs.first?.relativePath
            }
            if self.selectedChannelId == nil || !self.channels.contains(where: { $0.id == self.selectedChannelId }) {
                self.selectedChannelId = self.channels.first?.id
            }

            if let docPath = self.selectedDocPath ?? self.selectedTask?.artifacts.documentPaths.first {
                self.loadDocument(docPath, silentIfSamePath: true)
            } else {
                if self.selectedDocPath != nil { self.selectedDocPath = nil }
                if !self.selectedDocContent.isEmpty { self.selectedDocContent = "" }
                self.lastLoadedDocTaskDir = nil
            }

            if self.isRefreshing { self.isRefreshing = false }
        }
    }

    public func refreshSelectedProjectDetails() {
        projectDetailTask?.cancel()
        gitRefreshTask?.cancel()
        runtimeSessionTask?.cancel()
        incrementalWorkspaceTask?.cancel()
        sidebarRefreshTask?.cancel()
        let currentProvider = provider
        let targetProject = selectedProjectPath
        let preferredTaskId = selectedTaskId
        let shouldLoadHistory = (selectedTab == .history)
        let query = historyQuery

        projectDetailTask = Task { [weak self] in
            let workspace = await Task.detached(priority: .userInitiated) {
                Self.scanProjectWorkspace(
                    provider: currentProvider,
                    projectPath: targetProject,
                    preferredTaskId: preferredTaskId,
                    shouldLoadHistory: shouldLoadHistory,
                    historyQuery: query
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.selectedProjectPath == targetProject else { return }

            self.applyWorkspaceScanResult(workspace, projectPath: targetProject, historyQuery: query)
            self.selectedSpecPath = self.specs.first?.relativePath
            if let doc = self.selectedTask?.artifacts.documentPaths.first {
                self.loadDocument(doc)
            }
        }
    }

    private func applyWorkspaceScanResult(
        _ workspace: ProjectWorkspaceScanResult,
        projectPath: String?,
        historyQuery: String
    ) {
        if activeTasks != workspace.activeTasks { activeTasks = workspace.activeTasks }
        if archivedTasks != workspace.archivedTasks { archivedTasks = workspace.archivedTasks }
        archivedLoadedForProject = projectPath
        if specs != workspace.specs { specs = workspace.specs }
        if gitStatus != workspace.gitStatus { gitStatus = workspace.gitStatus }

        if let journals = workspace.journals,
           let memory = workspace.memorySessions {
            if self.journals != journals { self.journals = journals }
            if self.memorySessions != memory { self.memorySessions = memory }
            completedMemoryQuery = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            historyLoadedForProject = projectPath
            historyDirty = false
        } else {
            historyDirty = true
        }

        let runtimeTaskId = workspace.runtimeTaskId
        let previousRuntimeTaskId = lastObservedRuntimeTaskId
        if runtimeCurrentTaskId != runtimeTaskId {
            runtimeCurrentTaskId = runtimeTaskId
        }
        lastObservedRuntimeTaskId = runtimeTaskId

        let availableIds = activeTasks.map(\.id)
        let runtimeChanged = runtimeTaskId != nil && runtimeTaskId != previousRuntimeTaskId
        if autoFollowFocus, !isExpanded, runtimeChanged, let runtimeTaskId, availableIds.contains(runtimeTaskId) {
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

    private struct ProjectWorkspaceScanResult: Sendable {
        let activeTasks: [TaskSnapshot]
        let archivedTasks: [TaskSnapshot]
        let specs: [SpecDocument]
        let gitStatus: GitStatusSnapshot?
        let scannedWorktreePath: String?
        let runtimeTaskId: String?
        let journals: [WorkspaceJournal]?
        let memorySessions: [MemorySessionItem]?
    }

    private nonisolated static func scanProjectWorkspace(
        provider: HUDDataProvider,
        projectPath: String?,
        preferredTaskId: String?,
        shouldLoadHistory: Bool,
        historyQuery: String
    ) -> ProjectWorkspaceScanResult {
        let rawActive = projectPath.map { provider.scanActiveTasks($0) } ?? []
        let runtimeTaskDir = projectPath.flatMap { ProjectScanner.resolveCurrentTaskDir(projectPath: $0) }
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

    private func refreshRuntimeSessionsOnly() {
        guard let targetProject = selectedProjectPath else { return }
        runtimeSessionTask?.cancel()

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
            if self.autoFollowFocus, !self.isExpanded, runtimeChanged, let runtimeTaskId, availableIds.contains(runtimeTaskId) {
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

    private func refreshSelectedProjectIncremental(
        refreshActiveTasks: Bool,
        refreshArchivedTasks: Bool,
        refreshSpecsAndGit: Bool,
        markHistoryDirty: Bool,
        refreshHistory shouldRefreshHistory: Bool
    ) {
        guard let targetProject = selectedProjectPath else { return }
        incrementalWorkspaceTask?.cancel()
        if refreshActiveTasks {
            runtimeSessionTask?.cancel()
        }
        if refreshSpecsAndGit {
            gitRefreshTask?.cancel()
        }

        let currentProvider = provider
        let preferredTaskId = selectedTaskId
        let shouldScanArchive = refreshArchivedTasks || archivedLoadedForProject != targetProject
        let cachedArchived = archivedTasks
        let existingSpecs = specs
        let existingGit = gitStatus

        incrementalWorkspaceTask = Task { [weak self] in
            if refreshActiveTasks {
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
                    let specsAndGit = refreshSpecsAndGit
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
                if refreshSpecsAndGit {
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
                if self.autoFollowFocus, !self.isExpanded, runtimeChanged, let runtimeTaskId, availableIds.contains(runtimeTaskId) {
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
                if let docPath = self.selectedDocPath ?? self.selectedTask?.artifacts.documentPaths.first {
                    self.loadDocument(docPath, silentIfSamePath: true)
                } else {
                    if self.selectedDocPath != nil { self.selectedDocPath = nil }
                    if !self.selectedDocContent.isEmpty { self.selectedDocContent = "" }
                    self.lastLoadedDocTaskDir = nil
                }
                if self.selectedTask?.existingWorktreePath != result.scannedWorktreePath {
                    self.refreshSpecsAndGitForSelectedTaskIfNeeded()
                }
                self.patchSelectedProjectSummary(projectPath: targetProject)
            } else {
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
                if refreshSpecsAndGit {
                    self.refreshSpecsAndGitForSelectedTask(force: true)
                }
                self.patchSelectedProjectSummary(projectPath: targetProject)
            }

            if markHistoryDirty, let self {
                self.historyDirty = true
                if shouldRefreshHistory {
                    self.refreshHistory()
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

    private func refreshSidebarProjects(paths: Set<String>) {
        guard !paths.isEmpty else { return }
        let existingByPath = Dictionary(
            uniqueKeysWithValues: projects.map { (ConfigStore.normalizePath($0.path), $0) }
        )
        let targetPaths = paths
            .map { ConfigStore.normalizePath($0) }
            .filter { existingByPath[$0] != nil }
        guard !targetPaths.isEmpty else { return }

        sidebarRefreshTask?.cancel()
        sidebarRefreshTask = Task { [weak self] in
            let updatedInfos = await Task.detached(priority: .utility) {
                var infos: [String: ProjectInfo] = [:]
                for path in targetPaths {
                    infos[path] = ProjectScanner.scanProjectInfo(projectPath: path)
                }
                return infos
            }.value
            guard !Task.isCancelled, let self else { return }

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

    /// Re-scans Git status & spec coverage when switching to a task whose effective git directory
    /// differs from the currently loaded `gitStatus` (or unconditionally when `force` is `true`).
    private func refreshSpecsAndGitForSelectedTaskIfNeeded() {
        refreshSpecsAndGitForSelectedTask(force: false)
    }

    private func refreshSpecsAndGitForSelectedTask(force: Bool) {
        guard let targetProject = selectedProjectPath else { return }
        let desiredWorktree = selectedTask?.existingWorktreePath
        let desiredGitDir = desiredWorktree ?? ConfigStore.normalizePath(targetProject)
        gitRefreshTask?.cancel()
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

    public func refreshHistoryIfNeeded() {
        guard historyDirty || historyLoadedForProject != selectedProjectPath else { return }
        refreshHistory()
    }

    public func refreshHistory() {
        historyTask?.cancel()
        isLoadingHistory = true
        let currentProvider = provider
        let targetProject = selectedProjectPath
        let query = historyQuery

        historyTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                let archived = targetProject.map { currentProvider.scanArchivedTasks($0) } ?? []
                let journals = targetProject.map { currentProvider.scanJournals($0) } ?? []
                let memory = currentProvider.searchMemory(query, targetProject)
                return (archived, journals, memory)
            }.value
            guard !Task.isCancelled, let self else { return }

            if self.archivedTasks != result.0 { self.archivedTasks = result.0 }
            self.archivedLoadedForProject = targetProject
            if self.journals != result.1 { self.journals = result.1 }
            if self.memorySessions != result.2 { self.memorySessions = result.2 }
            self.completedMemoryQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.historyLoadedForProject = targetProject
            self.historyDirty = false
            self.isLoadingHistory = false
        }
    }

    public func refreshChannelsOnly() {
        let currentProvider = provider
        Task { [weak self] in
            let latest = await Task.detached(priority: .utility) {
                currentProvider.scanChannels()
            }.value
            guard let self else { return }
            if self.channels != latest {
                self.channels = latest
            }
            if self.selectedChannelId == nil || !latest.contains(where: { $0.id == self.selectedChannelId }) {
                self.selectedChannelId = latest.first?.id
            }
        }
    }

    // MARK: Documents & History Search

    public func loadDocument(_ relativePath: String, silentIfSamePath: Bool = false) {
        let sameDoc = (selectedDocPath == relativePath && lastLoadedDocTaskDir == selectedTaskDirectoryPath)
        if selectedDocPath != relativePath {
            selectedDocPath = relativePath
        }
        guard let taskDir = selectedTaskDirectoryPath else {
            if !selectedDocContent.isEmpty { selectedDocContent = "" }
            lastLoadedDocTaskDir = nil
            return
        }
        if !silentIfSamePath || !sameDoc {
            isLoadingDoc = true
        }
        let currentProvider = provider
        Task { [weak self] in
            let content = await Task.detached(priority: .userInitiated) {
                currentProvider.loadDocument(taskDir, relativePath)
            }.value
            guard let self, self.selectedDocPath == relativePath, self.selectedTaskDirectoryPath == taskDir else {
                return
            }
            let text = content ?? ""
            if self.selectedDocContent != text {
                self.selectedDocContent = text
            }
            self.lastLoadedDocTaskDir = taskDir
            if self.isLoadingDoc {
                self.isLoadingDoc = false
            }
        }
    }

    /// Loads any markdown document (`prd.md`, `design.md`, `implement.md`, `research/*.md`) for either an active or archived task.
    public func loadDocument(for task: TaskSnapshot, relativePath: String) async -> String {
        let currentProvider = provider
        let taskDir = task.taskDirectoryPath
        let content = await Task.detached(priority: .userInitiated) {
            currentProvider.loadDocument(taskDir, relativePath)
        }.value
        return content ?? ""
    }

    /// Loads structured conversation turns for a selected memory session on demand.
    public func loadMemorySession(for session: MemorySessionItem) async -> [MemoryExcerpt] {
        let currentProvider = provider
        return await Task.detached(priority: .userInitiated) {
            currentProvider.loadMemorySession(session)
        }.value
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
            showToast(l10n.t("Could not open \(url.lastPathComponent)", "无法打开 \(url.lastPathComponent)"), isError: true)
        }
    }

    public func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func searchHistory(_ query: String) {
        historyQuery = query
        searchTask?.cancel()
        let currentProvider = provider
        let projectPath = selectedProjectPath
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let results = await Task.detached(priority: .userInitiated) {
                currentProvider.searchMemory(query, projectPath)
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.memorySessions != results {
                self.memorySessions = results
            }
            self.completedMemoryQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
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

    public func runValidate() {
        runAction(.validate)
    }

    public func runStartTask() {
        runAction(.start)
    }

    public func runArchiveTask() {
        runAction(.archive)
    }

    // MARK: Spec Health & Safe Project Upgrade Actions

    public func runSpecCheck() {
        guard !isRunningSpecCheck else { return }
        guard let projectPath = selectedProject?.path else {
            showToast(l10n.t("Select a Trellis project first", "请先选择一个 Trellis 项目"), isError: true)
            return
        }
        isRunningSpecCheck = true
        let currentProvider = provider
        let specRefs = activeTasks.flatMap(\.artifacts.specRefs)
        let gitPath = selectedTask?.existingWorktreePath
        Task { [weak self] in
            let result = await currentProvider.runSpecCheck(projectPath)
            let refreshedSpecsAndGit = await Task.detached(priority: .userInitiated) {
                currentProvider.scanSpecsAndGit(projectPath, gitPath, specRefs)
            }.value
            guard let self else { return }
            self.isRunningSpecCheck = false
            guard self.selectedProject?.path == projectPath else { return }
            if self.selectedTask?.existingWorktreePath == gitPath {
                if self.specs != refreshedSpecsAndGit.0 { self.specs = refreshedSpecsAndGit.0 }
                if self.gitStatus != refreshedSpecsAndGit.1 { self.gitStatus = refreshedSpecsAndGit.1 }
            }
            self.specCheckResult = result
            if !result.success {
                let firstLine = (result.message.isEmpty ? result.stderr : result.message)
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map(String.init) ?? self.l10n.t("Spec check failed", "Spec 体检失败")
                self.showToast(firstLine, isError: true)
            }
        }
    }

    public func dismissSpecCheckResult() {
        specCheckResult = nil
    }

    public func runWorkflowCheck() {
        guard runningAction == nil else { return }
        guard let projectPath = selectedProject?.path else {
            showToast(l10n.t("Select a Trellis project first", "请先选择一个 Trellis 项目"), isError: true)
            return
        }
        runningAction = .workflowCheck
        let currentProvider = provider
        Task { [weak self] in
            let result = await currentProvider.runWorkflowCheck(projectPath)
            guard let self else { return }
            self.runningAction = nil
            guard self.selectedProject?.path == projectPath else { return }
            self.lastActionResult = result
            if result.success {
                let firstLine = result.message
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map(String.init)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = self.l10n.t("Workflow check passed", "工作流校验通过")
                self.showToast((firstLine?.isEmpty == false) ? firstLine! : fallback)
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

    public func copySpecCleanupPrompt() {
        guard let project = selectedProject else { return }
        let specRoot = (ConfigStore.normalizePath(project.path) as NSString)
            .appendingPathComponent(".trellis/spec")
        let specsForPrompt: [SpecDocument]
        if FileManager.default.fileExists(atPath: specRoot) {
            let specRefs = activeTasks.flatMap(\.artifacts.specRefs)
            let modifiedPaths = gitStatus?.modifiedPaths ?? []
            let freshSpecs = SpecAndGitAnalyzer.scanSpecs(
                projectPath: project.path,
                modifiedFiles: modifiedPaths,
                referencedSpecPaths: specRefs
            )
            if self.specs != freshSpecs {
                self.specs = freshSpecs
            }
            specsForPrompt = freshSpecs
        } else {
            specsForPrompt = specs
        }
        let limits = SpecAndGitAnalyzer.readSpecBudgetLimits(projectPath: project.path)
        let prompt = SpecAndGitAnalyzer.buildSpecCleanupPrompt(
            specs: specsForPrompt,
            projectName: project.name,
            limits: limits
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        showToast(l10n.t("Spec cleanup prompt copied", "已复制 Spec 清理提示词"))
    }

    /// Paths reported as user-modified during preview (or `.new` copies created during `--create-new`).
    public var upgradeConflictPaths: [String] {
        guard let result = upgradeActionResult else { return [] }
        switch result.action {
        case .trellisUpdateCreateNew:
            return TaskActionRunner.extractCreatedNewFilePaths(from: result.stdout)
        case .trellisUpdateDryRun:
            return TaskActionRunner.extractModifiedPreviewPaths(from: result.stdout)
        default:
            return []
        }
    }

    /// `.new` template copies actually written to disk by `trellis update --create-new`.
    public var upgradeCreatedNewPaths: [String] {
        guard let result = upgradeActionResult, result.action == .trellisUpdateCreateNew else {
            return []
        }
        return TaskActionRunner.extractCreatedNewFilePaths(from: result.stdout)
    }

    public func runUpdateDryRun() {
        runProjectUpdateAction(mode: .dryRunDiff)
    }

    public func runSafeProjectUpdate() {
        runProjectUpdateAction(mode: .safeSkip)
    }

    public func runCreateNewAndCopyMergePrompt() {
        runProjectUpdateAction(mode: .safeCreateNew)
    }

    public func copyMergeNewFilesPrompt(overridePaths: [String]? = nil) {
        guard let project = selectedProject else { return }
        let paths = overridePaths ?? upgradeCreatedNewPaths
        let prompt = TaskActionRunner.buildMergeNewFilesPrompt(
            projectName: project.name,
            conflictPaths: paths
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        showToast(l10n.t(
            paths.isEmpty ? "AI merge prompt copied" : "AI merge prompt copied (\(paths.count) file(s))",
            paths.isEmpty ? "已复制 AI 合并提示词" : "已复制 AI 合并提示词（共 \(paths.count) 个文件）"
        ))
    }

    private func runProjectUpdateAction(mode: TrellisUpdateMode) {
        guard !isRunningUpgradeAction && !isRunningBatchUpgrade else { return }
        guard let project = selectedProject else {
            showToast(l10n.t("Select a Trellis project first", "请先选择一个 Trellis 项目"), isError: true)
            return
        }
        let projectPath = project.path
        let projectName = project.name
        isRunningUpgradeAction = true
        let currentProvider = provider
        Task { [weak self] in
            let result = await currentProvider.runProjectUpdate(projectPath, mode)
            guard let self else { return }
            self.isRunningUpgradeAction = false
            guard self.selectedProject?.path == projectPath else { return }
            self.upgradeActionResult = result
            if result.success {
                switch mode {
                case .dryRunDiff:
                    break
                case .safeSkip:
                    self.showToast(self.l10n.t("Workspace Trellis updated", "工作区 Trellis 已安全升级"))
                    self.refreshAll(forceVersionProbe: true)
                case .safeCreateNew:
                    let createdPaths = TaskActionRunner.extractCreatedNewFilePaths(from: result.stdout)
                    if !createdPaths.isEmpty {
                        let prompt = TaskActionRunner.buildMergeNewFilesPrompt(
                            projectName: projectName,
                            conflictPaths: createdPaths
                        )
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                        self.showToast(self.l10n.t(
                            "Updated with \(createdPaths.count) .new file(s) — AI merge prompt copied",
                            "已升级并生成 \(createdPaths.count) 份 .new 副本，AI 合并提示词已复制"
                        ))
                    } else {
                        self.showToast(self.l10n.t("Workspace Trellis updated (no conflicts)", "工作区 Trellis 已升级（无冲突文件）"))
                    }
                    self.refreshAll(forceVersionProbe: true)
                }
            } else {
                let firstLine = (result.message.isEmpty ? result.stderr : result.message)
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map(String.init) ?? self.l10n.t("Trellis update failed", "Trellis 升级失败")
                self.showToast(firstLine, isError: true)
            }
        }
    }

    public func openUpgradePopover() {
        upgradePopoverMode = selectedProjectNeedsUpdate ? .current : .batch
        isUpgradePopoverOpen.toggle()
    }

    public func toggleBatchProjectSelection(_ projectPath: String) {
        if batchExcludedProjectPaths.contains(projectPath) {
            batchExcludedProjectPaths.remove(projectPath)
        } else {
            batchExcludedProjectPaths.insert(projectPath)
        }
    }

    public func runBatchUpgrade(createNew: Bool = true) {
        guard !isRunningBatchUpgrade && !isRunningUpgradeAction else { return }
        let targets = selectedBatchProjects
        guard !targets.isEmpty else {
            showToast(l10n.t("Select at least one outdated workspace", "请至少勾选一个可升级工作区"), isError: true)
            return
        }

        isRunningBatchUpgrade = true
        inspectedBatchProjectPath = nil
        batchUpdateItems = targets.map { project in
            BatchProjectUpdateItem(
                projectName: project.name,
                projectPath: project.path,
                fromVersion: project.trellisVersion,
                state: .pending
            )
        }

        let mode: TrellisUpdateMode = createNew ? .safeCreateNew : .safeSkip
        let currentProvider = provider

        Task { [weak self] in
            guard let self else { return }
            for idx in self.batchUpdateItems.indices {
                let targetPath = self.batchUpdateItems[idx].projectPath
                self.batchUpdateItems[idx].state = .running

                let result = await currentProvider.runProjectUpdate(targetPath, mode)
                guard idx < self.batchUpdateItems.count,
                      self.batchUpdateItems[idx].projectPath == targetPath else { continue }

                self.batchUpdateItems[idx].result = result
                if result.success {
                    let conflicts = createNew ? TaskActionRunner.extractCreatedNewFilePaths(from: result.stdout) : []
                    self.batchUpdateItems[idx].conflictPaths = conflicts
                    self.batchUpdateItems[idx].state = conflicts.isEmpty ? .succeededClean : .succeededWithNewFiles
                } else {
                    self.batchUpdateItems[idx].state = .failed
                }
            }

            self.isRunningBatchUpgrade = false
            let succeeded = self.batchUpdateItems.filter {
                $0.state == .succeededClean || $0.state == .succeededWithNewFiles
            }.count
            let failed = self.batchUpdateItems.filter { $0.state == .failed }.count
            let conflictItems = self.batchConflictItems

            if createNew && !conflictItems.isEmpty {
                let prompt = TaskActionRunner.buildBatchMergeNewFilesPrompt(items: self.batchUpdateItems)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prompt, forType: .string)
                let totalNewFiles = conflictItems.reduce(0) { $0 + $1.conflictPaths.count }
                self.showToast(self.l10n.t(
                    "Updated \(succeeded) workspace(s); \(totalNewFiles) .new file(s) across \(conflictItems.count) repo(s) — AI merge prompt copied",
                    "已完成 \(succeeded) 个工作区升级（\(conflictItems.count) 个项目含 \(totalNewFiles) 份 .new，跨项目 AI 合并提示词已复制）"
                ), isError: failed > 0)
            } else if failed > 0 {
                self.showToast(self.l10n.t(
                    "Batch update finished: \(succeeded) succeeded, \(failed) failed",
                    "批量升级完成：\(succeeded) 个成功，\(failed) 个失败"
                ), isError: true)
            } else {
                self.showToast(self.l10n.t(
                    "Updated \(succeeded) workspace(s) cleanly",
                    "已完成 \(succeeded) 个工作区一键升级（全部无冲突）"
                ))
            }

            self.refreshAll(forceVersionProbe: true)
        }
    }

    public func copyBatchMergeNewFilesPrompt() {
        let prompt = TaskActionRunner.buildBatchMergeNewFilesPrompt(items: batchUpdateItems)
        let count = batchConflictItems.reduce(0) { $0 + $1.conflictPaths.count }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        showToast(l10n.t(
            "Batch AI merge prompt copied (\(count) .new file(s))",
            "已复制跨项目 AI 合并提示词（共 \(count) 份 .new）"
        ))
    }

    public func copySingleBatchItemMergePrompt(_ item: BatchProjectUpdateItem) {
        let prompt = TaskActionRunner.buildMergeNewFilesPrompt(
            projectName: item.projectName,
            conflictPaths: item.conflictPaths
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        showToast(l10n.t(
            "AI merge prompt copied for \(item.projectName)",
            "已复制 \(item.projectName) 的 AI 合并提示词"
        ))
    }

    public func copyInteractiveUpdateCommand() {
        guard let projectPath = selectedProject?.path else { return }
        let quotedPath = HookInstaller.shellSingleQuote(projectPath)
        let cmd = "cd \(quotedPath) && trellis update --migrate"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        showToast(l10n.t("Interactive update command copied", "已复制终端交互升级命令"))
    }

    private func runAction(_ action: ActionKind) {
        guard runningAction == nil else { return }
        guard let task = selectedTask else {
            showToast(l10n.t("Select an active task first", "请先选择一个活跃任务"), isError: true)
            return
        }
        runningAction = action
        let currentProvider = provider
        let projectPath = task.projectPath
        let taskDir = task.dir
        let allowEmptyContext = (action == .start) && !task.workflowDefinition.requiresContextCuration

        Task { [weak self] in
            let result = await currentProvider.runTaskAction(action, projectPath, taskDir, allowEmptyContext)
            guard let self else { return }
            self.runningAction = nil
            self.lastActionResult = result
            if result.success {
                let verb: String = switch action {
                case .validate: self.l10n.t("Validation passed", "校验通过")
                case .start: self.l10n.t("Task started", "任务已启动")
                case .archive: self.l10n.t("Task archived", "任务已归档")
                default: self.l10n.t("Action succeeded", "操作成功")
                }
                self.showToast(result.message.isEmpty ? verb : result.message)
                self.historyDirty = true
                self.refreshAll()
            } else {
                let detail = result.message.isEmpty ? result.stderr : result.message
                let firstLine = detail.split(whereSeparator: \.isNewline).first.map(String.init)
                    ?? self.l10n.t("Action failed", "操作失败")
                self.showToast(firstLine, isError: true)
            }
        }
    }

    // MARK: Hook Event Ingestion (from HUDUnixSocketServer / Inbox)

    public func ingestHookEvent(_ event: HookEvent) {
        let rawProject = event.project
        let isKnownCanonicalProject = projects.contains(where: { $0.path == rawProject })

        let normalizedProject = isKnownCanonicalProject
            ? rawProject
            : (WorktreeResolver.resolveTrellisProject(for: rawProject)?.trellisRoot
                ?? ConfigStore.normalizePath(rawProject))
        var normalizedEvent = event
        normalizedEvent.project = normalizedProject

        // Short-circuit in memory before touching FileManager
        if !isKnownCanonicalProject,
           !projects.contains(where: { $0.path == normalizedProject }),
           !config.dynamicProjects.contains(normalizedProject),
           !normalizedProject.isEmpty {
            let trellisTasksPath = URL(fileURLWithPath: normalizedProject).appendingPathComponent(".trellis/tasks").path
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: trellisTasksPath, isDirectory: &isDir), isDir.boolValue {
                config.dynamicProjects.append(normalizedProject)
                persistConfig()
                refreshAll()
            }
        }

        let applied = sessionRegistry.apply(normalizedEvent)
        guard applied else { return }

        rebuildSessionSnapshot()

        // Emit macOS notification when entering an attention-required state
        if let session = activeSessions.first(where: { $0.sessionId == normalizedEvent.sessionId }),
           session.status.isAttentionRequired {
            let eventDate = session.updatedAt
            let lastAlert = alertedSessionTimestamps[session.sessionId]
            if lastAlert == nil || eventDate.timeIntervalSince(lastAlert!) > 5 {
                alertedSessionTimestamps[session.sessionId] = eventDate
                onAttentionAlert?(session)
            }
        }

        // Auto-follow focus only while the workbench is collapsed. Inspecting a task must stay pinned.
        if WorkspaceSelectionPolicy.shouldFollowHookFocus(
            autoFollowFocus: config.autoFollowFocus,
            isInspecting: isExpanded,
            currentProjectPath: selectedProjectPath,
            hookProjectPath: normalizedProject,
            knownProjectPaths: projects.map(\.path)
        ) {
            selectedProjectPath = normalizedProject
            refreshSelectedProjectDetails()
        }
        if config.autoFollowFocus, !isExpanded, let taskId = normalizedEvent.taskId,
           let match = activeTasks.first(where: { $0.dir == taskId || $0.record.id == taskId }),
           selectedTaskId != match.id {
            selectedTaskId = match.id
            refreshSpecsAndGitForSelectedTaskIfNeeded()
        }
    }

    @discardableResult
    public func pruneStaleSessions(now: Date = Date()) -> Bool {
        let before = sessionRegistry.allSessionsSorted()
        sessionRegistry.prune(now: now)
        let after = sessionRegistry.allSessionsSorted()
        guard before != after else { return false }
        rebuildSessionSnapshot()
        return true
    }

    private func rebuildSessionSnapshot() {
        let snapshot = FocusEngine.buildFocusSnapshot(
            tasks: activeTasks,
            registry: sessionRegistry,
            previousFocusKey: selectedTaskId
        )
        let nextActivities = Array(snapshot.recentActivities.prefix(Self.maxActivityHistory))
        if activeSessions != snapshot.activeSessions {
            activeSessions = snapshot.activeSessions
        }
        if recentActivities != nextActivities {
            recentActivities = nextActivities
        }
        if focusSnapshot.focusedTaskKey != snapshot.focusedTaskKey
            || focusSnapshot.focusedProjectPath != snapshot.focusedProjectPath
            || focusSnapshot.focusedSessionId != snapshot.focusedSessionId
            || focusSnapshot.status != snapshot.status
            || focusSnapshot.attentionCount != snapshot.attentionCount
            || focusSnapshot.activeSessions != snapshot.activeSessions
            || focusSnapshot.recentActivities != snapshot.recentActivities {
            focusSnapshot = snapshot
        }
    }

    // MARK: Watched Roots & Hook Configuration (Settings)

    public func addRootFolderInteractive() {
        onModalPresentationChanged?(true)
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
                self.onModalPresentationChanged?(false)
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
        historyDirty = true
        refreshAll()
        showToast(l10n.t("Scanning watched folders…", "正在重新扫描目录…"))
    }

    public func refreshHookStatuses() {
        let currentProvider = provider
        Task { [weak self] in
            let latest = await Task.detached(priority: .utility) {
                currentProvider.getHookStatuses()
            }.value
            guard let self else { return }
            if self.hookStatuses != latest {
                self.hookStatuses = latest
            }
        }
    }

    public func setHookEnabled(_ enabled: Bool, for agent: AgentKind) {
        guard updatingHookAgent == nil else { return }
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

    // MARK: Toast Helpers

    public func showToast(_ message: String, isError: Bool = false) {
        toastDismissTask?.cancel()
        let toast = StatusToast(message: message, isError: isError)
        statusToast = toast
        let duration: Duration = isError ? .seconds(4.5) : .seconds(2.2)
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.statusToast?.id == toast.id else { return }
            self.statusToast = nil
        }
    }

    public func dismissToast() {
        toastDismissTask?.cancel()
        statusToast = nil
    }

    // MARK: Config Persistence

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
