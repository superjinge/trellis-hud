import AppKit
import Foundation
import Observation
import TrellisCore

/// Owns CLI version drift, spec health checks, single-project upgrade, batch upgrade, and merge prompts.
/// Communicates outward strictly via narrow closures (no back-reference to `HUDStore`).
@Observable
@MainActor
public final class HUDUpgradeStore {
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

    private let provider: HUDDataProvider
    private var specCheckTask: Task<Void, Never>?
    private var upgradeTask: Task<Void, Never>?
    private var batchUpgradeTask: Task<Void, Never>?
    private var specCheckGeneration: Int = 0
    private var upgradeGeneration: Int = 0

    var l10n: @MainActor () -> L10n = { L10n(language: .system) }
    var onToast: (@MainActor (String, Bool) -> Void)?
    var onRefreshAll: (@MainActor (Bool) -> Void)?
    var onSpecsAndGitUpdated: (@MainActor (String, String?, [SpecDocument], GitStatusSnapshot?) -> Void)?
    var onSpecsReplaced: (@MainActor ([SpecDocument]) -> Void)?
    var beginMutation: (@MainActor (ProjectScopedMutationState.MutationRequest) -> Int?)?
    var finishMutation: (@MainActor (Int) -> Void)?
    var onCloseUpgradePopover: (@MainActor () -> Void)?
    var onToggleUpgradePopover: (@MainActor () -> Void)?
    var getProjects: @MainActor () -> [ProjectInfo] = { [] }
    var getSelectedProject: @MainActor () -> ProjectInfo? = { nil }
    var getSelectedTaskWorktreePath: @MainActor () -> String? = { nil }
    var getActiveSpecRefs: @MainActor () -> [String] = { [] }
    var getCurrentSpecs: @MainActor () -> [SpecDocument] = { [] }
    var getCurrentGitStatus: @MainActor () -> GitStatusSnapshot? = { nil }

    public init(provider: HUDDataProvider) {
        self.provider = provider
    }

    public func resetForProjectChange() {
        specCheckGeneration += 1
        upgradeGeneration += 1
        specCheckTask?.cancel()
        specCheckTask = nil
        upgradeTask?.cancel()
        upgradeTask = nil
        isRunningSpecCheck = false
        isRunningUpgradeAction = false
        specCheckResult = nil
        upgradeActionResult = nil
        if let onCloseUpgradePopover {
            onCloseUpgradePopover()
        } else {
            isUpgradePopoverOpen = false
        }
    }

    public func resetBatchUpgrade() {
        guard !isRunningBatchUpgrade else { return }
        batchUpdateItems = []
        inspectedBatchProjectPath = nil
    }

    // MARK: Derived Version Drift & Batch Selection State

    public func versionDrift(for project: ProjectInfo) -> TrellisVersionDrift {
        TrellisVersionComparator.compare(
            projectVersion: project.trellisVersion,
            cliVersion: installedCLIVersion
        )
    }

    public var selectedProjectVersionDrift: TrellisVersionDrift {
        guard let project = getSelectedProject() else { return .unknown }
        return versionDrift(for: project)
    }

    public var selectedProjectNeedsUpdate: Bool {
        let drift = selectedProjectVersionDrift
        return drift == .outdated || drift == .differentChannel
    }

