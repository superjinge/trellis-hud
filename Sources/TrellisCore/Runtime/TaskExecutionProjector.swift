import Foundation

// MARK: - Task Execution Projection Models

public enum StepEvidenceTarget: Sendable, Equatable, Hashable {
    case document(String)
    case contextManifests
    case projectSpecs
    case validate
    case start
    case workflowCheck
    case archive
    case terminal
}

public enum StepEvidenceTone: Sendable, Equatable, Hashable {
    case positive
    case accent
    case warning
    case neutral
}

public struct StepEvidenceBadge: Sendable, Equatable, Hashable {
    public var labelEN: String
    public var labelZH: String
    public var tone: StepEvidenceTone
    public var target: StepEvidenceTarget?

    public init(
        labelEN: String,
        labelZH: String,
        tone: StepEvidenceTone,
        target: StepEvidenceTarget? = nil
    ) {
        self.labelEN = labelEN
        self.labelZH = labelZH
        self.tone = tone
        self.target = target
    }
}

public struct LinkedChannelSummary: Sendable, Equatable, Identifiable, Hashable {
    public var id: String { channel.id }
    public var channel: ChannelInfo
    public var matchedWorkers: [ChannelWorkerState]
    public var matchedThreads: [ChannelThread]
    public var matchReasonEN: String
    public var matchReasonZH: String

    public init(
        channel: ChannelInfo,
        matchedWorkers: [ChannelWorkerState] = [],
        matchedThreads: [ChannelThread] = [],
        matchReasonEN: String,
        matchReasonZH: String
    ) {
        self.channel = channel
        self.matchedWorkers = matchedWorkers
        self.matchedThreads = matchedThreads
        self.matchReasonEN = matchReasonEN
        self.matchReasonZH = matchReasonZH
    }
}

public struct SubtaskExecutionItem: Sendable, Equatable, Identifiable, Hashable {
    public var id: String { task.id }
    public var task: TaskSnapshot
    public var displayStatus: String
    public var effectivePhase: WorkflowPhase
    public var dependencySlugs: [String]
    public var matchedWorkers: [ChannelWorkerState]
    public var matchedSessions: [AgentSessionState]
    public var linkedChannelId: String?

    public var worktreeName: String? {
        guard let wt = task.resolvedWorktreePath else { return nil }
        return URL(fileURLWithPath: wt).lastPathComponent
    }

    public init(
        task: TaskSnapshot,
        displayStatus: String,
        effectivePhase: WorkflowPhase,
        dependencySlugs: [String] = [],
        matchedWorkers: [ChannelWorkerState] = [],
        matchedSessions: [AgentSessionState] = [],
        linkedChannelId: String? = nil
    ) {
        self.task = task
        self.displayStatus = displayStatus
        self.effectivePhase = effectivePhase
        self.dependencySlugs = dependencySlugs
        self.matchedWorkers = matchedWorkers
        self.matchedSessions = matchedSessions
        self.linkedChannelId = linkedChannelId
    }
}

public enum TaskExecutionEventSource: String, Sendable, Equatable, Hashable {
    case hook
    case channel
}

public struct TaskExecutionEvent: Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var timestamp: Date
    public var source: TaskExecutionEventSource
    public var actor: String
    public var badge: String?
    public var summary: String
    public var detailPath: String?
    public var outcome: ActivityOutcome
    public var channelId: String?
    public var workerId: String?
    public var threadId: String?

    public init(
        id: String,
        timestamp: Date,
        source: TaskExecutionEventSource,
        actor: String,
        badge: String? = nil,
        summary: String,
        detailPath: String? = nil,
        outcome: ActivityOutcome,
        channelId: String? = nil,
        workerId: String? = nil,
        threadId: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.actor = actor
        self.badge = badge
        self.summary = summary
        self.detailPath = detailPath
        self.outcome = outcome
        self.channelId = channelId
        self.workerId = workerId
        self.threadId = threadId
    }
}

