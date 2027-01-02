import Foundation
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
    public var health: HookInstallHealth
    public var diagnostic: String?

    public init(
        agent: AgentKind,
        installed: Bool,
        configExists: Bool,
        configPath: String,
        isSupported: Bool = true,
        detail: String? = nil,
        health: HookInstallHealth = .missing,
        diagnostic: String? = nil
    ) {
        self.agent = agent
        self.installed = installed
        self.configExists = configExists
        self.configPath = configPath
        self.isSupported = isSupported
        self.detail = detail
        self.health = health
        self.diagnostic = diagnostic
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
    public var loadContextManifests: @Sendable (TaskSnapshot) -> [ContextManifestItem]
    public var loadWorkerLog: @Sendable (String, String) -> ChannelWorkerLogSnapshot
    public var interruptChannelWorker: @Sendable (String, String, ChannelScope, String, String, String) async -> ActionResult
    public var killChannelWorker: @Sendable (String, String, ChannelScope, String, Bool) async -> ActionResult
    public var sendChannelMessage: @Sendable (String, String, ChannelScope, String, [String], String) async -> ActionResult
    public var postChannelThread: @Sendable (String, String, ChannelScope, String, String, String, String?, String?, String?) async -> ActionResult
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
        loadContextManifests: @escaping @Sendable (TaskSnapshot) -> [ContextManifestItem] = {
            ProjectScanner.loadContextManifests(task: $0)
        },
        loadWorkerLog: @escaping @Sendable (String, String) -> ChannelWorkerLogSnapshot = { dirPath, workerId in
            ChannelReader.loadWorkerLogTail(channelDirPath: dirPath, workerId: workerId)
        },
        interruptChannelWorker: @escaping @Sendable (String, String, ChannelScope, String, String, String) async -> ActionResult = { _, _, _, _, _, _ in
            ActionResult(success: false, action: .interruptWorker, exitCode: 1, message: "Not configured")
        },
        killChannelWorker: @escaping @Sendable (String, String, ChannelScope, String, Bool) async -> ActionResult = { _, _, _, _, _ in
            ActionResult(success: false, action: .killWorker, exitCode: 1, message: "Not configured")
        },
        sendChannelMessage: @escaping @Sendable (String, String, ChannelScope, String, [String], String) async -> ActionResult = { _, _, _, _, _, _ in
            ActionResult(success: false, action: .sendChannelMessage, exitCode: 1, message: "Not configured")
        },
        postChannelThread: @escaping @Sendable (String, String, ChannelScope, String, String, String, String?, String?, String?) async -> ActionResult = { _, _, _, _, _, _, _, _, _ in
            ActionResult(success: false, action: .postChannelThread, exitCode: 1, message: "Not configured")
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
        self.loadContextManifests = loadContextManifests
        self.loadWorkerLog = loadWorkerLog
        self.interruptChannelWorker = interruptChannelWorker
        self.killChannelWorker = killChannelWorker
        self.sendChannelMessage = sendChannelMessage
        self.postChannelThread = postChannelThread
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
                ChannelReader.scanChannels(projectPath: nil, includeEphemeral: false, maxRecentMessages: 120)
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
            loadContextManifests: { task in
                ProjectScanner.loadContextManifests(task: task)
            },
            loadWorkerLog: { dirPath, workerId in
                ChannelReader.loadWorkerLogTail(channelDirPath: dirPath, workerId: workerId)
            },
            interruptChannelWorker: { projectPath, channel, scope, worker, asSender, message in
                await actionRunner.interruptWorker(
                    projectPath: projectPath,
                    channel: channel,
                    scope: scope,
                    worker: worker,
                    asSender: asSender,
                    message: message
                )
            },
            killChannelWorker: { projectPath, channel, scope, worker, force in
                await actionRunner.killWorker(
                    projectPath: projectPath,
                    channel: channel,
                    scope: scope,
                    worker: worker,
                    force: force
                )
            },
            sendChannelMessage: { projectPath, channel, scope, asSender, toWorkers, text in
                await actionRunner.sendChannelMessage(
                    projectPath: projectPath,
                    channel: channel,
                    scope: scope,
                    asSender: asSender,
                    toWorkers: toWorkers,
                    text: text
                )
            },
            postChannelThread: { projectPath, channel, scope, asSender, thread, action, status, summary, text in
                await actionRunner.postForumThread(
                    projectPath: projectPath,
                    channel: channel,
                    scope: scope,
                    asSender: asSender,
                    thread: thread,
                    action: action,
                    status: status,
                    summary: summary,
                    text: text
                )
            },
            getHookStatuses: {
                installer.allStatuses().map { st in
                    AgentHookStatusInfo(
                        agent: st.agent,
                        installed: st.installed,
                        configExists: st.configExists,
                        configPath: st.configPath,
                        isSupported: true,
                        detail: st.agent == .antigravity ? "Hooks + trellis mem" : nil,
                        health: st.health,
                        diagnostic: st.diagnostic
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
                    detail: st.agent == .antigravity ? "Hooks + trellis mem" : nil,
                    health: st.health,
                    diagnostic: st.diagnostic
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
