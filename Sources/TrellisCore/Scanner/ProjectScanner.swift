import Foundation
import os

/// Discovers Trellis projects and scans active/archived tasks, artifacts, real Markdown checklists,
/// and accurate workflow phases.
public enum ProjectScanner: Sendable {
    private struct FileStatSignature: Equatable, Sendable {
        let mtime: Date
        let size: UInt64
    }

    private struct ArchiveTaskSignature: Equatable, Sendable {
        let taskDirMtime: Date?
        let trackedFiles: [String: FileStatSignature]
        let researchDirMtime: Date?
        let researchFiles: [String: FileStatSignature]
    }

    private struct CachedArchiveTask: Sendable {
        let signature: ArchiveTaskSignature
        let workflowCacheKey: String
        let snapshot: TaskSnapshot
    }

    private static let archiveCache = OSAllocatedUnfairLock(
        initialState: [String: [String: CachedArchiveTask]]()
    )

    /// Clears cached archived-task snapshots (invoked on manual force refresh and tests).
    public static func clearArchiveCache() {
        archiveCache.withLock { $0.removeAll() }
    }
    public static let skippedDirectories: Set<String> = [
        ".git",
        "node_modules",
        "target",
        ".build",
        "build",
        "dist",
        ".next",
        "__pycache__",
        "DerivedData",
    ]

    private static let maxDocumentBytes = 512 * 1024

    // MARK: - Project Discovery

    /// Performs a breadth-first search under each root (up to `maxDepth`) to find Trellis projects
    /// containing `.trellis/tasks/`. Deduplicates canonical directory paths to prevent symlink cycles
    /// and continues descending inside discovered projects to find nested monorepo sub-projects.
    public static func discoverProjects(roots: [String], maxDepth: Int = 3) -> [ProjectInfo] {
        let fm = FileManager.default
        var seenProjects = Set<String>()
        var visitedDirs = Set<String>()
        var discovered: [ProjectInfo] = []

        for rawRoot in roots {
            let rootPath = ConfigStore.normalizePath(rawRoot)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: rootPath, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            guard visitedDirs.insert(rootPath).inserted else {
                continue
            }

            var queue: [(path: String, depth: Int)] = [(rootPath, 0)]
            var head = 0

            while head < queue.count {
                let current = queue[head]
                head += 1

                if current.depth > maxDepth {
                    continue
                }

                let tasksDir = (current.path as NSString).appendingPathComponent(".trellis/tasks")
                var tasksIsDir: ObjCBool = false
                if fm.fileExists(atPath: tasksDir, isDirectory: &tasksIsDir), tasksIsDir.boolValue {
                    let resolvedRoot = WorktreeResolver.resolveTrellisProject(for: current.path)?.trellisRoot ?? current.path
                    if seenProjects.insert(resolvedRoot).inserted {
                        discovered.append(scanProjectInfo(projectPath: resolvedRoot))
                    }
                }

                guard current.depth < maxDepth else { continue }
                guard let children = try? fm.contentsOfDirectory(atPath: current.path) else {
                    continue
                }

                for entry in children {
                    if entry.hasPrefix(".") || skippedDirectories.contains(entry) {
                        continue
                    }
                    let rawChildPath = (current.path as NSString).appendingPathComponent(entry)
                    let canonicalChild = ConfigStore.normalizePath(rawChildPath)
                    var childIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: canonicalChild, isDirectory: &childIsDir), childIsDir.boolValue else {
                        continue
                    }
                    guard visitedDirs.insert(canonicalChild).inserted else {
                        continue
                    }
                    queue.append((canonicalChild, current.depth + 1))
                }
            }
        }