public struct TaskExecutionProjection: Sendable, Equatable {
    public var stepStates: [String: WorkflowStepState]
    public var stepEvidence: [String: StepEvidenceBadge]
    public var recommendedPrimaryGate: ActionKind?
    public var linkedChannels: [LinkedChannelSummary]
    public var matchedWorkers: [ChannelWorkerState]
    public var matchedSessions: [AgentSessionState]
    public var parentTask: TaskSnapshot?
    public var subtaskItems: [SubtaskExecutionItem]
    public var uncoveredModifiedFiles: [String]
    public var executionStream: [TaskExecutionEvent]

    public init(
        stepStates: [String: WorkflowStepState] = [:],
        stepEvidence: [String: StepEvidenceBadge] = [:],
        recommendedPrimaryGate: ActionKind? = nil,
        linkedChannels: [LinkedChannelSummary] = [],
        matchedWorkers: [ChannelWorkerState] = [],
        matchedSessions: [AgentSessionState] = [],
        parentTask: TaskSnapshot? = nil,
        subtaskItems: [SubtaskExecutionItem] = [],
        uncoveredModifiedFiles: [String] = [],
        executionStream: [TaskExecutionEvent] = []
    ) {
        self.stepStates = stepStates
        self.stepEvidence = stepEvidence
        self.recommendedPrimaryGate = recommendedPrimaryGate
        self.linkedChannels = linkedChannels
        self.matchedWorkers = matchedWorkers
        self.matchedSessions = matchedSessions
        self.parentTask = parentTask
        self.subtaskItems = subtaskItems
        self.uncoveredModifiedFiles = uncoveredModifiedFiles
        self.executionStream = executionStream
    }
}

// MARK: - TaskExecutionProjector (Deep Pure Domain Module)

/// Correlates a Trellis task with its workflow gate evidence, `trellis channel` boards/workers/threads,
/// subtask DAG dependencies, spec coverage gaps, and strictly project-scoped execution timeline.
public enum TaskExecutionProjector: Sendable {
    public static func project(
        task: TaskSnapshot?,
        projectPath: String?,
        allTasks: [TaskSnapshot],
        channels: [ChannelInfo],
        activeSessions: [AgentSessionState],
        recentActivities: [ActivityEntry],
        specs: [SpecDocument],
        gitStatus: GitStatusSnapshot?
    ) -> TaskExecutionProjection {
        let uncoveredFiles = computeUncoveredModifiedFiles(specs: specs, gitStatus: gitStatus)

        guard let task else {
            let scopedStream = projectOnlyActivities(
                projectPath: projectPath,
                recentActivities: recentActivities
            )
            return TaskExecutionProjection(
                uncoveredModifiedFiles: uncoveredFiles,
                executionStream: scopedStream
            )
        }

        let normalizedProject = ConfigStore.normalizePath(task.projectPath)
        let parentTask = TaskHierarchy.parentTask(for: task, in: allTasks)
        let children = TaskHierarchy.childTasks(for: task, in: allTasks)
        let stepStates = WorkflowParser.evaluateStepStates(for: task, allTasks: allTasks)
        let isUmbrella = TaskHierarchy.isUmbrellaParent(task, in: allTasks)

        // Match channels & workers for this task and any child tasks
        let linkedChannels = linkChannels(
            for: task,
            children: children,
            parent: parentTask,
            in: channels
        )
        let primaryMatchKeys = taskMatchTokens(for: task)
        let allScopeMatchKeys: Set<String> = {
            var set = primaryMatchKeys
            for child in children {
                set.formUnion(taskMatchTokens(for: child))
            }
            return set
        }()

        let matchedWorkers = linkedChannels.flatMap { summary in
            summary.matchedWorkers.filter { worker in
                matchesTaskTokens(worker: worker, tokens: allScopeMatchKeys)
            }
        }
        let uniqueWorkers = deduplicateWorkers(matchedWorkers)

        let matchedSessions = activeSessions.filter { session in
            guard ConfigStore.normalizePath(session.projectPath) == normalizedProject else {
                return false
            }
            if let taskId = session.taskId, !taskId.isEmpty {
                return allScopeMatchKeys.contains(taskId.lowercased())
            }
            return false
        }

        let subtaskItems = buildSubtaskItems(
            parent: task,
            children: children,
            allTasks: allTasks,
            linkedChannels: linkedChannels,
            activeSessions: activeSessions
        )

        let stepEvidence = buildStepEvidence(
            task: task,
            isUmbrella: isUmbrella,
            stepStates: stepStates,
            uncoveredFiles: uncoveredFiles,
            matchedWorkers: uniqueWorkers,
            matchedSessions: matchedSessions
        )

        let recommendedGate = recommendPrimaryGate(
            task: task,
            isUmbrella: isUmbrella,
            stepStates: stepStates
        )

        let executionStream = buildExecutionStream(
            task: task,
            scopeTokens: allScopeMatchKeys,
            recentActivities: recentActivities,
            linkedChannels: linkedChannels
        )

        return TaskExecutionProjection(
            stepStates: stepStates,
            stepEvidence: stepEvidence,
            recommendedPrimaryGate: recommendedGate,
            linkedChannels: linkedChannels,
            matchedWorkers: uniqueWorkers,
            matchedSessions: matchedSessions,
            parentTask: parentTask,
            subtaskItems: subtaskItems,
            uncoveredModifiedFiles: uncoveredFiles,
            executionStream: executionStream
        )
    }