    public var outdatedProjects: [ProjectInfo] {
        getProjects().filter { project in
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

    // MARK: Spec Health & Cleanup

    public func runSpecCheck() {
        guard !isRunningSpecCheck else { return }
        guard let projectPath = getSelectedProject()?.path else {
            onToast?(l10n().t("Select a Trellis project first", "请先选择一个 Trellis 项目"), true)
            return
        }
        let mutationGen: Int?
        if let beginMutation {
            guard let acquired = beginMutation(.specCheck(projectPath: projectPath)) else { return }
            mutationGen = acquired
        } else {
            mutationGen = nil
        }

        specCheckTask?.cancel()
        specCheckGeneration += 1
        let gen = specCheckGeneration
        specCheckResult = nil
        isRunningSpecCheck = true
        let currentProvider = provider
        let specRefs = getActiveSpecRefs()
        let gitPath = getSelectedTaskWorktreePath()
        specCheckTask = Task { [weak self] in
            let result = await currentProvider.runSpecCheck(projectPath)
            let refreshedSpecsAndGit: ([SpecDocument], GitStatusSnapshot?)?
            if !Task.isCancelled {
                refreshedSpecsAndGit = await Task.detached(priority: .userInitiated) {
                    currentProvider.scanSpecsAndGit(projectPath, gitPath, specRefs)
                }.value
            } else {
                refreshedSpecsAndGit = nil
            }
            guard let self else { return }
            if let mutationGen {
                self.finishMutation?(mutationGen)
            }
            guard !Task.isCancelled, self.specCheckGeneration == gen else { return }
            self.isRunningSpecCheck = false
            self.specCheckTask = nil
            guard self.getSelectedProject()?.path == projectPath else { return }
            if let refreshedSpecsAndGit {
                self.onSpecsAndGitUpdated?(projectPath, gitPath, refreshedSpecsAndGit.0, refreshedSpecsAndGit.1)
            }
            self.specCheckResult = result
            if !result.success {
                let firstLine = (result.message.isEmpty ? result.stderr : result.message)
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map(String.init) ?? self.l10n().t("Spec check failed", "Spec 体检失败")
                self.onToast?(firstLine, true)
            }
        }
    }

    public func dismissSpecCheckResult() {
        specCheckResult = nil
    }

    public func copySpecCleanupPrompt() {
        guard let project = getSelectedProject() else { return }
        let specRoot = (ConfigStore.normalizePath(project.path) as NSString)
            .appendingPathComponent(".trellis/spec")
        let specsForPrompt: [SpecDocument]
        if FileManager.default.fileExists(atPath: specRoot) {
            let specRefs = getActiveSpecRefs()
            let modifiedPaths = getCurrentGitStatus()?.modifiedPaths ?? []
            let freshSpecs = SpecAndGitAnalyzer.scanSpecs(
                projectPath: project.path,
                modifiedFiles: modifiedPaths,
                referencedSpecPaths: specRefs
            )
            onSpecsReplaced?(freshSpecs)
            specsForPrompt = freshSpecs
        } else {
            specsForPrompt = getCurrentSpecs()
        }
        let limits = SpecAndGitAnalyzer.readSpecBudgetLimits(projectPath: project.path)
        let prompt = SpecAndGitAnalyzer.buildSpecCleanupPrompt(
            specs: specsForPrompt,
            projectName: project.name,
            limits: limits
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        onToast?(l10n().t("Spec cleanup prompt copied", "已复制 Spec 清理提示词"), false)
    }

    // MARK: Single & Batch Upgrades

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
        guard let project = getSelectedProject() else { return }
        let paths = overridePaths ?? upgradeCreatedNewPaths
        let prompt = TaskActionRunner.buildMergeNewFilesPrompt(
            projectName: project.name,
            conflictPaths: paths
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        onToast?(l10n().t(
            paths.isEmpty ? "AI merge prompt copied" : "AI merge prompt copied (\(paths.count) file(s))",
            paths.isEmpty ? "已复制 AI 合并提示词" : "已复制 AI 合并提示词（共 \(paths.count) 个文件）"
        ), false)
    }

    private func runProjectUpdateAction(mode: TrellisUpdateMode) {
        guard !isRunningUpgradeAction && !isRunningBatchUpgrade else { return }
        guard let project = getSelectedProject() else {
            onToast?(l10n().t("Select a Trellis project first", "请先选择一个 Trellis 项目"), true)
            return
        }
        let projectPath = project.path
        let projectName = project.name
        let mutationGen: Int?
        if let beginMutation {
            guard let acquired = beginMutation(.singleUpgrade(mode, projectPath: projectPath)) else { return }
            mutationGen = acquired
        } else {
            mutationGen = nil
        }

        upgradeTask?.cancel()
        upgradeGeneration += 1
        let gen = upgradeGeneration
        isRunningUpgradeAction = true
        let currentProvider = provider
        upgradeTask = Task { [weak self] in
            let result = await currentProvider.runProjectUpdate(projectPath, mode)
            guard let self else { return }
            if let mutationGen {
                self.finishMutation?(mutationGen)
            }
            guard !Task.isCancelled, self.upgradeGeneration == gen else { return }
            self.isRunningUpgradeAction = false
            self.upgradeTask = nil
            guard self.getSelectedProject()?.path == projectPath else { return }
            self.upgradeActionResult = result
            if result.success {
                switch mode {
                case .dryRunDiff:
                    break
                case .safeSkip:
                    self.onToast?(self.l10n().t("Workspace Trellis updated", "工作区 Trellis 已安全升级"), false)
                    self.onRefreshAll?(true)
                case .safeCreateNew:
                    let createdPaths = TaskActionRunner.extractCreatedNewFilePaths(from: result.stdout)
                    if !createdPaths.isEmpty {
                        let prompt = TaskActionRunner.buildMergeNewFilesPrompt(
                            projectName: projectName,
                            conflictPaths: createdPaths
                        )
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                        self.onToast?(self.l10n().t(
                            "Updated with \(createdPaths.count) .new file(s) — AI merge prompt copied",
                            "已升级并生成 \(createdPaths.count) 份 .new 副本，AI 合并提示词已复制"
                        ), false)
                    } else {
                        self.onToast?(self.l10n().t("Workspace Trellis updated (no conflicts)", "工作区 Trellis 已升级（无冲突文件）"), false)
                    }
                    self.onRefreshAll?(true)
                }
            } else {
                let firstLine = (result.message.isEmpty ? result.stderr : result.message)
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map(String.init) ?? self.l10n().t("Trellis update failed", "Trellis 升级失败")
                self.onToast?(firstLine, true)
            }
        }
    }

    public func openUpgradePopover() {
        if !isRunningBatchUpgrade,
           !batchUpdateItems.isEmpty,
           batchUpdateItems.allSatisfy({ $0.state == .succeededClean && $0.conflictPaths.isEmpty }) {
            resetBatchUpgrade()
        }
        upgradePopoverMode = selectedProjectNeedsUpdate ? .current : .batch
        if let onToggleUpgradePopover {
            onToggleUpgradePopover()
        } else {
            isUpgradePopoverOpen.toggle()
        }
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
            onToast?(l10n().t("Select at least one outdated workspace", "请至少勾选一个可升级工作区"), true)
            return
        }
        let mutationGen: Int?
        if let beginMutation {
            guard let acquired = beginMutation(.batchUpgrade(projectPaths: targets.map(\.path))) else { return }
            mutationGen = acquired
        } else {
            mutationGen = nil
        }

        batchUpgradeTask?.cancel()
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

        batchUpgradeTask = Task { [weak self] in
            guard let self else { return }
            for idx in self.batchUpdateItems.indices {
                guard !Task.isCancelled else { break }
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

            if let mutationGen {
                self.finishMutation?(mutationGen)
            }
            self.isRunningBatchUpgrade = false
            self.batchUpgradeTask = nil
            guard !Task.isCancelled else { return }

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
                self.onToast?(self.l10n().t(
                    "Updated \(succeeded) workspace(s); \(totalNewFiles) .new file(s) across \(conflictItems.count) repo(s) — AI merge prompt copied",
                    "已完成 \(succeeded) 个工作区升级（\(conflictItems.count) 个项目含 \(totalNewFiles) 份 .new，跨项目 AI 合并提示词已复制）"
                ), failed > 0)
            } else if failed > 0 {
                self.onToast?(self.l10n().t(
                    "Batch update finished: \(succeeded) succeeded, \(failed) failed",
                    "批量升级完成：\(succeeded) 个成功，\(failed) 个失败"
                ), true)
            } else {
                self.onToast?(self.l10n().t(
                    "Updated \(succeeded) workspace(s) cleanly",
                    "已完成 \(succeeded) 个工作区一键升级（全部无冲突）"
                ), false)
            }

            self.onRefreshAll?(true)
        }
    }

    public func copyBatchMergeNewFilesPrompt() {
        let prompt = TaskActionRunner.buildBatchMergeNewFilesPrompt(items: batchUpdateItems)
        let count = batchConflictItems.reduce(0) { $0 + $1.conflictPaths.count }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        onToast?(l10n().t(
            "Batch AI merge prompt copied (\(count) .new file(s))",
            "已复制跨项目 AI 合并提示词（共 \(count) 份 .new）"
        ), false)
    }

    public func copySingleBatchItemMergePrompt(_ item: BatchProjectUpdateItem) {
        let prompt = TaskActionRunner.buildMergeNewFilesPrompt(
            projectName: item.projectName,
            conflictPaths: item.conflictPaths
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        onToast?(l10n().t(
            "AI merge prompt copied for \(item.projectName)",
            "已复制 \(item.projectName) 的 AI 合并提示词"
        ), false)
    }

    public func copyInteractiveUpdateCommand() {
        guard let projectPath = getSelectedProject()?.path else { return }
        let quotedPath = HookInstaller.shellSingleQuote(projectPath)
        let cmd = "cd \(quotedPath) && trellis update --migrate"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        onToast?(l10n().t("Interactive update command copied", "已复制终端交互升级命令"), false)
    }
}