        return discovered.sorted { lhs, rhs in
            let lDate = lhs.lastActivity ?? .distantPast
            let rDate = rhs.lastActivity ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Computes summary metadata (`ProjectInfo`) for a single Trellis project directory.
    public static func scanProjectInfo(projectPath: String) -> ProjectInfo {
        let normalized = ConfigStore.normalizePath(projectPath)
        let active = scanActiveTasks(projectPath: normalized)
        let archivedCount = countArchivedTasks(projectPath: normalized)
        let lastActivity = active.map(\.mtime).max()
        let name = URL(fileURLWithPath: normalized).lastPathComponent
        let version = readTrellisVersion(projectPath: normalized)

        return ProjectInfo(
            name: name,
            path: normalized,
            activeTaskCount: active.count,
            archivedTaskCount: archivedCount,
            lastActivity: lastActivity == .distantPast ? nil : lastActivity,
            trellisVersion: version
        )
    }

    /// Reads `<projectPath>/.trellis/.version` if present and non-empty.
    public static func readTrellisVersion(projectPath: String) -> String? {
        let versionFile = (projectPath as NSString).appendingPathComponent(".trellis/.version")
        guard let raw = try? String(contentsOfFile: versionFile, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw
            .components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Task Scanning

    /// Scans all active (non-archived) tasks under `<projectPath>/.trellis/tasks/`.
    public static func scanActiveTasks(projectPath: String) -> [TaskSnapshot] {
        let normalizedProject = ConfigStore.normalizePath(projectPath)
        let tasksDir = (normalizedProject as NSString).appendingPathComponent(".trellis/tasks")
        let fm = FileManager.default

        guard let entries = try? fm.contentsOfDirectory(atPath: tasksDir) else {
            return []
        }

        let projectName = URL(fileURLWithPath: normalizedProject).lastPathComponent
        let sessionsByTask = scanRuntimeSessions(projectPath: normalizedProject)
        let devWorkflow = readDeveloperWorkflow(projectPath: normalizedProject)
        let configWorkflow = readConfigDefaultWorkflow(projectPath: normalizedProject)
        let defaultResolvedWorkflow = WorkflowParser.resolveWorkflowDefinition(
            projectPath: normalizedProject,
            taskWorkflow: nil,
            developerWorkflow: devWorkflow,
            configWorkflow: configWorkflow
        ).definition

        var snapshots: [TaskSnapshot] = []
        for entry in entries {
            if entry == "archive" || entry.hasPrefix(".") || isBootstrapGuidelines(entry) {
                continue
            }
            let fullDir = (tasksDir as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fullDir, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            if let snapshot = scanTaskDirectory(
                dirName: entry,
                relativeDir: entry,
                fullTaskDir: fullDir,
                archived: false,
                projectName: projectName,
                projectPath: normalizedProject,
                sessionsByTask: sessionsByTask,
                developerWorkflow: devWorkflow,
                configWorkflow: configWorkflow,
                defaultWorkflowDefinition: defaultResolvedWorkflow
            ) {
                snapshots.append(snapshot)
            }
        }

        return snapshots.sorted { lhs, rhs in
            if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
            return lhs.dir > rhs.dir
        }
    }

    /// Recursively scans archived tasks under `<projectPath>/.trellis/tasks/archive/`.
    public static func scanArchivedTasks(projectPath: String) -> [TaskSnapshot] {
        let normalizedProject = ConfigStore.normalizePath(projectPath)
        let tasksDir = (normalizedProject as NSString).appendingPathComponent(".trellis/tasks")
        let archiveDir = (tasksDir as NSString).appendingPathComponent("archive")
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: archiveDir, isDirectory: &isDir), isDir.boolValue else {
            archiveCache.withLock { _ = $0.removeValue(forKey: normalizedProject) }
            return []
        }

        let projectName = URL(fileURLWithPath: normalizedProject).lastPathComponent
        let devWorkflow = readDeveloperWorkflow(projectPath: normalizedProject)
        let configWorkflow = readConfigDefaultWorkflow(projectPath: normalizedProject)
        let defaultResolvedWorkflow = WorkflowParser.resolveWorkflowDefinition(
            projectPath: normalizedProject,
            taskWorkflow: nil,
            developerWorkflow: devWorkflow,
            configWorkflow: configWorkflow
        ).definition
        let workflowCacheKey = "\(defaultResolvedWorkflow.id ?? "")|\(defaultResolvedWorkflow.sourcePath)|\(defaultResolvedWorkflow.isParsedFromFile)|\(defaultResolvedWorkflow.warning ?? "")|\(defaultResolvedWorkflow.requiresContextCuration)"
        let existingCache = archiveCache.withLock { $0[normalizedProject] ?? [:] }
        var updatedCache: [String: CachedArchiveTask] = [:]
        updatedCache.reserveCapacity(existingCache.count)

        var snapshots: [TaskSnapshot] = []
        scanArchiveRecursive(
            tasksDir: tasksDir,
            currentDir: archiveDir,
            projectName: projectName,
            projectPath: normalizedProject,
            developerWorkflow: devWorkflow,
            configWorkflow: configWorkflow,
            defaultWorkflowDefinition: defaultResolvedWorkflow,
            workflowCacheKey: workflowCacheKey,
            existingCache: existingCache,
            updatedCache: &updatedCache,
            into: &snapshots
        )

        let finalCache = updatedCache
        archiveCache.withLock { $0[normalizedProject] = finalCache }

        return snapshots.sorted { lhs, rhs in
            let lKey = lhs.record.completedAt ?? lhs.record.createdAt ?? ""
            let rKey = rhs.record.completedAt ?? rhs.record.createdAt ?? ""
            if lKey != rKey { return lKey > rKey }
            if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
            return lhs.dir > rhs.dir
        }
    }

    /// Truncates `data` to at most `maxBytes` without splitting a UTF-8 multi-byte sequence.
    /// `maxBytes <= 0` returns `data` unchanged. Mirrors Trellis's `truncate_utf8`/`truncateUtf8`.
    public static func truncateUTF8(_ data: Data, maxBytes: Int) -> Data {
        guard maxBytes > 0, data.count > maxBytes else { return data }
        let start = data.startIndex
        var end = maxBytes
        // Back off over continuation bytes (10xxxxxx) to find the lead byte.
        while end > 0 && (data[start + end - 1] & 0xC0) == 0x80 {
            end -= 1
        }
        if end == 0 {
            return Data()
        }
        let lead = data[start + end - 1]
        if (lead & 0x80) != 0 {
            let seqLen: Int
            if (lead & 0xE0) == 0xC0 {
                seqLen = 2
            } else if (lead & 0xF0) == 0xE0 {
                seqLen = 3
            } else if (lead & 0xF8) == 0xF0 {
                seqLen = 4
            } else {
                seqLen = 1
            }
            // Keep all `maxBytes` bytes if the multi-byte sequence completes cleanly;
            // otherwise drop the incomplete sequence (lead byte + continuation bytes).
            if end - 1 + seqLen <= maxBytes {
                return Data(data[start..<(start + maxBytes)])
            }
            return Data(data[start..<(start + end - 1)])
        }
        return Data(data[start..<(start + end)])
    }

    /// Safely loads a Markdown or text document inside `taskDir` with full symlink-resolved
    /// path-traversal protection (symlinks escaping `taskDir` are rejected).
    public static func loadTaskDocument(taskDir: String, relativePath: String) -> String? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }

        let normalizedRel = trimmed.replacingOccurrences(of: "\\", with: "/")
        let components = normalizedRel.split(separator: "/").map(String.init)
        guard !components.contains(".."), !components.isEmpty else { return nil }

        let rawBaseURL = URL(fileURLWithPath: taskDir, isDirectory: true)
        let resolvedBaseURL = rawBaseURL.resolvingSymlinksInPath().standardizedFileURL
        let rawTargetURL = resolvedBaseURL.appendingPathComponent(normalizedRel)
        let resolvedTargetURL = rawTargetURL.resolvingSymlinksInPath().standardizedFileURL

        let basePath = resolvedBaseURL.path.hasSuffix("/")
            ? resolvedBaseURL.path
            : resolvedBaseURL.path + "/"
        guard resolvedTargetURL.path.hasPrefix(basePath) else { return nil }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedTargetURL.path, isDirectory: &isDir),
              !isDir.boolValue
        else { return nil }

        guard let data = try? Data(contentsOf: resolvedTargetURL) else { return nil }
        if data.count > maxDocumentBytes {
            let sliced = truncateUTF8(data, maxBytes: maxDocumentBytes)
            let text = String(decoding: sliced, as: UTF8.self)
            return text + "\n\n… (Document truncated at 512 KB)"
        }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    /// Resolves the active Trellis task directory for a project by checking `.trellis/.runtime/sessions/*.json`
    /// and falling back to `.trellis/.current-task`.
    public static func resolveCurrentTaskDir(projectPath: String) -> String? {
        let normalizedProject = ConfigStore.normalizePath(projectPath)
        let sessionsDir = (normalizedProject as NSString).appendingPathComponent(".trellis/.runtime/sessions")
        let fm = FileManager.default

        if let files = try? fm.contentsOfDirectory(atPath: sessionsDir) {
            var newest: (lastSeen: String, taskDir: String)?
            for file in files where file.hasSuffix(".json") {
                let fullPath = (sessionsDir as NSString).appendingPathComponent(file)
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawTask = (json["current_task"] as? String) ?? (json["currentTask"] as? String),
                      let taskDir = extractTaskDirComponent(from: rawTask)
                else { continue }

                let lastSeen = (json["last_seen_at"] as? String) ?? (json["lastSeenAt"] as? String) ?? ""
                if newest == nil || lastSeen > newest!.lastSeen {
                    newest = (lastSeen, taskDir)
                }
            }
            if let winner = newest {
                return winner.taskDir
            }
        }

        let pointerFile = (normalizedProject as NSString).appendingPathComponent(".trellis/.current-task")
        if let raw = try? String(contentsOfFile: pointerFile, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let dir = extractTaskDirComponent(from: trimmed) {
                return dir
            }
        }
        return nil
    }

    /// Enriches active task snapshots with durable Git branch commit & cleanliness signals
    /// (including per-task `worktree_path` checkouts) without slowing down `discoverProjects`
    /// or pure filesystem scans.
    public static func enrichTasksWithGit(
        _ tasks: [TaskSnapshot],
        gitStatus: GitStatusSnapshot?,
        projectPath: String
    ) -> [TaskSnapshot] {
        guard !tasks.isEmpty else { return tasks }
        let hasActiveWorktree = tasks.contains { !$0.archived && $0.resolvedWorktreePath != nil }
        guard gitStatus != nil || hasActiveWorktree else { return tasks }

        let normalizedProject = ConfigStore.normalizePath(projectPath)
        var gitStatusByPath: [String: GitStatusSnapshot] = [:]
        if let gitStatus, gitStatus.isValidRepository {
            gitStatusByPath[ConfigStore.normalizePath(gitStatus.projectPath)] = gitStatus
        }

        // Capture main repo git status if any active task targets the main checkout and we only scanned a worktree.
        let needsMainGitStatus = tasks.contains { task in
            guard !task.archived else { return false }
            guard let wt = task.resolvedWorktreePath else { return true }
            return wt == normalizedProject
        }
        var mainGitStatus = gitStatusByPath[normalizedProject]
        if mainGitStatus == nil && needsMainGitStatus {
            let captured = SpecAndGitAnalyzer.captureGitStatus(projectPath: normalizedProject)
            if captured.isValidRepository {
                mainGitStatus = captured
                gitStatusByPath[normalizedProject] = captured
            }
        }

        // Capture git status once per distinct existing active-task worktree (ignoring non-git directories).
        let fm = FileManager.default
        for task in tasks where !task.archived {
            guard let wtPath = task.resolvedWorktreePath,
                  wtPath != normalizedProject,
                  gitStatusByPath[wtPath] == nil
            else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: wtPath, isDirectory: &isDir), isDir.boolValue {
                let captured = SpecAndGitAnalyzer.captureGitStatus(projectPath: wtPath)
                if captured.isValidRepository {
                    gitStatusByPath[wtPath] = captured
                }
            }
        }

        var branchCommitCounts: [String: Int] = [:]
        for task in tasks where !task.archived && task.record.status.lowercased() == "in_progress" {
            guard let branch = task.record.branch?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !branch.isEmpty
            else { continue }

            let effectiveGitDir: String
            if let wtPath = task.resolvedWorktreePath, gitStatusByPath[wtPath] != nil {
                effectiveGitDir = wtPath
            } else {
                effectiveGitDir = normalizedProject
            }

            if let startCommit = task.record.startCommit?.trimmingCharacters(in: .whitespacesAndNewlines),
               !startCommit.isEmpty {
                let cacheKey = "\(effectiveGitDir)::\(startCommit)..\(branch)"
                if branchCommitCounts[cacheKey] == nil,
                   let count = SpecAndGitAnalyzer.countCommitsSince(
                       projectPath: effectiveGitDir,
                       startCommit: startCommit,
                       branch: branch
                   ) {
                    branchCommitCounts[cacheKey] = count
                }
            } else if let baseBranch = task.record.baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !baseBranch.isEmpty,
                      baseBranch != branch {
                let cacheKey = "\(effectiveGitDir)::\(baseBranch)..\(branch)"
                if branchCommitCounts[cacheKey] == nil,
                   let count = SpecAndGitAnalyzer.countCommitsAhead(
                       projectPath: effectiveGitDir,
                       baseBranch: baseBranch,
                       branch: branch
                   ) {
                    branchCommitCounts[cacheKey] = count
                }
            }
        }

        return applyGitSignals(
            to: tasks,
            gitStatus: mainGitStatus ?? gitStatus,
            branchCommitCounts: branchCommitCounts,
            worktreeGitStatuses: gitStatusByPath
        )
    }