    /// Finds channels linked to a specific task (also usable from History archived task previews).
    public static func linkedChannels(
        for task: TaskSnapshot,
        allTasks: [TaskSnapshot],
        channels: [ChannelInfo]
    ) -> [LinkedChannelSummary] {
        let parent = TaskHierarchy.parentTask(for: task, in: allTasks)
        let children = TaskHierarchy.childTasks(for: task, in: allTasks)
        return linkChannels(for: task, children: children, parent: parent, in: channels)
    }

    // MARK: - Spec Coverage

    private static func computeUncoveredModifiedFiles(
        specs: [SpecDocument],
        gitStatus: GitStatusSnapshot?
    ) -> [String] {
        guard let git = gitStatus else { return [] }
        let covered = Set(specs.flatMap(\.matchedModifiedFiles))
        return git.modifiedPaths.filter { path in
            let norm = path.replacingOccurrences(of: "\\", with: "/")
            if norm.hasPrefix(".trellis/") { return false }
            return !covered.contains(norm)
        }
    }

    // MARK: - Task <-> Channel Matching

    public static func taskMatchTokens(for task: TaskSnapshot) -> Set<String> {
        var tokens = Set<String>()
        let dirBase = (task.dir as NSString).lastPathComponent.lowercased()
        let fullDir = task.dir.lowercased()
        let recId = task.record.id.lowercased()
        let recName = task.record.name.lowercased()
        for value in [dirBase, fullDir, recId, recName] where !value.isEmpty {
            tokens.insert(value)
        }
        return tokens
    }

