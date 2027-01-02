import SwiftUI
import TrellisCore

struct FlowTabView: View {
    let store: HUDStore

    private enum StepDisplayMode: Equatable {
        case current
        case all
        case pinned(phaseId: String)
    }

    var initialShowManifestInspector: Bool = false
    @State private var expandedChecklistGroups: Set<String> = ["implement.md", "prd.md"]
    @State private var stepDisplayMode: StepDisplayMode = .current
    @State private var showManifestInspector: Bool = false
    @State private var manifestItems: [ContextManifestItem] = []
    @State private var isLoadingManifests: Bool = false
    @State private var showAllSubtasks: Bool = false

    init(store: HUDStore, initialShowManifestInspector: Bool = false) {
        self.store = store
        self.initialShowManifestInspector = initialShowManifestInspector
        self._showManifestInspector = State(initialValue: initialShowManifestInspector)
    }

    var body: some View {
        let l10n = store.l10n
        let projection = store.taskExecutionProjection

        GeometryReader { geo in
            let isCompact = geo.size.height < 420

            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: isCompact ? 8 : 10) {
                        if let task = store.selectedTask {
                            missionHeaderCard(task: task, projection: projection, l10n: l10n)
                            pipelineCard(task: task, projection: projection, isCompact: isCompact, l10n: l10n)

                            if !projection.linkedChannels.isEmpty || !projection.matchedSessions.isEmpty {
                                linkedChannelsStrip(projection: projection, l10n: l10n)
                            }

                            if projection.parentTask != nil || !projection.subtaskItems.isEmpty {
                                subtaskDAGCard(task: task, projection: projection, l10n: l10n)
                            }

                            if task.totalChecklistCount > 0 || !task.record.subtasks.isEmpty {
                                checklistAndSubtasksCard(task: task, l10n: l10n)
                            }
                        } else {
                            noTaskCard(l10n: l10n)
                        }

                        gitAndSpecCard(projection: projection, l10n: l10n)

                        if !projection.executionStream.isEmpty {
                            executionStreamCard(projection: projection, l10n: l10n)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, isCompact ? 8 : 10)
                    .padding(.bottom, 16)
                }

                if let running = store.runningAction {
                    runningActionDrawer(running, l10n: l10n)
                } else if let result = store.lastActionResult, store.showActionOutput {
                    actionOutputDrawer(result, l10n: l10n)
                }

                Divider().opacity(0.6)
                humanGateActionBar(projection: projection, l10n: l10n)
            }
        }
        .onChange(of: store.selectedTask?.id) { _, _ in
            stepDisplayMode = .current
            showManifestInspector = false
            manifestItems = []
            showAllSubtasks = false
        }
        .onChange(of: store.selectedTask?.workflowDefinition.phases) { _, newPhases in
            if case .pinned(let phaseId) = stepDisplayMode,
               !(newPhases ?? []).contains(where: { $0.id == phaseId }) {
                stepDisplayMode = .current
            }
        }
        .task(id: manifestReloadKey) {
            guard let task = store.selectedTask,
                  (showManifestInspector || task.artifacts.hasImplContextManifest || task.artifacts.hasCheckContextManifest)
            else { return }
            if showManifestInspector { isLoadingManifests = true }
            let loaded = await store.loadContextManifests(for: task)
            guard !Task.isCancelled else { return }
            manifestItems = loaded
            isLoadingManifests = false
        }
    }

    private var manifestReloadKey: String {
        "\(store.selectedTask?.id ?? "none")|\(showManifestInspector)|\(store.selectedTask?.artifacts.implContextCount ?? 0)|\(store.selectedTask?.artifacts.checkContextCount ?? 0)"
    }

    // MARK: - No Task Empty State

    private func noTaskCard(l10n: L10n) -> some View {
        WorkbenchCard {
            if store.selectedProject == nil {
                VStack(spacing: 8) {
                    EmptyStatePlaceholder(
                        systemImage: "tray",
                        title: l10n.t("No Watched Project", "暂无监听项目")
                    )
                    Button(l10n.t("Add Folder…", "添加目录…")) {
                        store.addRootFolderInteractive()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.bottom, 8)
            } else {
                EmptyStatePlaceholder(
                    systemImage: "tray",
                    title: l10n.t("No Active Task", "暂无进行中任务"),
                    subtitle: "trellis task create"
                )
            }
        }
    }

    // MARK: - 1. Task Mission Header (Full Title, Branch/WT, Context Summary)

    private func missionHeaderCard(
        task: TaskSnapshot,
        projection: TaskExecutionProjection,
        l10n: L10n
    ) -> some View {
        let displayStatus = TaskHierarchy.displayStatus(for: task, allTasks: store.allProjectTasks)
        let isChildDrivenActive = displayStatus == "active" && task.record.status.lowercased() == "planning"
        let statusColor: Color = task.isDone ? .green : (isChildDrivenActive ? .teal : (displayStatus == "in_progress" ? .blue : .secondary))
        let taskSlug = (task.dir as NSString).lastPathComponent

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.record.title.isEmpty ? taskSlug : task.record.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Text(taskSlug)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let pkg = task.record.package, !pkg.isEmpty {
                            Text("· \(pkg)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }

                        if let assignee = task.record.assignee, !assignee.isEmpty {
                            Text("· @\(assignee)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    if task.record.priority.uppercased() == "P0" || task.record.priority.uppercased() == "P1" {
                        StatusPill(text: task.record.priority, color: priorityColor(task.record.priority))
                    }
                    StatusPill(text: l10n.taskStatusLabel(displayStatus), color: statusColor)
                        .help(isChildDrivenActive
                            ? l10n.t(
                                "Displayed as active because child tasks are active or completed (stored status: planning)",
                                "因存在进行中或已完成的子任务而显示为 active（原始状态：planning）"
                            )
                            : l10n.t("Task status: \(displayStatus)", "任务状态：\(displayStatus)"))
                    workflowSourcePill(task: task, l10n: l10n)
                    workflowCheckButton(l10n: l10n)
                }
            }

            let summaryText = task.excerpt.isEmpty ? task.record.description : task.excerpt
            if !summaryText.isEmpty {
                let firstLine = summaryText
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !firstLine.isEmpty {
                    InlineMarkdownText(firstLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Single scannable artifact & git metadata rail
            let hasLeftGitMeta = (task.record.branch.map { !$0.isEmpty } ?? false)
                || task.resolvedWorktreePath != nil
                || task.committedOnBranchCount > 0
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let branch = task.record.branch, !branch.isEmpty {
                        let label = task.record.baseBranch.flatMap { !$0.isEmpty && $0 != branch ? "\(branch) → \($0)" : nil } ?? branch
                        StatusPill(text: label, color: .secondary, systemImage: "arrow.triangle.branch")
                    }
                    if let wtPath = task.resolvedWorktreePath {
                        let wtName = URL(fileURLWithPath: wtPath).lastPathComponent
                        if task.worktreeExists == false {
                            StatusPill(
                                text: l10n.t("WT missing · \(wtName)", "工作树缺失 · \(wtName)"),
                                color: .orange,
                                systemImage: "exclamationmark.triangle.fill"
                            )
                        } else {
                            Button {
                                store.revealInFinder(path: wtPath)
                            } label: {
                                StatusPill(text: "WT · \(wtName)", color: .purple, systemImage: "folder")
                            }
                            .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                        }
                    }
                    if task.committedOnBranchCount > 0 {
                        switch task.isTaskBranchClean {
                        case .some(true):
                            StatusPill(
                                text: l10n.t("\(task.committedOnBranchCount) committed", "已提交 \(task.committedOnBranchCount)"),
                                color: .green,
                                systemImage: "checkmark.circle.fill"
                            )
                        case .some(false):
                            StatusPill(
                                text: l10n.t("\(task.committedOnBranchCount) commits · dirty", "已提交 \(task.committedOnBranchCount) · 未净"),
                                color: .orange,
                                systemImage: "circle.dotted"
                            )
                        case .none:
                            StatusPill(
                                text: l10n.t("\(task.committedOnBranchCount) on branch", "分支 \(task.committedOnBranchCount) 提交"),
                                color: .secondary,
                                systemImage: "arrow.triangle.branch"
                            )
                        }
                    }

                    if hasLeftGitMeta {
                        Divider().frame(height: 12).opacity(0.45)
                    }

                    artifactChip(l10n.t("PRD", "PRD"), ready: task.artifacts.hasPrd, docPath: "prd.md")
                    if task.workflowDefinition.requiresContextCuration || task.artifacts.hasDesign {
                        artifactChip(l10n.t("Design", "设计"), ready: task.artifacts.hasDesign, docPath: "design.md")
                    }
                    if task.workflowDefinition.requiresContextCuration || task.artifacts.hasImplement {
                        artifactChip(l10n.t("Implement", "实施"), ready: task.artifacts.hasImplement, docPath: "implement.md")
                    }
                    if task.artifacts.researchCount > 0,
                       let firstResearch = task.artifacts.documentPaths.first(where: { $0.lowercased().hasPrefix("research/") }) {
                        Button {
                            store.openTaskDocInDocsTab(firstResearch)
                        } label: {
                            StatusPill(
                                text: l10n.t("Research ×\(task.artifacts.researchCount)", "调研 ×\(task.artifacts.researchCount)"),
                                color: .secondary
                            )
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                    }
                    if !projection.uncoveredModifiedFiles.isEmpty {
                        Button {
                            store.docsSubMode = .projectSpecs
                            store.selectedTab = .docsSpecs
                        } label: {
                            StatusPill(
                                text: l10n.t("\(projection.uncoveredModifiedFiles.count) uncovered", "\(projection.uncoveredModifiedFiles.count) 未覆盖规范"),
                                color: .orange,
                                systemImage: "shield.slash"
                            )
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.76), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.75)
        )
    }

    // MARK: - 2. Interactive 4-Phase Gate Rail & Step Evidence Ledger

    private func pipelineCard(
        task: TaskSnapshot,
        projection: TaskExecutionProjection,
        isCompact: Bool,
        l10n: L10n
    ) -> some View {
        let definition = task.workflowDefinition
        let phases = definition.phases.isEmpty ? WorkflowDefinition.canonicalFallback.phases : definition.phases
        let activePhaseDef = phases.first(where: { $0.mappedPhase == task.phase }) ?? phases.last
        let inspectedPhaseDef: WorkflowPhaseDefinition? = {
            if case .pinned(let id) = stepDisplayMode {
                return phases.first(where: { $0.id == id }) ?? activePhaseDef
            }
            return activePhaseDef
        }()
        let missingManifestCount = manifestItems.filter { !$0.existsOnDisk }.count

        return WorkbenchCard(
            title: l10n.t("Workflow Gates", "工作流阶段与门禁"),
            systemImage: "point.3.connected.trianglepath.dotted"
        ) {
            if task.totalChecklistCount > 0 {
                let isUmbrella = TaskHierarchy.isUmbrellaParent(task, in: store.allProjectTasks)
                Text(isUmbrella
                    ? l10n.t("checklist \(task.completedChecklistCount)/\(task.totalChecklistCount)", "清单 \(task.completedChecklistCount)/\(task.totalChecklistCount)")
                    : "\(task.completedChecklistCount)/\(task.totalChecklistCount)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(task.completedChecklistCount == task.totalChecklistCount ? HUDVisuals.inkGreen : Color.secondary)
            }
        } content: {
            // Top phase stepper (parsed phases + Archive milestone)
            HStack(spacing: 0) {
                ForEach(Array(phases.enumerated()), id: \.element.id) { idx, phaseDef in
                    let isDoneStep = task.archived || phaseDef.mappedPhase.order < task.phase.order
                    let isCurrent = !task.archived && phaseDef.mappedPhase == task.phase
                    let isInspected: Bool = {
                        if case .pinned(let id) = stepDisplayMode {
                            return id == phaseDef.id && !isCurrent
                        }
                        return false
                    }()

                    Button {
                        if case .pinned(let id) = stepDisplayMode, id == phaseDef.id {
                            stepDisplayMode = .current
                        } else if isCurrent {
                            stepDisplayMode = .current
                        } else {
                            stepDisplayMode = .pinned(phaseId: phaseDef.id)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            ZStack {
                                Circle()
                                    .fill(
                                        isDoneStep
                                            ? Color.green.opacity(0.22)
                                            : (isCurrent ? Color.accentColor.opacity(0.24) : Color.primary.opacity(0.08))
                                    )
                                    .frame(width: 20, height: 20)
                                if isDoneStep {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(.green)
                                } else {
                                    Text("\(phaseDef.number)")
                                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                                        .monospacedDigit()
                                        .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                                }
                            }

                            StableWeightLabel(
                                text: l10n.phaseDefinitionLabel(phaseDef),
                                fontSize: 11.5,
                                isSelected: isCurrent || isInspected
                            )
                            .foregroundStyle((isCurrent || isInspected) ? .primary : .secondary)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(
                        InteractiveSurfaceButtonStyle(
                            isSelected: isCurrent || isInspected,
                            isCapsule: true,
                            selectedFill: isCurrent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07),
                            selectedBorder: isInspected ? Color.accentColor.opacity(0.45) : .clear
                        )
                    )
                    .help(l10n.t("Inspect Phase \(phaseDef.number) gates", "查看阶段 \(phaseDef.number) 门禁步骤"))

                    Rectangle()
                        .fill(isDoneStep ? Color.green.opacity(0.55) : Color.primary.opacity(0.14))
                        .frame(height: 1.5)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 3)

                    if idx == phases.count - 1 {
                        archiveMilestoneBadge(
                            stepNumber: (phases.last?.number ?? phases.count) + 1,
                            isArchived: task.archived,
                            l10n: l10n
                        )
                    }
                }
            }

            if !isCompact, let flowSummary = definition.inProgressFlowSummary, !flowSummary.isEmpty, task.phase == .execute {
                let normalizedFlow = flowSummary
                    .replacingOccurrences(of: "->", with: "→")
                    .replacingOccurrences(of: "  ", with: " ")
                    .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                HStack(spacing: 6) {
                    Text("FLOW")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(normalizedFlow)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            if let warning = task.phaseWarning, !warning.isEmpty {
                HStack(alignment: .center, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(warning)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.92))
                    Spacer(minLength: 4)
                    if task.artifacts.hasImplContextManifest || task.artifacts.hasCheckContextManifest {
                        Button(l10n.t("Inspect Manifests", "查看清单")) {
                            showManifestInspector = true
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            }

            // Flat step ledger with clickable gate evidence pills (zero nested box borders)
            if let currentInspect = inspectedPhaseDef, phases.contains(where: { !$0.steps.isEmpty }) {
                let effectiveEvidence: [String: StepEvidenceBadge] = {
                    guard missingManifestCount > 0 else { return projection.stepEvidence }
                    var updated = projection.stepEvidence
                    updated["1.3"] = StepEvidenceBadge(
                        labelEN: "\(missingManifestCount) missing",
                        labelZH: "\(missingManifestCount) 缺失",
                        tone: .warning,
                        target: .contextManifests
                    )
                    return updated
                }()
                let effectiveStates: [String: WorkflowStepState] = {
                    guard missingManifestCount > 0 else { return projection.stepStates }
                    var updated = projection.stepStates
                    updated["1.3"] = .active
                    return updated
                }()
                workflowStepsPanel(
                    task: task,
                    phases: phases,
                    inspectedPhase: currentInspect,
                    stepStates: effectiveStates,
                    stepEvidence: effectiveEvidence,
                    missingManifestCount: missingManifestCount,
                    l10n: l10n
                )
            }

            if showManifestInspector {
                contextManifestInspector(task: task, l10n: l10n)
            }
        }
    }

    private func workflowStepsPanel(
        task: TaskSnapshot,
        phases: [WorkflowPhaseDefinition],
        inspectedPhase: WorkflowPhaseDefinition,
        stepStates: [String: WorkflowStepState],
        stepEvidence: [String: StepEvidenceBadge],
        missingManifestCount: Int,
        l10n: L10n
    ) -> some View {
        let showingAll = (stepDisplayMode == .all)
        let displayedPhases = showingAll ? phases : [inspectedPhase]
        let isInspectingNonCurrent = !showingAll && !task.archived && inspectedPhase.mappedPhase != task.phase
        let totalManifestCount = task.artifacts.implContextCount + task.artifacts.checkContextCount

        return VStack(alignment: .leading, spacing: 4) {
            Divider().opacity(0.45)

            HStack(spacing: 8) {
                if showingAll {
                    Text(l10n.t("All Workflow Steps", "完整工作流步骤"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else if isInspectingNonCurrent {
                    Button {
                        stepDisplayMode = .current
                    } label: {
                        Label(l10n.t("Back to Phase \(task.phase.order + 1)", "回到当前阶段"), systemImage: "arrow.uturn.backward")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("Phase \(inspectedPhase.number) · \(l10n.phaseDefinitionLabel(inspectedPhase))")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if totalManifestCount > 0 || (!TaskHierarchy.isUmbrellaParent(task, in: store.allProjectTasks) && (task.artifacts.hasImplContextManifest || task.artifacts.hasCheckContextManifest)) {
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            showManifestInspector.toggle()
                        }
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: missingManifestCount > 0 ? "exclamationmark.triangle.fill" : "list.bullet.rectangle.portrait")
                                .font(.system(size: 9.5))
                            Text(missingManifestCount > 0
                                ? l10n.t(
                                    "Context (\(task.artifacts.implContextCount)+\(task.artifacts.checkContextCount) · \(missingManifestCount) missing)",
                                    "上下文 (\(task.artifacts.implContextCount)+\(task.artifacts.checkContextCount) · \(missingManifestCount) 缺失)"
                                )
                                : l10n.t(
                                    "Context (\(task.artifacts.implContextCount)+\(task.artifacts.checkContextCount))",
                                    "上下文 (\(task.artifacts.implContextCount)+\(task.artifacts.checkContextCount))"
                                ))
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                        }
                        .foregroundStyle(missingManifestCount > 0 ? HUDVisuals.inkOrange : (showManifestInspector ? HUDVisuals.inkBlue : Color.secondary))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(InteractiveSurfaceButtonStyle(
                        isSelected: showManifestInspector || missingManifestCount > 0,
                        cornerRadius: 4,
                        selectedFill: (missingManifestCount > 0 ? HUDVisuals.inkOrange : Color.accentColor).opacity(0.14)
                    ))
                }

                Button {
                    stepDisplayMode = showingAll ? .current : .all
                } label: {
                    HStack(spacing: 3) {
                        Text(showingAll ? l10n.t("Current only", "仅看当前") : l10n.t("All steps", "全部步骤"))
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: showingAll ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(displayedPhases) { phaseDef in
                    if showingAll {
                        Text("Phase \(phaseDef.number) · \(l10n.phaseDefinitionLabel(phaseDef))")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(phaseDef.mappedPhase == task.phase && !task.archived ? Color.accentColor : Color.secondary)
                            .padding(.top, phaseDef.id == displayedPhases.first?.id ? 2 : 6)
                    }

                    ForEach(phaseDef.steps) { step in
                        let state = stepStates[step.id] ?? .pending
                        workflowStepRow(
                            step: step,
                            state: state,
                            evidence: stepEvidence[step.id],
                            l10n: l10n
                        )
                    }
                }
            }
        }
    }

    private func workflowStepRow(
        step: WorkflowStepDefinition,
        state: WorkflowStepState,
        evidence: StepEvidenceBadge?,
        l10n: L10n
    ) -> some View {
        let iconName: String
        let iconColor: Color
        switch state {
        case .done:
            iconName = "checkmark.circle.fill"
            iconColor = .green
        case .active:
            iconName = "arrowtriangle.right.circle.fill"
            iconColor = .accentColor
        case .pending:
            iconName = "circle"
            iconColor = .secondary.opacity(0.8)
        case .optional:
            iconName = "circle.dashed"
            iconColor = .secondary.opacity(0.55)
        }

        let reqSuffix = l10n.stepRequirementLabel(step.requirement).map { " (\($0))" } ?? ""
        let detailSuffix = step.detail.flatMap { $0.isEmpty ? nil : " — \($0)" } ?? ""

        return HStack(alignment: .center, spacing: 7) {
            Image(systemName: iconName)
                .font(.system(size: 10.5))
                .foregroundStyle(iconColor)
                .frame(width: 13)

            Text(step.id)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(state == .active ? Color.accentColor : Color.secondary)
                .frame(minWidth: 26, alignment: .leading)

            Text(step.title)
                .font(.system(size: 11.5, weight: state == .active ? .semibold : .regular))
                .foregroundStyle(
                    state == .optional
                        ? Color.secondary
                        : (state == .done ? Color.primary.opacity(0.78) : Color.primary)
                )
                .lineLimit(1)

            if let req = l10n.stepRequirementLabel(step.requirement) {
                Text(req)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary.opacity(0.85))
            }

            Spacer(minLength: 6)

            if let evidence {
                evidenceButton(evidence, l10n: l10n)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3.5)
        .background(
            state == .active ? Color.accentColor.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .help("\(step.id) \(step.title)\(reqSuffix)\(detailSuffix)")
    }

    @ViewBuilder
    private func evidenceButton(_ badge: StepEvidenceBadge, l10n: L10n) -> some View {
        let color: Color = switch badge.tone {
        case .positive: HUDVisuals.inkGreen
        case .accent: HUDVisuals.inkBlue
        case .warning: HUDVisuals.inkOrange
        case .neutral: .secondary
        }
        let label = l10n.t(badge.labelEN, badge.labelZH)

        if let target = badge.target {
            Button {
                handleStepEvidenceTarget(target)
            } label: {
                HStack(spacing: 3) {
                    Text(label)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 7.5, weight: .semibold))
                        .opacity(0.7)
                }
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(color.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        } else {
            Text(label)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(color.opacity(0.12), in: Capsule())
        }
    }

    private func handleStepEvidenceTarget(_ target: StepEvidenceTarget) {
        switch target {
        case .document(let relPath):
            if relPath == "task.json", let dir = store.selectedTaskDirectoryPath {
                store.openInEditor(path: (dir as NSString).appendingPathComponent("task.json"))
            } else {
                store.openTaskDocInDocsTab(relPath)
            }
        case .contextManifests:
            withAnimation(.easeOut(duration: 0.14)) {
                showManifestInspector.toggle()
            }
        case .projectSpecs:
            store.docsSubMode = .projectSpecs
            store.selectedTab = .docsSpecs
        case .validate:
            store.runValidate()
        case .start:
            store.runStartTask()
        case .workflowCheck:
            store.runWorkflowCheck()
        case .archive:
            store.runArchiveTask()
        case .terminal:
            store.jumpToTerminal()
        }
    }

    // MARK: - Inline Context Manifest Inspector (`implement.jsonl` / `check.jsonl`)

    private func contextManifestInspector(task: TaskSnapshot, l10n: L10n) -> some View {
        let grouped = Dictionary(grouping: manifestItems, by: \.sourceManifest)
        let order = ["implement.jsonl", "check.jsonl"]

        return VStack(alignment: .leading, spacing: 8) {
            Divider().opacity(0.45)

            HStack {
                Label(
                    l10n.t("Context Manifests (Injected into Sub-Agents)", "上下文注入清单（implement.jsonl / check.jsonl）"),
                    systemImage: "tray.full"
                )
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showManifestInspector = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
            }

            if isLoadingManifests {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(l10n.t("Reading manifests…", "读取清单中…"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else if manifestItems.isEmpty {
                Text(l10n.t(
                    "No real entries yet. Run task.py add-context <task> implement <spec> \"<reason>\" to curate context before start.",
                    "当前无有效注入条目。启动前请运行 task.py add-context 补充规范或调研文件。"
                ))
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
                .padding(.vertical, 2)
            } else {
                ForEach(order, id: \.self) { manifestName in
                    let items = grouped[manifestName] ?? []
                    if !items.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(manifestName)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.primary)
                                Text("(\(items.count))")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(items) { item in
                                Button {
                                    if item.kind == .spec,
                                       let match = store.specs.first(where: { $0.relativePath == item.file || item.file.hasSuffix($0.relativePath) }) {
                                        store.openSpecInDocsTab(match.relativePath)
                                    } else if item.existsOnDisk {
                                        store.openInEditor(path: item.resolvedPath)
                                    }
                                } label: {
                                    HStack(alignment: .center, spacing: 6) {
                                        Circle()
                                            .fill(item.existsOnDisk ? Color.green : Color.red)
                                            .frame(width: 5.5, height: 5.5)
                                        Text(item.kind.rawValue.uppercased())
                                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(manifestKindColor(item.kind))
                                            .frame(width: 54, alignment: .leading)
                                        Text(item.file)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(item.existsOnDisk ? Color.primary : HUDVisuals.inkRed)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .layoutPriority(1)
                                        Spacer(minLength: 10)
                                        if !item.reason.isEmpty {
                                            Text(item.reason)
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                        if !item.existsOnDisk {
                                            Text(l10n.t("MISSING", "缺失"))
                                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                                .foregroundStyle(HUDVisuals.inkRed)
                                                .padding(.horizontal, 4.5)
                                                .padding(.vertical, 1)
                                                .background(HUDVisuals.inkRed.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                                        }
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                }
                                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 5, baseFill: Color.primary.opacity(0.03)))
                                .help(item.existsOnDisk ? "\(item.file)\n\(item.reason)" : "Missing on disk: \(item.resolvedPath)")
                            }
                        }
                    }
                }
            }
        }
    }

    private func manifestKindColor(_ kind: ContextEntryKind) -> Color {
        switch kind {
        case .spec: return .teal
        case .research: return .purple
        case .skill: return .blue
        case .other: return .secondary
        }
    }

    // MARK: - 3. Linked Trellis Channels & Active Agents Strip

    private func linkedChannelsStrip(projection: TaskExecutionProjection, l10n: L10n) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.teal)

            Text(l10n.t("Channels", "协作频道"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(projection.linkedChannels) { summary in
                        let ch = summary.channel
                        let liveCount = ch.liveRunningWorkers.filter { $0.activity == .midTurn }.count
                        let ghostCount = ch.ghostWorkers.count
                        let hasError = ch.workers.contains { $0.lifecycle == .error || $0.lifecycle == .crashed }
                        let chipColor: Color = ghostCount > 0 ? .orange : (liveCount > 0 ? .blue : (hasError ? .red : (ch.type == .forum ? .purple : .teal)))

                        Button {
                            store.openChannelInLiveTab(ch.id)
                        } label: {
                            HStack(spacing: 5) {
                                Text(ch.type == .forum ? "FORUM" : "BUS")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(chipColor)
                                Text(ch.title ?? ch.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.primary)
                                if ch.type == .forum {
                                    Text("\(ch.threads.count)t")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                } else if liveCount > 0 {
                                    Text(l10n.t("\(liveCount) live", "\(liveCount) 运行"))
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(.blue)
                                } else if ghostCount > 0 {
                                    Text(l10n.t("\(ghostCount) ghost", "\(ghostCount) 幽灵"))
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.orange)
                                } else {
                                    Text("\(ch.workers.count)w")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 8))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(
                            isCapsule: true,
                            baseFill: chipColor.opacity(0.11)
                        ))
                        .help(l10n.t(
                            "\(summary.matchReasonEN) · Open in Live tab",
                            "\(summary.matchReasonZH) · 跳转到实时协作"
                        ))
                    }

                    ForEach(projection.matchedSessions.prefix(3)) { session in
                        let stColor = HUDVisuals.color(for: session.status)
                        Button {
                            store.jumpToSession(session)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: HUDVisuals.icon(for: session.status))
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(stColor)
                                Text(session.agent.displayName)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                Text(l10n.statusLabel(session.status))
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(stColor)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true, baseFill: stColor.opacity(0.12)))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.62), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - 4. Subtask / Multi-Worktree DAG Execution Matrix

    private func subtaskDAGCard(
        task: TaskSnapshot,
        projection: TaskExecutionProjection,
        l10n: L10n
    ) -> some View {
        let childrenProgress = TaskHierarchy.childrenProgress(for: task, in: store.allProjectTasks)
        let items = projection.subtaskItems
        let ghostChildCount = items.filter { $0.matchedWorkers.first?.isGhostProcess == true }.count
        let healthyActiveCount = items.filter { item in
            !item.task.archived
                && item.matchedWorkers.first?.isGhostProcess != true
                && ["in_progress", "active"].contains(item.displayStatus.lowercased())
        }.count
        let displayLimit = 8
        let visibleItems = (showAllSubtasks || items.count <= displayLimit) ? items : Array(items.prefix(displayLimit))
        let archivedSiblingSlugs = Set(items.filter { $0.task.archived }.map { ($0.task.dir as NSString).lastPathComponent })

        return WorkbenchCard(
            title: items.isEmpty ? l10n.t("Parent Task", "所属父任务") : l10n.t("Subtask Execution Matrix", "子任务并行执行矩阵"),
            systemImage: "list.bullet.indent"
        ) {
            HStack(spacing: 6) {
                if let progress = childrenProgress {
                    Text("\(progress.completed)/\(progress.total)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(progress.completed == progress.total ? HUDVisuals.inkGreen : Color.primary)
                }
                if healthyActiveCount > 1 {
                    StatusPill(
                        text: l10n.t("\(healthyActiveCount) parallel", "\(healthyActiveCount) 并行"),
                        color: .teal,
                        systemImage: "arrow.triangle.branch"
                    )
                }
                if ghostChildCount > 0 {
                    StatusPill(
                        text: l10n.t("\(ghostChildCount) ghost", "\(ghostChildCount) 幽灵"),
                        color: .orange,
                        systemImage: "exclamationmark.triangle.fill"
                    )
                }
            }
        } content: {
            if let parent = projection.parentTask {
                let parentLabel = parent.record.title.isEmpty ? parent.dir : parent.record.title
                Button {
                    store.openTaskReference(parent.dir, projectHint: parent.projectPath)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.turn.left.up")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.accentColor)
                        Text(l10n.t("Parent:", "父任务:"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text(parentLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(parent.archived ? .secondary : HUDVisuals.inkBlue)
                            .lineLimit(1)
                        if parent.archived {
                            Text(l10n.t("archived", "已归档"))
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6, baseFill: Color.primary.opacity(0.04)))
            }

            if let progress = childrenProgress, progress.total > 0 {
                HUDProgressBar(
                    value: Double(progress.completed),
                    total: Double(progress.total),
                    tint: progress.completed == progress.total ? HUDVisuals.inkGreen : HUDVisuals.inkTeal
                )
            }

            if !visibleItems.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(visibleItems.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 {
                            Divider().opacity(0.35)
                        }
                        subtaskMatrixRow(item, archivedSiblingSlugs: archivedSiblingSlugs, l10n: l10n)
                    }
                }

                if items.count > displayLimit {
                    Button {
                        showAllSubtasks.toggle()
                    } label: {
                        Text(showAllSubtasks
                            ? l10n.t("Show fewer", "收起部分")
                            : l10n.t("Show all \(items.count) subtasks", "展开全部 \(items.count) 个子任务"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
        }
    }

    private func subtaskMatrixRow(_ item: SubtaskExecutionItem, archivedSiblingSlugs: Set<String>, l10n: L10n) -> some View {
        let child = item.task
        let slug = (child.dir as NSString).lastPathComponent
        let primaryWorker = item.matchedWorkers.first
        let primarySession = item.matchedSessions.first
        let isGhost = primaryWorker?.isGhostProcess == true

        return HStack(spacing: 8) {
            Button {
                store.openTaskReference(child.dir, projectHint: child.projectPath)
            } label: {
                HStack(spacing: 8) {
                    // Mini 4-stage progress dots (Plan · Exec · Finish · Archive)
                    HStack(spacing: 2.5) {
                        ForEach(0..<4, id: \.self) { dotIdx in
                            let filled = child.archived || dotIdx < item.effectivePhase.order
                            let active = !child.archived && dotIdx == item.effectivePhase.order
                            let dotColor: Color = {
                                if active && isGhost { return HUDVisuals.inkOrange }
                                if filled { return HUDVisuals.inkGreen }
                                if active { return HUDVisuals.inkBlue }
                                return Color.primary.opacity(0.24)
                            }()
                            Circle()
                                .fill(dotColor)
                                .frame(width: 5.5, height: 5.5)
                        }
                    }

                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text(child.record.title.isEmpty ? slug : child.record.title)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(child.archived ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        HStack(spacing: 6) {
                            Text(slug)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            if let wt = item.worktreeName {
                                Text("wt:\(wt)")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(HUDVisuals.inkPurple)
                                    .lineLimit(1)
                            }

                            if !item.dependencySlugs.isEmpty {
                                let allDepsDone = item.dependencySlugs.allSatisfy { archivedSiblingSlugs.contains($0) }
                                Text("deps:\(item.dependencySlugs.map { String($0.prefix(8)) }.joined(separator: ","))")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(allDepsDone ? HUDVisuals.inkGreen : HUDVisuals.inkAmber)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    if child.totalChecklistCount > 0 {
                        Text("\(child.completedChecklistCount)/\(child.totalChecklistCount)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6))

            if let worker = primaryWorker, let channelId = item.linkedChannelId {
                Button {
                    store.openChannelInLiveTab(channelId, workerId: worker.workerId)
                } label: {
                    let wColor = worker.isGhostProcess ? Color.orange : HUDVisuals.color(for: worker.lifecycle)
                    let text: String = {
                        if worker.isGhostProcess { return l10n.t("ghost", "幽灵") }
                        if worker.lifecycle == .running && worker.activity == .midTurn {
                            return l10n.t("mid-turn", "执行中")
                        }
                        return l10n.workerLifecycleLabel(worker.lifecycle)
                    }()
                    StatusPill(text: text, color: wColor)
                }
                .buttonStyle(.plain)
            } else if let session = primarySession {
                StatusPill(
                    text: l10n.statusLabel(session.status),
                    color: HUDVisuals.color(for: session.status)
                )
            } else {
                Text(child.archived ? l10n.t("archived", "已归档") : l10n.taskStatusLabel(item.displayStatus))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(child.isDone ? HUDVisuals.inkGreen : Color.secondary)
                    .frame(minWidth: 52, alignment: .trailing)
            }
        }
    }

    // MARK: - Helpers

    private func workflowCheckButton(l10n: L10n) -> some View {
        let isRunning = store.runningAction == .workflowCheck
        return Button {
            store.runWorkflowCheck()
        } label: {
            Group {
                if isRunning {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .foregroundStyle(isRunning ? Color.teal : Color.secondary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background((isRunning ? Color.teal : Color.secondary).opacity(0.14), in: Capsule())
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
        .disabled(store.selectedProject == nil || store.isAnyMutationRunning)
        .help(l10n.t(
            "Run task.py workflow-check to validate W01-W08 workflow contracts",
            "运行 task.py workflow-check 校验 W01-W08 工作流契约"
        ))
    }

    @ViewBuilder
    private func workflowSourcePill(task: TaskSnapshot, l10n: L10n) -> some View {
        if let workflowId = task.workflowDefinition.id {
            let pill = StatusPill(
                text: workflowId,
                color: .purple,
                systemImage: "point.3.connected.trianglepath.dotted"
            )
            if task.workflowDefinition.isParsedFromFile {
                let fullPath = (task.projectPath as NSString).appendingPathComponent(task.workflowDefinition.sourcePath)
                Button {
                    store.openInEditor(path: fullPath)
                } label: {
                    pill
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
            } else {
                pill
            }
        }
    }

    private func archiveMilestoneBadge(stepNumber: Int, isArchived: Bool, l10n: L10n) -> some View {
        HStack(spacing: 5) {
            ZStack {
                Circle()
                    .fill(isArchived ? Color.green.opacity(0.22) : Color.primary.opacity(0.08))
                    .frame(width: 20, height: 20)
                if isArchived {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Text("\(stepNumber)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Text(l10n.phaseLabel(.archive))
                .font(.system(size: 11.5, weight: isArchived ? .semibold : .medium))
                .foregroundStyle(isArchived ? .primary : .secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func artifactChip(_ name: String, ready: Bool, docPath: String? = nil) -> some View {
        let pill = StatusPill(
            text: name,
            color: ready ? .green : .secondary,
            systemImage: ready ? "checkmark.circle.fill" : "circle.dashed"
        )
        if ready, let docPath {
            Button {
                store.openTaskDocInDocsTab(docPath)
            } label: {
                pill
            }
            .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
        } else {
            pill
        }
    }

    // MARK: - 5. Checklist Progress & Subtasks

    private func checklistAndSubtasksCard(task: TaskSnapshot, l10n: L10n) -> some View {
        let total = task.totalChecklistCount
        let done = task.completedChecklistCount

        return WorkbenchCard(
            title: total > 0 ? l10n.t("Checklist", "任务清单") : l10n.t("Subtasks", "子任务"),
            systemImage: total > 0 ? "checklist" : "list.bullet.indent"
        ) {
            if total > 0 {
                Text("\(done)/\(total)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(done == total ? Color.green : Color.primary)
            }
        } content: {
            if total > 0 {
                HUDProgressBar(
                    value: Double(done),
                    total: Double(total),
                    tint: done == total ? .green : .accentColor
                )

                let grouped = Dictionary(grouping: task.checklist, by: \.sourceFile)
                let sortedKeys = grouped.keys.sorted()

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(sortedKeys, id: \.self) { file in
                        let items = grouped[file] ?? []
                        let groupDone = items.filter(\.isCompleted).count
                        let isExpanded = Binding<Bool>(
                            get: { expandedChecklistGroups.contains(file) },
                            set: { newVal in
                                if newVal { expandedChecklistGroups.insert(file) }
                                else { expandedChecklistGroups.remove(file) }
                            }
                        )

                        DisclosureGroup(isExpanded: isExpanded) {
                            VStack(alignment: .leading, spacing: 3.5) {
                                ForEach(items) { item in
                                    let locationTip = item.section.flatMap { raw -> String? in
                                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                                        return trimmed.isEmpty ? nil : "\(trimmed) · L\(item.lineNumber)"
                                    }
                                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                                        Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(item.isCompleted ? Color.green : Color.secondary)
                                        InlineMarkdownText(item.text)
                                            .font(.system(size: 11.5))
                                            .strikethrough(item.isCompleted, color: .secondary.opacity(0.6))
                                            .foregroundStyle(item.isCompleted ? .secondary : .primary)
                                    }
                                    .padding(.vertical, 1)
                                    .help(locationTip ?? "L\(item.lineNumber)")
                                }
                            }
                            .padding(.top, 4)
                            .padding(.leading, 4)
                        } label: {
                            HStack(spacing: 6) {
                                Text(file)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.primary)
                                Text("\(groupDone)/\(items.count)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }
            }

            if !task.record.subtasks.isEmpty {
                if total > 0 { Divider().opacity(0.4) }
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(task.record.subtasks.enumerated()), id: \.offset) { _, sub in
                        HStack(spacing: 6) {
                            Image(systemName: sub.isCompleted ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11))
                                .foregroundStyle(sub.isCompleted ? .green : .secondary)
                            Text(sub.name)
                                .font(.system(size: 11.5))
                                .foregroundStyle(sub.isCompleted ? .secondary : .primary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 6. Git Changes & Spec Coverage

    @ViewBuilder
    private func gitHeaderTrailing(git: GitStatusSnapshot?, projection: TaskExecutionProjection, l10n: L10n) -> some View {
        HStack(spacing: 6) {
            if let git {
                if let branch = git.branch {
                    StatusPill(
                        text: git.isDetachedHead ? "HEAD \(branch)" : branch,
                        color: .primary,
                        systemImage: "arrow.triangle.branch"
                    )
                }
                if git.ahead > 0 || git.behind > 0 {
                    StatusPill(text: "↑\(git.ahead) ↓\(git.behind)", color: .secondary)
                }
                if !projection.uncoveredModifiedFiles.isEmpty {
                    StatusPill(
                        text: l10n.t("\(projection.uncoveredModifiedFiles.count) uncovered", "\(projection.uncoveredModifiedFiles.count) 未覆盖"),
                        color: .orange,
                        systemImage: "shield.slash"
                    )
                }
                StatusPill(
                    text: git.isClean
                        ? l10n.t("Clean", "干净")
                        : l10n.t("\(git.changes.count) dirty", "\(git.changes.count) 处改动"),
                    color: git.isClean ? .green : .orange
                )
            } else {
                Text(l10n.t("No Git repo", "非 Git 仓库"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func gitAndSpecCard(projection: TaskExecutionProjection, l10n: L10n) -> some View {
        let git = store.gitStatus
        let hasMissingWorktreeWarning = store.selectedTask?.resolvedWorktreePath != nil
            && store.selectedTask?.worktreeExists == false
        let hasChanges = git?.changes.isEmpty == false

        if !hasMissingWorktreeWarning && !hasChanges {
            WorkbenchCard(
                title: l10n.t("Git & Spec Coverage", "Git 改动与规范覆盖"),
                systemImage: "arrow.triangle.branch",
                headerTrailing: { gitHeaderTrailing(git: git, projection: projection, l10n: l10n) }
            )
        } else {
            let specsByModifiedFile: [String: [SpecDocument]] = {
                var map: [String: [SpecDocument]] = [:]
                for spec in store.specs {
                    for path in spec.matchedModifiedFiles {
                        map[path, default: []].append(spec)
                    }
                }
                return map
            }()
            let uncoveredSet = Set(projection.uncoveredModifiedFiles)

            WorkbenchCard(
                title: l10n.t("Git & Spec Coverage", "Git 改动与规范覆盖"),
                systemImage: "arrow.triangle.branch"
            ) {
                gitHeaderTrailing(git: git, projection: projection, l10n: l10n)
            } content: {
                if let missingWT = store.selectedTask?.resolvedWorktreePath,
                   store.selectedTask?.worktreeExists == false {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                        Text(l10n.t(
                            "Task worktree not found (\(HUDVisuals.abbreviateHome(missingWT))); showing main repository status.",
                            "任务工作树目录不存在（\(HUDVisuals.abbreviateHome(missingWT))），当前回退显示主仓库状态。"
                        ))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.primary.opacity(0.9))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                }

                if let git, !git.changes.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(git.changes.prefix(10)) { change in
                            let matchedSpecs = specsByModifiedFile[change.path] ?? []
                            let isUncovered = uncoveredSet.contains(change.path)
                            HStack(alignment: .center, spacing: 6) {
                                Text(HUDVisuals.shortBadge(for: change.kind))
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(HUDVisuals.color(for: change.kind))
                                    .frame(width: 15, height: 15)
                                    .background(HUDVisuals.color(for: change.kind).opacity(0.16), in: RoundedRectangle(cornerRadius: 3.5))

                                Text(change.path)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer(minLength: 6)

                                if !matchedSpecs.isEmpty {
                                    HStack(spacing: 4) {
                                        ForEach(matchedSpecs.prefix(2)) { spec in
                                            Button {
                                                store.openSpecInDocsTab(spec.relativePath)
                                            } label: {
                                                StatusPill(text: spec.name, color: .green, systemImage: "checkmark.shield")
                                            }
                                            .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                                        }
                                        if matchedSpecs.count > 2 {
                                            Text("+\(matchedSpecs.count - 2)")
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                } else if isUncovered {
                                    Text(l10n.t("no spec", "无规范"))
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.orange.opacity(0.9))
                                }
                            }
                        }
                        if git.changes.count > 10 {
                            Text(l10n.t(
                                "…and \(git.changes.count - 10) more modified files",
                                "…以及其余 \(git.changes.count - 10) 个改动文件"
                            ))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 7. Unified Task Execution Stream (Hook + Channel Milestones, Strictly Project-Scoped)

    private func executionStreamCard(projection: TaskExecutionProjection, l10n: L10n) -> some View {
        let entries = Array(projection.executionStream.prefix(12))

        return WorkbenchCard(
            title: l10n.t("Execution Stream", "执行轨迹（Hook 与频道）"),
            systemImage: "clock.arrow.2.circlepath"
        ) {
            Text("\(projection.executionStream.count)")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(entries) { ev in
                    HStack(alignment: .center, spacing: 7) {
                        Circle()
                            .fill(HUDVisuals.color(for: ev.outcome))
                            .frame(width: 6, height: 6)

                        Text(HUDVisuals.shortTime(ev.timestamp))
                            .font(.system(size: 9.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)

                        Text(ev.source == .channel ? "CH" : "HK")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ev.source == .channel ? Color.teal : Color.blue)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background((ev.source == .channel ? Color.teal : Color.blue).opacity(0.14), in: RoundedRectangle(cornerRadius: 3))

                        Text(ev.actor)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if let badge = ev.badge, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 3))
                        }

                        Text(ev.summary)
                            .font(.system(size: 11))
                            .foregroundStyle(.primary.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        if let channelId = ev.channelId {
                            Button {
                                store.openChannelInLiveTab(channelId, workerId: ev.workerId, threadId: ev.threadId)
                            } label: {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 1.5)
                }
            }
        }
    }

    // MARK: - Action Output Drawer & Phase-Aware Human-Gate Action Bar

    private func runningActionDrawer(_ action: ActionKind, l10n: L10n) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(l10n.t("Running \(action.rawValue)…", "正在执行 \(actionLabel(action, l10n: l10n))…"))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.9))
    }

    private func actionOutputDrawer(_ result: ActionResult, l10n: L10n) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(result.success ? Color.green : Color.red)
                Text("\(actionLabel(result.action, l10n: l10n)) (\(result.durationMs)ms · exit \(result.exitCode))")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                Spacer()
                Button {
                    store.showActionOutput = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
            }
            let combined = [result.message, result.stdout, result.stderr]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !combined.isEmpty {
                ScrollView {
                    Text(combined)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.88))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 84)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.92))
    }

    private func humanGateActionBar(projection: TaskExecutionProjection, l10n: L10n) -> some View {
        let primary = projection.recommendedPrimaryGate
        let task = store.selectedTask
        let canStart: Bool = {
            guard let task, !task.archived else { return false }
            return task.phase == .plan || task.record.status.lowercased() == "planning"
        }()

        return HStack(spacing: 8) {
            Button {
                store.jumpToTerminal()
            } label: {
                Label(l10n.t("Jump to Terminal", "跳转终端"), systemImage: "terminal")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer(minLength: 4)

            if store.lastActionResult != nil && store.runningAction == nil {
                Button {
                    store.showActionOutput.toggle()
                } label: {
                    Image(systemName: store.showActionOutput ? "chevron.down.square" : "doc.text.magnifyingglass")
                        .font(.system(size: 11.5))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 5))
                .help(l10n.t("Toggle last command output", "展开/收起上次命令输出"))
            }

            gateActionButton(
                title: l10n.t("Validate", "校验"),
                icon: "checkmark.shield",
                action: .validate,
                prominent: primary == .validate
            ) {
                store.runValidate()
            }
            if canStart {
                gateActionButton(
                    title: l10n.t("Start", "激活"),
                    icon: "play.fill",
                    action: .start,
                    prominent: primary == .start
                ) {
                    store.runStartTask()
                }
            }
            if task?.archived != true && task?.phase != .plan {
                gateActionButton(
                    title: l10n.t("Archive", "归档"),
                    icon: "archivebox",
                    action: .archive,
                    prominent: primary == .archive
                ) {
                    store.runArchiveTask()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92))
    }

    @ViewBuilder
    private func gateActionButton(
        title: String,
        icon: String,
        action: ActionKind,
        prominent: Bool = false,
        perform: @escaping () -> Void
    ) -> some View {
        let isRunningThis = store.runningAction == action
        let isDisabled = store.isAnyMutationRunning || store.selectedTask == nil

        let label = HStack(spacing: 5) {
            if isRunningThis {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
            }
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
        }

        if prominent {
            Button(action: perform) { label }
                .buttonStyle(PrimaryGateButtonStyle())
                .disabled(isDisabled)
        } else {
            Button(action: perform) { label }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDisabled)
        }
    }

    private func actionLabel(_ action: ActionKind, l10n: L10n) -> String {
        switch action {
        case .validate: return l10n.t("Validate", "校验")
        case .start: return l10n.t("Start", "激活")
        case .archive: return l10n.t("Archive", "归档")
        case .specCheck: return l10n.t("Spec Check", "Spec 体检")
        case .workflowCheck: return l10n.t("Workflow Check", "工作流校验")
        case .trellisUpdateDryRun: return l10n.t("Update Preview", "升级预览")
        case .trellisUpdateSafe: return l10n.t("Safe Update", "安全升级")
        case .trellisUpdateCreateNew: return l10n.t("Update + .new", "升级并生成 .new")
        case .interruptWorker: return l10n.t("Interrupt", "中断")
        case .killWorker: return l10n.t("Kill", "终止")
        case .sendChannelMessage: return l10n.t("Send", "发送")
        case .postChannelThread: return l10n.t("Post", "发布")
        case .custom: return l10n.t("Command", "命令")
        }
    }

    private func priorityColor(_ priority: String) -> Color {
        switch priority.uppercased() {
        case "P0": return .red
        case "P1": return .orange
        case "P2": return .blue
        default: return .secondary
        }
    }
}