    /// Pure, deterministic reducer that combines scanned tasks with `gitStatus`, optional per-worktree
    /// `worktreeGitStatuses`, and precomputed `base..branch` commit counts to refine
    /// `committedOnBranchCount`, `isTaskBranchClean`, and `phase`.
    public static func applyGitSignals(
        to tasks: [TaskSnapshot],
        gitStatus: GitStatusSnapshot?,
        branchCommitCounts: [String: Int] = [:],
        worktreeGitStatuses: [String: GitStatusSnapshot] = [:]
    ) -> [TaskSnapshot] {
        guard gitStatus != nil || !worktreeGitStatuses.isEmpty else { return tasks }

        var normalizedWorktrees: [String: GitStatusSnapshot] = [:]
        for (rawKey, snapshot) in worktreeGitStatuses {
            normalizedWorktrees[ConfigStore.normalizePath(rawKey)] = snapshot
            let snapshotKey = ConfigStore.normalizePath(snapshot.projectPath)
            if normalizedWorktrees[snapshotKey] == nil {
                normalizedWorktrees[snapshotKey] = snapshot
            }
        }
        let normalizedMainGitPath = gitStatus.map { ConfigStore.normalizePath($0.projectPath) }
        var branchTaskCounts: [String: Int] = [:]
        for task in tasks where !task.archived {
            if let branch = task.record.branch?.trimmingCharacters(in: .whitespacesAndNewlines),
               !branch.isEmpty {
                branchTaskCounts[branch, default: 0] += 1
            }
        }

        return tasks.map { task in
            guard !task.archived else { return task }
            var updated = task

            let taskProject = ConfigStore.normalizePath(task.projectPath)
            let resolvedWT = task.resolvedWorktreePath

            let effectiveGit: GitStatusSnapshot?
            if let wtPath = resolvedWT {
                if let wtGit = normalizedWorktrees[wtPath] {
                    effectiveGit = wtGit
                } else if let gs = gitStatus, normalizedMainGitPath == wtPath {
                    effectiveGit = gs
                } else {
                    // Task declares a dedicated worktree that is unavailable; do not leak main repo status.
                    effectiveGit = nil
                }
            } else {
                if let gs = gitStatus, normalizedMainGitPath == taskProject {
                    effectiveGit = gs
                } else if let mainGit = normalizedWorktrees[taskProject] {
                    effectiveGit = mainGit
                } else if normalizedWorktrees.isEmpty {
                    effectiveGit = gitStatus
                } else {
                    effectiveGit = nil
                }
            }

            let currentBranch = effectiveGit?.branch?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTaskBranch = task.record.branch?.trimmingCharacters(in: .whitespacesAndNewlines)
            let taskBranch = (rawTaskBranch?.isEmpty == false) ? rawTaskBranch : nil
            let rawBaseBranch = task.record.baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseBranch = (rawBaseBranch?.isEmpty == false) ? rawBaseBranch : nil
            let rawStartCommit = task.record.startCommit?.trimmingCharacters(in: .whitespacesAndNewlines)
            let startCommit = (rawStartCommit?.isEmpty == false) ? rawStartCommit : nil
            let isOnTaskBranch = taskBranch.map { currentBranch == $0 } ?? false

            if isOnTaskBranch, let effectiveGit, effectiveGit.isValidRepository {
                updated.isTaskBranchClean = effectiveGit.isClean
            } else if taskBranch == nil, let effectiveGit, effectiveGit.isValidRepository {
                // Only inspect working tree cleanliness for commit-pinned tasks when branch isn't set
                if !(task.record.commit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                    updated.isTaskBranchClean = effectiveGit.isClean
                }
            }

            let effectiveDir = effectiveGit.map { ConfigStore.normalizePath($0.projectPath) }
            func lookupCount(_ rangeKey: String) -> Int? {
                effectiveDir.flatMap { branchCommitCounts["\($0)::\(rangeKey)"] }
                    ?? branchCommitCounts["\(taskProject)::\(rangeKey)"]
                    ?? branchCommitCounts[rangeKey]
            }

            if let taskBranch {
                if let startCommit {
                    if let count = lookupCount("\(startCommit)..\(taskBranch)") {
                        updated.committedOnBranchCount = count
                    }
                } else if let baseBranch, baseBranch != taskBranch {
                    if let count = lookupCount("\(baseBranch)..\(taskBranch)") {
                        updated.committedOnBranchCount = count
                    }
                } else if isOnTaskBranch,
                          let effectiveGit,
                          let upstream = effectiveGit.upstream,
                          !upstream.hasSuffix("/\(taskBranch)"),
                          effectiveGit.ahead > 0 {
                    updated.committedOnBranchCount = effectiveGit.ahead
                }
            }

            let hasParent = !(task.record.parent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let sharesBranch = taskBranch.map { (branchTaskCounts[$0] ?? 0) > 1 } ?? false
            let allowBranchCommitFinishPromotion = (startCommit != nil) || (!hasParent && !sharesBranch)

            let (newPhase, newWarning) = inferWorkflowPhase(
                status: updated.record.status,
                archived: updated.archived,
                artifacts: updated.artifacts,
                checklist: updated.checklist,
                recordCommit: updated.record.commit,
                committedOnBranchCount: updated.committedOnBranchCount,
                isTaskBranchClean: updated.isTaskBranchClean,
                workflowWarning: updated.workflowDefinition.warning,
                requiresContextCuration: updated.workflowDefinition.requiresContextCuration,
                allowBranchCommitFinishPromotion: allowBranchCommitFinishPromotion
            )
            updated.phase = newPhase
            updated.phaseWarning = newWarning
            return updated
        }
    }

    // MARK: - Internal / Private Helpers

    private static func scanArchiveRecursive(
        tasksDir: String,
        currentDir: String,
        projectName: String,
        projectPath: String,
        developerWorkflow: String?,
        configWorkflow: String?,
        defaultWorkflowDefinition: WorkflowDefinition,
        workflowCacheKey: String,
        existingCache: [String: CachedArchiveTask],
        updatedCache: inout [String: CachedArchiveTask],
        into snapshots: inout [TaskSnapshot]
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: currentDir) else { return }

        for entry in entries {
            if entry.hasPrefix(".") || isBootstrapGuidelines(entry) { continue }
            let path = (currentDir as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }

            let taskJsonPath = (path as NSString).appendingPathComponent("task.json")
            if fm.fileExists(atPath: taskJsonPath) {
                let signature = computeArchiveTaskSignature(taskDir: path, fm: fm)
                if let cached = existingCache[path],
                   cached.workflowCacheKey == workflowCacheKey,
                   cached.signature == signature {
                    updatedCache[path] = cached
                    snapshots.append(cached.snapshot)
                    continue
                }
                let relDir = relativePath(from: tasksDir, to: path)
                if let snapshot = scanTaskDirectory(
                    dirName: entry,
                    relativeDir: relDir,
                    fullTaskDir: path,
                    archived: true,
                    projectName: projectName,
                    projectPath: projectPath,
                    sessionsByTask: [:],
                    developerWorkflow: developerWorkflow,
                    configWorkflow: configWorkflow,
                    defaultWorkflowDefinition: defaultWorkflowDefinition
                ) {
                    updatedCache[path] = CachedArchiveTask(
                        signature: signature,
                        workflowCacheKey: workflowCacheKey,
                        snapshot: snapshot
                    )
                    snapshots.append(snapshot)
                }
            } else {
                scanArchiveRecursive(
                    tasksDir: tasksDir,
                    currentDir: path,
                    projectName: projectName,
                    projectPath: projectPath,
                    developerWorkflow: developerWorkflow,
                    configWorkflow: configWorkflow,
                    defaultWorkflowDefinition: defaultWorkflowDefinition,
                    workflowCacheKey: workflowCacheKey,
                    existingCache: existingCache,
                    updatedCache: &updatedCache,
                    into: &snapshots
                )
            }
        }
    }