    private static func linkChannels(
        for task: TaskSnapshot,
        children: [TaskSnapshot],
        parent: TaskSnapshot?,
        in channels: [ChannelInfo]
    ) -> [LinkedChannelSummary] {
        let normalizedProject = ConfigStore.normalizePath(task.projectPath)
        let expectedBucket = ChannelReader.projectKey(for: normalizedProject)
        let directTokens = taskMatchTokens(for: task)
        var subtreeTokens = directTokens
        for child in children {
            subtreeTokens.formUnion(taskMatchTokens(for: child))
        }
        let parentTokens = parent.map(taskMatchTokens(for:)) ?? Set<String>()

        var results: [LinkedChannelSummary] = []
        for channel in channels {
            let belongsToProject: Bool = {
                if channel.projectKey == expectedBucket { return true }
                if let cwd = channel.cwd, !cwd.isEmpty {
                    let normCwd = ConfigStore.normalizePath(cwd)
                    if normCwd == normalizedProject { return true }
                    if let resolved = WorktreeResolver.resolveTrellisProject(for: normCwd)?.trellisRoot,
                       ConfigStore.normalizePath(resolved) == normalizedProject {
                        return true
                    }
                }
                return channel.scope == .global
            }()
            guard belongsToProject else { continue }

            let taskRefLower = (channel.taskRef ?? "").lowercased()
            let taskRefMatchesDirect = !taskRefLower.isEmpty && directTokens.contains(where: { taskRefLower.contains($0) })
            let taskRefMatchesParent = !taskRefLower.isEmpty && parentTokens.contains(where: { taskRefLower.contains($0) })
            let taskRefMatchesChild = !taskRefLower.isEmpty && children.contains { child in
                taskMatchTokens(for: child).contains(where: { taskRefLower.contains($0) })
            }

            let contextMatchesDirect = channel.context.contains { entry in
                if case .file(let path) = entry {
                    let lower = path.lowercased()
                    return directTokens.contains(where: { lower.contains("/\($0)/") || lower.hasSuffix("/\($0)") })
                }
                return false
            }

            let matchedWorkers = channel.workers.filter { worker in
                matchesTaskTokens(worker: worker, tokens: subtreeTokens)
            }
            let matchedThreads = channel.threads.filter { thread in
                matchesTaskTokens(thread: thread, tokens: subtreeTokens)
            }

            if taskRefMatchesDirect || contextMatchesDirect {
                results.append(
                    LinkedChannelSummary(
                        channel: channel,
                        matchedWorkers: matchedWorkers.isEmpty && !children.isEmpty ? channel.workers : matchedWorkers,
                        matchedThreads: matchedThreads.isEmpty && channel.type == .forum ? channel.threads : matchedThreads,
                        matchReasonEN: "Linked task",
                        matchReasonZH: "任务关联"
                    )
                )
            } else if !matchedWorkers.isEmpty || !matchedThreads.isEmpty || taskRefMatchesChild {
                let reasonEN = !matchedWorkers.isEmpty ? "Worker match" : (!matchedThreads.isEmpty ? "Thread match" : "Child task")
                let reasonZH = !matchedWorkers.isEmpty ? "Worker 关联" : (!matchedThreads.isEmpty ? "讨论关联" : "子任务关联")
                results.append(
                    LinkedChannelSummary(
                        channel: channel,
                        matchedWorkers: matchedWorkers,
                        matchedThreads: matchedThreads,
                        matchReasonEN: reasonEN,
                        matchReasonZH: reasonZH
                    )
                )
            } else if taskRefMatchesParent && channel.scope == .project {
                results.append(
                    LinkedChannelSummary(
                        channel: channel,
                        matchedWorkers: matchedWorkers,
                        matchedThreads: matchedThreads,
                        matchReasonEN: "Parent channel",
                        matchReasonZH: "父任务频道"
                    )
                )
            }
        }

        return results.sorted { lhs, rhs in
            let lLive = lhs.channel.liveRunningWorkers.count
            let rLive = rhs.channel.liveRunningWorkers.count
            if lLive != rLive { return lLive > rLive }
            let lDate = lhs.channel.updatedAt ?? .distantPast
            let rDate = rhs.channel.updatedAt ?? .distantPast
            return lDate > rDate
        }
    }

    private static func matchesTaskTokens(worker: ChannelWorkerState, tokens: Set<String>) -> Bool {
        let wid = worker.workerId.lowercased()
        if tokens.contains(where: { token in
            wid == token || token.hasSuffix("-\(wid)") || wid.contains(token)
        }) {
            return true
        }
        for file in worker.injectedFiles + worker.injectedManifests {
            let lower = file.lowercased()
            if tokens.contains(where: { lower.contains("/\($0)/") || lower.hasPrefix("\($0)/") }) {
                return true
            }
        }
        return false
    }

    private static func matchesTaskTokens(thread: ChannelThread, tokens: Set<String>) -> Bool {
        for assignee in thread.assignees {
            let lower = assignee.lowercased()
            if tokens.contains(where: { lower == $0 || $0.hasSuffix("-\(lower)") || lower.contains($0) }) {
                return true
            }
        }
        for entry in thread.context {
            if case .file(let path) = entry {
                let lower = path.lowercased()
                if tokens.contains(where: { lower.contains("/\($0)/") || lower.hasSuffix("/\($0)") }) {
                    return true
                }
            }
        }
        return false
    }

    private static func deduplicateWorkers(_ workers: [ChannelWorkerState]) -> [ChannelWorkerState] {
        var seen = Set<String>()
        var out: [ChannelWorkerState] = []
        for worker in workers where seen.insert(worker.id).inserted {
            out.append(worker)
        }
        return out
    }