    private static func computeArchiveTaskSignature(taskDir: String, fm: FileManager) -> ArchiveTaskSignature {
        let taskDirMtime = fileModDate(taskDir, fm: fm)
        var trackedFiles: [String: FileStatSignature] = [:]

        if let entries = try? fm.contentsOfDirectory(atPath: taskDir) {
            for name in entries {
                guard name == "task.json"
                    || name == "implement.jsonl"
                    || name == "check.jsonl"
                    || name.hasSuffix(".md")
                else { continue }
                let fullPath = (taskDir as NSString).appendingPathComponent(name)
                if let sig = fileStatSignature(fullPath, fm: fm) {
                    trackedFiles[name] = sig
                }
            }
        }

        let researchDir = (taskDir as NSString).appendingPathComponent("research")
        let researchDirMtime = fileModDate(researchDir, fm: fm)
        var researchFiles: [String: FileStatSignature] = [:]
        if let entries = try? fm.contentsOfDirectory(atPath: researchDir) {
            for name in entries where name.hasSuffix(".md") {
                let fullPath = (researchDir as NSString).appendingPathComponent(name)
                if let sig = fileStatSignature(fullPath, fm: fm) {
                    researchFiles[name] = sig
                }
            }
        }

        return ArchiveTaskSignature(
            taskDirMtime: taskDirMtime,
            trackedFiles: trackedFiles,
            researchDirMtime: researchDirMtime,
            researchFiles: researchFiles
        )
    }

    private static func fileStatSignature(_ path: String, fm: FileManager) -> FileStatSignature? {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date
        else { return nil }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return FileStatSignature(mtime: mtime, size: size)
    }

    private static func countArchivedTasks(projectPath: String) -> Int {
        let archiveDir = (projectPath as NSString).appendingPathComponent(".trellis/tasks/archive")
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: archiveDir) else { return 0 }
        var count = 0
        for case let rel as String in enumerator {
            if (rel as NSString).lastPathComponent == "task.json" {
                let parentName = ((rel as NSString).deletingLastPathComponent as NSString).lastPathComponent
                if !isBootstrapGuidelines(parentName) {
                    count += 1
                }
            }
        }
        return count
    }

    private static func scanTaskDirectory(
        dirName: String,
        relativeDir: String,
        fullTaskDir: String,
        archived: Bool,
        projectName: String,
        projectPath: String,
        sessionsByTask: [String: [String]],
        developerWorkflow: String?,
        configWorkflow: String?,
        defaultWorkflowDefinition: WorkflowDefinition
    ) -> TaskSnapshot? {
        let taskJsonPath = (fullTaskDir as NSString).appendingPathComponent("task.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: taskJsonPath)),
              var record = try? JSONDecoder().decode(TaskRecord.self, from: data)
        else {
            return nil
        }

        if record.id.isEmpty { record.id = dirName }
        if record.name.isEmpty { record.name = record.id }
        if record.title.isEmpty { record.title = record.id }

        let workflowDef: WorkflowDefinition
        let workflowWarning: String?
        if let rawPin = record.workflow?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPin.isEmpty {
            let resolved = WorkflowParser.resolveWorkflowDefinition(
                projectPath: projectPath,
                taskWorkflow: rawPin,
                developerWorkflow: developerWorkflow,
                configWorkflow: configWorkflow
            )
            workflowDef = resolved.definition
            workflowWarning = resolved.warning
        } else {
            workflowDef = defaultWorkflowDefinition
            workflowWarning = nil
        }
        record.workflow = workflowDef.id

        // Read `prd.md` once per task and reuse across artifacts, checklists, excerpt, and cross-task refs.
        let prdPath = (fullTaskDir as NSString).appendingPathComponent("prd.md")
        let prdContent = try? String(contentsOfFile: prdPath, encoding: .utf8)

        let artifacts = scanArtifacts(taskDir: fullTaskDir, prdContent: prdContent)
        let checklist = MarkdownChecklistParser.parseTaskChecklists(
            taskDir: fullTaskDir,
            preloadedPrdContent: prdContent ?? ""
        )

        let excerpt: String
        if let prdContent, !prdContent.isEmpty {
            excerpt = MarkdownChecklistParser.extractExcerpt(markdown: prdContent)
        } else {
            excerpt = record.description
        }

        let (phase, phaseWarning) = inferWorkflowPhase(
            status: record.status,
            archived: archived,
            artifacts: artifacts,
            checklist: checklist,
            recordCommit: record.commit,
            committedOnBranchCount: 0,
            isTaskBranchClean: nil,
            workflowWarning: workflowWarning,
            requiresContextCuration: workflowDef.requiresContextCuration
        )

        let resolvedWT = ConfigStore.resolvePath(record.worktreePath, relativeTo: projectPath)
        let worktreeExists: Bool?
        if let resolvedWT {
            var wtIsDir: ObjCBool = false
            worktreeExists = FileManager.default.fileExists(atPath: resolvedWT, isDirectory: &wtIsDir) && wtIsDir.boolValue
        } else {
            worktreeExists = nil
        }

        let progress = computeHonestProgress(
            status: record.status,
            archived: archived,
            checklist: checklist,
            subtasks: record.subtasks
        )

        let mtime = computeMaxMtime(taskDir: fullTaskDir, taskJsonPath: taskJsonPath)
        let activeSessions = archived ? [] : (sessionsByTask[dirName] ?? sessionsByTask[record.id] ?? [])

        return TaskSnapshot(
            projectName: projectName,
            projectPath: projectPath,
            dir: relativeDir,
            archived: archived,
            record: record,
            phase: phase,
            phaseWarning: phaseWarning,
            workflowDefinition: workflowDef,
            committedOnBranchCount: 0,
            isTaskBranchClean: nil,
            resolvedWorktreePath: resolvedWT,
            worktreeExists: worktreeExists,
            checklist: checklist,
            progress: progress,
            artifacts: artifacts,
            excerpt: excerpt,
            mtime: mtime,
            activeSessionIds: activeSessions
        )
    }

    private static func scanArtifacts(taskDir: String, prdContent: String?) -> TaskArtifacts {
        let fm = FileManager.default
        let hasPrd = prdContent != nil || fm.fileExists(atPath: (taskDir as NSString).appendingPathComponent("prd.md"))
        let hasDesign = fm.fileExists(atPath: (taskDir as NSString).appendingPathComponent("design.md"))
        let hasImplement = fm.fileExists(atPath: (taskDir as NSString).appendingPathComponent("implement.md"))
        let implJsonlPath = (taskDir as NSString).appendingPathComponent("implement.jsonl")
        let checkJsonlPath = (taskDir as NSString).appendingPathComponent("check.jsonl")
        let hasImplContextManifest = fm.fileExists(atPath: implJsonlPath)
        let hasCheckContextManifest = fm.fileExists(atPath: checkJsonlPath)

        var docNames: [String] = []
        var reportCount = 0
        if let rootEntries = try? fm.contentsOfDirectory(atPath: taskDir) {
            for name in rootEntries where name.hasSuffix(".md") {
                let path = (taskDir as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                    docNames.append(name)
                    if name.hasPrefix("acceptance-report") {
                        reportCount += 1
                    }
                }
            }
        }

        var researchCount = 0
        let researchDir = (taskDir as NSString).appendingPathComponent("research")
        if let resEntries = try? fm.contentsOfDirectory(atPath: researchDir) {
            for name in resEntries where name.hasSuffix(".md") {
                let path = (researchDir as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                    researchCount += 1
                    docNames.append("research/\(name)")
                }
            }
        }

        docNames.sort { lhs, rhs in
            let lr = documentRank(lhs)
            let rr = documentRank(rhs)
            if lr != rr { return lr < rr }
            return lhs < rhs
        }

        let implEntries = collectJsonlFileRefs(path: implJsonlPath)
        let checkEntries = collectJsonlFileRefs(path: checkJsonlPath)

        var seenFiles = Set<String>()
        var fileRefs: [String] = []
        for ref in implEntries + checkEntries where seenFiles.insert(ref).inserted {
            fileRefs.append(ref)
        }
        let specRefs = fileRefs.filter(isSpecRef)
        let prdRefs = prdContent.map(collectPrdTaskRefs(from:)) ?? []

        return TaskArtifacts(
            hasPrd: hasPrd,
            hasDesign: hasDesign,
            hasImplement: hasImplement,
            hasImplContextManifest: hasImplContextManifest,
            hasCheckContextManifest: hasCheckContextManifest,
            researchCount: researchCount,
            implContextCount: implEntries.count,
            checkContextCount: checkEntries.count,
            reportCount: reportCount,
            documentPaths: docNames,
            specRefs: specRefs,
            fileRefs: fileRefs,
            prdRefs: prdRefs
        )
    }

    private static func documentRank(_ name: String) -> Int {
        switch name {
        case "prd.md": return 0
        case "design.md": return 1
        case "implement.md": return 2
        default:
            if name.hasPrefix("acceptance-report") { return 3 }
            if name.hasPrefix("research/") { return 4 }
            return 5
        }
    }

    /// Parses `implement.jsonl` and `check.jsonl` entries for a task, resolving each path against
    /// the task's worktree (when present) or project root (or `~/` for global skill roots) and verifying existence.
    public static func loadContextManifests(task: TaskSnapshot) -> [ContextManifestItem] {
        let baseRoot = task.existingWorktreePath ?? task.projectPath
        let taskDir = task.taskDirectoryPath
        let fm = FileManager.default
        var items: [ContextManifestItem] = []

        for manifestName in ["implement.jsonl", "check.jsonl"] {
            let manifestPath = (taskDir as NSString).appendingPathComponent(manifestName)
            guard let content = try? String(contentsOfFile: manifestPath, encoding: .utf8) else {
                continue
            }
            for rawLine in content.components(separatedBy: .newlines) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty,
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawFile = (obj["file"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawFile.isEmpty
                else { continue }
                let reason = ((obj["reason"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedFile = rawFile.replacingOccurrences(of: "\\", with: "/")
                let resolved: String
                if normalizedFile.hasPrefix("/") || normalizedFile.hasPrefix("~") {
                    resolved = ConfigStore.normalizePath(normalizedFile)
                } else {
                    resolved = ConfigStore.normalizePath(
                        URL(fileURLWithPath: baseRoot, isDirectory: true)
                            .appendingPathComponent(normalizedFile)
                            .path
                    )
                }
                var isDir: ObjCBool = false
                let exists = fm.fileExists(atPath: resolved, isDirectory: &isDir) && !isDir.boolValue
                let kind = classifyContextEntry(normalizedFile)
                items.append(
                    ContextManifestItem(
                        sourceManifest: manifestName,
                        file: normalizedFile,
                        reason: reason,
                        kind: kind,
                        existsOnDisk: exists,
                        resolvedPath: resolved
                    )
                )
            }
        }
        return items
    }

    private static func classifyContextEntry(_ normalizedPath: String) -> ContextEntryKind {
        let lower = normalizedPath.lowercased()
        if lower.hasPrefix(".trellis/spec/") || lower.hasPrefix("spec/") || lower.contains("/spec/") {
            return .spec
        }
        if lower.contains("/research/") || lower.hasPrefix("research/") {
            return .research
        }
        if lower.hasSuffix("/skill.md") || lower.contains("/skills/") {
            return .skill
        }
        return .other
    }

    private static func collectJsonlFileRefs(path: String) -> [String] {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var seen = Set<String>()
        var refs: [String] = []

        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let file = obj["file"] as? String,
                  !file.isEmpty
            else { continue }
            let normalized = file.replacingOccurrences(of: "\\", with: "/")
            if seen.insert(normalized).inserted {
                refs.append(normalized)
            }
        }
        return refs
    }

    private static func isSpecRef(_ path: String) -> Bool {
        let norm = path.replacingOccurrences(of: "\\", with: "/")
        return norm.hasPrefix(".trellis/spec/") || norm.hasPrefix("spec/") || norm.contains("/spec/")
    }

    private static func collectPrdTaskRefs(from content: String) -> [String] {
        let marker = ".trellis/tasks/"
        let delimiters = CharacterSet(charactersIn: "/ `)\"'")

        var seen = Set<String>()
        var refs: [String] = []
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.replacingOccurrences(of: "\\", with: "/")
            var searchStart = line.startIndex
            while let range = line.range(of: marker, range: searchStart..<line.endIndex) {
                let rest = line[range.upperBound...]
                let token = String(rest.prefix { ch in
                    !ch.unicodeScalars.allSatisfy { delimiters.contains($0) }
                })
                if !token.isEmpty && token != "archive" && seen.insert(token).inserted {
                    refs.append(token)
                }
                searchStart = range.upperBound
            }
        }
        return refs
    }

    /// Infers the canonical Trellis lifecycle phase (`plan → execute → finish → archive`)
    /// strictly from durable task status, artifacts, checklists, and git commit/cleanliness signals.
    public static func inferWorkflowPhase(
        status: String,
        archived: Bool,
        artifacts: TaskArtifacts,
        checklist: [ChecklistItem],
        recordCommit: String? = nil,
        committedOnBranchCount: Int = 0,
        isTaskBranchClean: Bool? = nil,
        workflowWarning: String? = nil,
        requiresContextCuration: Bool = true,
        allowBranchCommitFinishPromotion: Bool = true
    ) -> (WorkflowPhase, String?) {
        let normalized = status.lowercased()
        if archived {
            return (.archive, nil)
        }
        if normalized == "completed" || normalized == "done" {
            return (.finish, workflowWarning)
        }
        if normalized == "blocked" {
            return (.execute, "Task is marked blocked")
        }
        if normalized == "failed" {
            return (.execute, "Task is marked failed")
        }
        if normalized == "review" {
            return (.execute, workflowWarning)
        }
        if normalized == "in_progress" {
            let hasIncompleteChecklist = !checklist.isEmpty && checklist.contains(where: { !$0.isCompleted })
            let hasRecordedCommit = !(recordCommit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let branchCommittedAndClean = allowBranchCommitFinishPromotion
                && !hasIncompleteChecklist
                && committedOnBranchCount > 0
                && isTaskBranchClean == true
            let recordedCommitAndClean = hasRecordedCommit && isTaskBranchClean == true
            if branchCommittedAndClean || recordedCommitAndClean {
                return (.finish, workflowWarning)
            }
            return (.execute, workflowWarning)
        }

        // Planning (Phase 1)
        if !artifacts.hasPrd {
            return (.plan, workflowWarning)
        }
        if requiresContextCuration {
            let hasManifests = artifacts.hasImplContextManifest || artifacts.hasCheckContextManifest
            if hasManifests && (artifacts.implContextCount == 0 || artifacts.checkContextCount == 0) {
                let manifestWarning = "Context manifests (implement.jsonl / check.jsonl) have no real entries"
                if let workflowWarning {
                    return (.plan, "\(workflowWarning); \(manifestWarning)")
                }
                return (.plan, manifestWarning)
            }
        }
        return (.plan, workflowWarning)
    }

    /// Computes honest progress from real checklists (or legacy status-bearing subtasks).
    /// Returns `0.0` when no measurable checklist exists — never fabricates 10%/50%/85% percentages.
    public static func computeHonestProgress(
        status: String,
        archived: Bool,
        checklist: [ChecklistItem],
        subtasks: [TaskSubtask]
    ) -> Double {
        let normalized = status.lowercased()
        if archived || normalized == "completed" || normalized == "done" {
            return 1.0
        }
        if !checklist.isEmpty {
            let done = checklist.filter(\.isCompleted).count
            return Double(done) / Double(checklist.count)
        }
        let legacyWithStatus = subtasks.filter { $0.status != nil }
        if !legacyWithStatus.isEmpty {
            let done = legacyWithStatus.filter(\.isCompleted).count
            return Double(done) / Double(legacyWithStatus.count)
        }
        return 0.0
    }

    public static func scanRuntimeSessions(projectPath: String) -> [String: [String]] {
        let dir = (projectPath as NSString).appendingPathComponent(".trellis/.runtime/sessions")
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return [:] }

        var map: [String: [String]] = [:]
        for entry in entries where entry.hasSuffix(".json") {
            let full = (dir as NSString).appendingPathComponent(entry)
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: full)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawTask = (json["current_task"] as? String) ?? (json["currentTask"] as? String),
                  let taskDir = extractTaskDirComponent(from: rawTask)
            else { continue }

            let sessionId = (json["session_id"] as? String)
                ?? (entry as NSString).deletingPathExtension
            map[taskDir, default: []].append(sessionId)
        }
        return map
    }

    private static func extractTaskDirComponent(from raw: String) -> String? {
        let norm = raw.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty else { return nil }
        if let range = norm.range(of: ".trellis/tasks/") {
            let tail = norm[range.upperBound...]
            let first = tail.split(separator: "/").first.map(String.init)
            return first?.isEmpty == false ? first : nil
        }
        let last = norm.split(separator: "/").last.map(String.init)
        return last?.isEmpty == false ? last : nil
    }

    private static func readDeveloperWorkflow(projectPath: String) -> String? {
        let devFile = (projectPath as NSString).appendingPathComponent(".trellis/.developer")
        guard let content = try? String(contentsOfFile: devFile, encoding: .utf8) else { return nil }
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("workflow=") {
                let candidate = String(trimmed.dropFirst("workflow=".count)).trimmingCharacters(in: .whitespaces)
                if WorkflowParser.isValidWorkflowId(candidate) { return candidate }
            }
        }
        return nil
    }

    static func readConfigDefaultWorkflow(projectPath: String) -> String? {
        let configFile = (projectPath as NSString).appendingPathComponent(".trellis/config.yaml")
        guard let content = try? String(contentsOfFile: configFile, encoding: .utf8) else { return nil }
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("default_workflow:") {
                let valuePart = String(trimmed.dropFirst("default_workflow:".count))
                    .trimmingCharacters(in: .whitespaces)
                let uncommented: String
                if valuePart.hasPrefix("#") {
                    uncommented = ""
                } else if let range = valuePart.range(of: #"\s+#"#, options: .regularExpression) {
                    uncommented = String(valuePart[..<range.lowerBound])
                } else {
                    uncommented = valuePart
                }
                let raw = uncommented
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
                if WorkflowParser.isValidWorkflowId(raw) { return raw }
            }
        }
        return nil
    }

    static func resolveWorkflow(
        taskWorkflow: String?,
        developerWorkflow: String?,
        configWorkflow: String?
    ) -> String? {
        for candidate in [taskWorkflow, developerWorkflow, configWorkflow] {
            if let value = candidate?.trimmingCharacters(in: .whitespaces), WorkflowParser.isValidWorkflowId(value) {
                return value
            }
        }
        return nil
    }

    private static func isBootstrapGuidelines(_ dirName: String) -> Bool {
        dirName == "00-bootstrap-guidelines" || dirName.hasSuffix("bootstrap-guidelines")
    }

    private static func computeMaxMtime(taskDir: String, taskJsonPath: String) -> Date {
        let fm = FileManager.default
        var latest = fileModDate(taskJsonPath, fm: fm) ?? .distantPast

        if let entries = try? fm.contentsOfDirectory(atPath: taskDir) {
            for name in entries where name.hasSuffix(".md") || name.hasSuffix(".jsonl") {
                let path = (taskDir as NSString).appendingPathComponent(name)
                if let d = fileModDate(path, fm: fm), d > latest { latest = d }
            }
        }

        let researchDir = (taskDir as NSString).appendingPathComponent("research")
        if let entries = try? fm.contentsOfDirectory(atPath: researchDir) {
            for name in entries where name.hasSuffix(".md") {
                let path = (researchDir as NSString).appendingPathComponent(name)
                if let d = fileModDate(path, fm: fm), d > latest { latest = d }
            }
        }
        return latest
    }

    private static func fileModDate(_ path: String, fm: FileManager) -> Date? {
        (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    private static func relativePath(from base: String, to target: String) -> String {
        let b = base.hasSuffix("/") ? base : base + "/"
        if target.hasPrefix(b) {
            return String(target.dropFirst(b.count))
        }
        return URL(fileURLWithPath: target).lastPathComponent
    }
}