    // MARK: - Subtask / DAG Matrix

    private static func buildSubtaskItems(
        parent: TaskSnapshot,
        children: [TaskSnapshot],
        allTasks: [TaskSnapshot],
        linkedChannels: [LinkedChannelSummary],
        activeSessions: [AgentSessionState]
    ) -> [SubtaskExecutionItem] {
        guard !children.isEmpty else { return [] }
        let normalizedProject = ConfigStore.normalizePath(parent.projectPath)

        return children.map { child in
            let tokens = taskMatchTokens(for: child)
            let displayStatus = TaskHierarchy.displayStatus(for: child, allTasks: allTasks)
            let (effectivePhase, _) = TaskHierarchy.effectivePhaseAndWarning(for: child, allTasks: allTasks)

            // Resolve cross-child dependencies referenced in `child.artifacts.prdRefs`
            var deps: [String] = []
            for ref in child.artifacts.prdRefs {
                let refLower = ref.lowercased()
                if let sibling = children.first(where: {
                    $0.id != child.id && taskMatchTokens(for: $0).contains(refLower)
                }) {
                    let slug = (sibling.dir as NSString).lastPathComponent
                    if !deps.contains(slug) {
                        deps.append(slug)
                    }
                }
            }

            var workers: [ChannelWorkerState] = []
            var firstChannelId: String?
            for summary in linkedChannels {
                let matching = summary.channel.workers.filter { matchesTaskTokens(worker: $0, tokens: tokens) }
                if !matching.isEmpty {
                    if firstChannelId == nil { firstChannelId = summary.channel.id }
                    workers.append(contentsOf: matching)
                }
            }

            let sessions = activeSessions.filter { session in
                guard ConfigStore.normalizePath(session.projectPath) == normalizedProject,
                      let sid = session.taskId, !sid.isEmpty
                else { return false }
                return tokens.contains(sid.lowercased())
            }

            return SubtaskExecutionItem(
                task: child,
                displayStatus: displayStatus,
                effectivePhase: effectivePhase,
                dependencySlugs: deps,
                matchedWorkers: deduplicateWorkers(workers),
                matchedSessions: sessions,
                linkedChannelId: firstChannelId
            )
        }
    }

    // MARK: - Step Gate Evidence & Recommended Action

    private static func buildStepEvidence(
        task: TaskSnapshot,
        isUmbrella: Bool,
        stepStates: [String: WorkflowStepState],
        uncoveredFiles: [String],
        matchedWorkers: [ChannelWorkerState],
        matchedSessions: [AgentSessionState]
    ) -> [String: StepEvidenceBadge] {
        var map: [String: StepEvidenceBadge] = [:]
        let totalManifestCount = task.artifacts.implContextCount + task.artifacts.checkContextCount

        for phaseDef in task.workflowDefinition.phases {
            for step in phaseDef.steps {
                let sid = step.id.lowercased()
                let state = stepStates[step.id] ?? .pending

                if sid == "1.0" {
                    map[step.id] = StepEvidenceBadge(
                        labelEN: "task.json",
                        labelZH: "已建档",
                        tone: .positive,
                        target: .document("task.json")
                    )
                } else if sid == "1.1" {
                    if task.artifacts.hasPrd {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "prd.md",
                            labelZH: "prd.md",
                            tone: .positive,
                            target: .document("prd.md")
                        )
                    } else {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "missing prd",
                            labelZH: "缺少 PRD",
                            tone: .warning,
                            target: nil
                        )
                    }
                } else if sid == "1.2" {
                    if task.artifacts.researchCount > 0 {
                        let docWord = task.artifacts.researchCount == 1 ? "doc" : "docs"
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "\(task.artifacts.researchCount) \(docWord)",
                            labelZH: "\(task.artifacts.researchCount) 份调研",
                            tone: .positive,
                            target: task.artifacts.documentPaths.first(where: { $0.lowercased().hasPrefix("research/") }).map { .document($0) }
                        )
                    }
                } else if sid == "1.3" {
                    if totalManifestCount > 0 {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "\(task.artifacts.implContextCount)+\(task.artifacts.checkContextCount) ctx",
                            labelZH: "\(task.artifacts.implContextCount)+\(task.artifacts.checkContextCount) 条",
                            tone: state == .done ? .positive : .accent,
                            target: .contextManifests
                        )
                    } else if isUmbrella {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "parent exempt",
                            labelZH: "父任务豁免",
                            tone: .neutral,
                            target: nil
                        )
                    } else if task.workflowDefinition.requiresContextCuration {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "0 entries",
                            labelZH: "待补清单",
                            tone: .warning,
                            target: .contextManifests
                        )
                    }
                } else if sid == "1.4" {
                    if state == .active {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "Start gate",
                            labelZH: "待激活",
                            tone: .accent,
                            target: .start
                        )
                    } else if state == .done {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "started",
                            labelZH: "已启动",
                            tone: .positive,
                            target: nil
                        )
                    }
                } else if sid.hasPrefix("2.1") {
                    let liveCount = matchedWorkers.filter { !$0.isTerminal && !$0.isGhostProcess && $0.activity == .midTurn }.count
                        + matchedSessions.filter { $0.status == .working }.count
                    if liveCount > 0 {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "\(liveCount) live",
                            labelZH: "\(liveCount) 运行中",
                            tone: .accent,
                            target: nil
                        )
                    } else if task.totalChecklistCount > 0 {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "\(task.completedChecklistCount)/\(task.totalChecklistCount)",
                            labelZH: "\(task.completedChecklistCount)/\(task.totalChecklistCount)",
                            tone: task.completedChecklistCount == task.totalChecklistCount ? .positive : .neutral,
                            target: task.artifacts.hasImplement ? .document("implement.md") : nil
                        )
                    }
                } else if sid.hasPrefix("2.2") {
                    if task.artifacts.reportCount > 0 {
                        let rptWord = task.artifacts.reportCount == 1 ? "report" : "reports"
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "\(task.artifacts.reportCount) \(rptWord)",
                            labelZH: "\(task.artifacts.reportCount) 份报告",
                            tone: .positive,
                            target: nil
                        )
                    } else if state == .active {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "Validate",
                            labelZH: "待校验",
                            tone: .accent,
                            target: .validate
                        )
                    }
                } else if sid == "3.3" {
                    if !uncoveredFiles.isEmpty {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "\(uncoveredFiles.count) uncovered",
                            labelZH: "\(uncoveredFiles.count) 未覆盖",
                            tone: .warning,
                            target: .projectSpecs
                        )
                    } else {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "Specs",
                            labelZH: "规范库",
                            tone: .neutral,
                            target: .projectSpecs
                        )
                    }
                } else if sid == "3.4" {
                    if task.committedOnBranchCount > 0 {
                        let clean = task.isTaskBranchClean == true
                        map[step.id] = StepEvidenceBadge(
                            labelEN: clean ? "\(task.committedOnBranchCount) committed" : "\(task.committedOnBranchCount) · dirty",
                            labelZH: clean ? "\(task.committedOnBranchCount) 已提交" : "\(task.committedOnBranchCount) · 未净",
                            tone: clean ? .positive : .warning,
                            target: nil
                        )
                    } else if state == .active {
                        map[step.id] = StepEvidenceBadge(
                            labelEN: "uncommitted",
                            labelZH: "待提交",
                            tone: .accent,
                            target: nil
                        )
                    }
                } else if sid == "3.5" && state == .active {
                    map[step.id] = StepEvidenceBadge(
                        labelEN: "Archive",
                        labelZH: "可归档",
                        tone: .positive,
                        target: .archive
                    )
                }
            }
        }

        return map
    }

    public static func recommendPrimaryGate(
        task: TaskSnapshot,
        isUmbrella: Bool,
        stepStates: [String: WorkflowStepState]
    ) -> ActionKind? {
        if task.archived {
            return nil
        }
        switch task.phase {
        case .plan:
            if !task.artifacts.hasPrd {
                return .validate
            }
            if !isUmbrella && task.workflowDefinition.requiresContextCuration {
                let hasEmptyManifest = (task.artifacts.hasImplContextManifest || task.artifacts.hasCheckContextManifest)
                    && (task.artifacts.implContextCount == 0 || task.artifacts.checkContextCount == 0)
                if hasEmptyManifest {
                    return .validate
                }
            }
            return .start
        case .execute:
            return .validate
        case .finish:
            return .archive
        case .archive:
            return nil
        }
    }

    // MARK: - Unified Strictly Project-Scoped Execution Stream

    private static func projectOnlyActivities(
        projectPath: String?,
        recentActivities: [ActivityEntry]
    ) -> [TaskExecutionEvent] {
        guard let projectPath, !projectPath.isEmpty else { return [] }
        let normalized = ConfigStore.normalizePath(projectPath)
        return recentActivities
            .filter { ConfigStore.normalizePath($0.projectPath) == normalized }
            .prefix(20)
            .map { entry in
                TaskExecutionEvent(
                    id: "hook-\(entry.id)",
                    timestamp: entry.timestamp,
                    source: .hook,
                    actor: entry.agent.displayName,
                    badge: entry.toolName,
                    summary: entry.targetPath.map { "\($0) — \(entry.summary)" } ?? entry.summary,
                    detailPath: entry.targetPath,
                    outcome: entry.outcome
                )
            }
    }

    private static func buildExecutionStream(
        task: TaskSnapshot,
        scopeTokens: Set<String>,
        recentActivities: [ActivityEntry],
        linkedChannels: [LinkedChannelSummary]
    ) -> [TaskExecutionEvent] {
        let normalizedProject = ConfigStore.normalizePath(task.projectPath)
        var events: [TaskExecutionEvent] = []

        // 1. Hook activities STRICTLY within this task's project (never leak other projects!)
        let projectActivities = recentActivities.filter {
            ConfigStore.normalizePath($0.projectPath) == normalizedProject
        }
        let taskMatchedActivities = projectActivities.filter { entry in
            guard let tid = entry.taskId, !tid.isEmpty else { return false }
            return scopeTokens.contains(tid.lowercased())
        }
        let chosenActivities = taskMatchedActivities.isEmpty ? projectActivities : taskMatchedActivities
        for entry in chosenActivities.prefix(15) {
            events.append(
                TaskExecutionEvent(
                    id: "hook-\(entry.id)",
                    timestamp: entry.timestamp,
                    source: .hook,
                    actor: entry.agent.displayName,
                    badge: entry.toolName,
                    summary: entry.targetPath.map { "\($0) — \(entry.summary)" } ?? entry.summary,
                    detailPath: entry.targetPath,
                    outcome: entry.outcome
                )
            )
        }

        // 2. Durable channel milestones from linked channels
        for summary in linkedChannels {
            let sourceEvents = summary.channel.timelineEvents.isEmpty
                ? summary.channel.recentMessages
                : summary.channel.timelineEvents
            for ev in sourceEvents where ev.kind != "progress" {
                let outcome: ActivityOutcome = switch ev.kind {
                case "error", "killed", "undeliverable": .failed
                case "supervisor_warning": .waiting
                case "done": .succeeded
                case "turn_finished": ev.outcome == "error" ? .failed : .succeeded
                case "turn_started", "spawned": .running
                default: .info
                }
                let badge: String
                if ev.kind == "thread" {
                    badge = ev.thread ?? ev.threadAction ?? "thread"
                } else {
                    badge = ev.kind
                }
                let oneLine = ev.text
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let summaryText = oneLine.count > 120 ? String(oneLine.prefix(119)) + "…" : oneLine
                events.append(
                    TaskExecutionEvent(
                        id: "ch-\(summary.channel.id)#\(ev.seq)",
                        timestamp: ev.timestamp,
                        source: .channel,
                        actor: ev.workerId ?? ev.by,
                        badge: badge,
                        summary: summaryText.isEmpty ? ev.kind : summaryText,
                        outcome: outcome,
                        channelId: summary.channel.id,
                        workerId: ev.workerId,
                        threadId: ev.thread
                    )
                )
            }
        }

        return Array(events.sorted { $0.timestamp > $1.timestamp }.prefix(24))
    }
}
