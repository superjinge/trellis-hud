import SwiftUI
import TrellisCore

struct FlowTabView: View {
    let store: HUDStore

    @State private var expandedChecklistGroups: Set<String> = ["implement.md", "prd.md"]
    @State private var showActionOutput = false
    @State private var inspectedPhaseId: String?
    @State private var showAllWorkflowSteps = false

    var body: some View {
        let l10n = store.l10n

        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let task = store.selectedTask {
                        pipelineCard(task: task, l10n: l10n)
                        checklistOrArtifactCard(task: task, l10n: l10n)
                    } else {
                        noTaskCard(l10n: l10n)
                    }

                    gitAndSpecCard(l10n: l10n)
                    activityTraceCard(l10n: l10n)
                }
                .padding(14)
            }

            if let running = store.runningAction {
                runningActionDrawer(running, l10n: l10n)
            } else if let result = store.lastActionResult, showActionOutput {
                actionOutputDrawer(result, l10n: l10n)
            }

            Divider().opacity(0.55)
            humanGateActionBar(l10n: l10n)
        }
        .onChange(of: store.lastActionResult) { _, newValue in
            if newValue != nil {
                showActionOutput = true
            }
        }
        .onChange(of: store.selectedTask?.id) { _, _ in
            inspectedPhaseId = nil
        }
    }

    // MARK: - No Task Empty State

    private func noTaskCard(l10n: L10n) -> some View {
        WorkbenchCard {
            EmptyStatePlaceholder(
                systemImage: "tray",
                title: store.selectedProject == nil
                    ? l10n.t("No Watched Project", "暂无监听项目")
                    : l10n.t("No Active Trellis Task", "暂无进行中的 Trellis 任务"),
                subtitle: store.selectedProject == nil
                    ? l10n.t(
                        "Open Settings to add a folder containing .trellis projects.",
                        "请打开设置添加包含 .trellis 项目的文件夹。"
                    )
                    : l10n.t(
                        "Start a task in \(store.selectedProject?.name ?? "your repo") with trellis task create, or inspect Git & Specs below.",
                        "在 \(store.selectedProject?.name ?? "当前仓库") 中运行 trellis task create 创建任务，或在下方查看 Git 与规范状态。"
                    )
            )
        }
    }

    // MARK: - Dynamic Workflow Pipeline (Parsed from Active workflow.md / workflows/<id>.md)

    private func pipelineCard(task: TaskSnapshot, l10n: L10n) -> some View {
        let definition = task.workflowDefinition
        let phases = definition.phases.isEmpty ? WorkflowDefinition.canonicalFallback.phases : definition.phases
        let stepStates = WorkflowParser.evaluateStepStates(for: task)
        let activePhaseDef = phases.first(where: { $0.mappedPhase == task.phase }) ?? phases.last
        let inspectedPhaseDef = inspectedPhaseId.flatMap { id in phases.first(where: { $0.id == id }) } ?? activePhaseDef
        let displayStatus = TaskHierarchy.displayStatus(for: task, allTasks: store.allProjectTasks)
        let isChildDrivenActive = displayStatus == "active" && task.record.status.lowercased() == "planning"
        let parentTask = TaskHierarchy.parentTask(for: task, in: store.allProjectTasks)
        let childTasks = TaskHierarchy.childTasks(for: task, in: store.allProjectTasks)
        let childrenProgress = TaskHierarchy.childrenProgress(for: task, in: store.allProjectTasks)
        let activeChildCount = TaskHierarchy.activeChildCount(for: task, in: store.allProjectTasks)

        return WorkbenchCard(
            title: l10n.t("Workflow Pipeline", "工作流阶段"),
            systemImage: "point.3.connected.trianglepath.dotted"
        ) {
            HStack(spacing: 6) {
                StatusPill(text: task.record.priority, color: priorityColor(task.record.priority))
                StatusPill(
                    text: displayStatus,
                    color: task.isDone ? .green : (isChildDrivenActive ? .teal : .blue)
                )
                .help(isChildDrivenActive
                    ? l10n.t(
                        "Displayed as active because child tasks are active or completed (stored status: planning)",
                        "因存在进行中或已完成的子任务而显示为 active（原始状态：planning）"
                    )
                    : l10n.t("Task status: \(displayStatus)", "任务状态：\(displayStatus)"))
                workflowSourcePill(task: task, l10n: l10n)
                workflowCheckButton(l10n: l10n)
                if let pkg = task.record.package, !pkg.isEmpty {
                    StatusPill(text: pkg, color: .secondary)
                }
            }
        } content: {
            // Top phase stepper (parsed phases + Archive milestone)
            HStack(spacing: 0) {
                ForEach(Array(phases.enumerated()), id: \.element.id) { idx, phaseDef in
                    let isDoneStep = task.archived || phaseDef.mappedPhase.order < task.phase.order
                    let isCurrent = !task.archived && phaseDef.mappedPhase == task.phase
                    let isInspected = !showAllWorkflowSteps && inspectedPhaseDef?.id == phaseDef.id && !isCurrent

                    Button {
                        showAllWorkflowSteps = false
                        if inspectedPhaseId == phaseDef.id {
                            inspectedPhaseId = nil
                        } else {
                            inspectedPhaseId = phaseDef.id
                        }
                    } label: {
                        HStack(spacing: 5) {
                            ZStack {
                                Circle()
                                    .fill(
                                        isDoneStep
                                            ? Color.green.opacity(0.2)
                                            : (isCurrent ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.08))
                                    )
                                    .frame(width: 20, height: 20)
                                if isDoneStep {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(.green)
                                } else {
                                    Text("\(phaseDef.number)")
                                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                                        .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                                }
                            }

                            Text(l10n.phaseDefinitionLabel(phaseDef))
                                .font(.system(size: 11.5, weight: (isCurrent || isInspected) ? .semibold : .medium))
                                .foregroundStyle((isCurrent || isInspected) ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6)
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
                    .help(l10n.t("Click to inspect Phase \(phaseDef.number) steps", "点击查看阶段 \(phaseDef.number) 具体步骤"))

                    Rectangle()
                        .fill(isDoneStep ? Color.green.opacity(0.45) : Color.primary.opacity(0.14))
                        .frame(height: 1)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 2)

                    if idx == phases.count - 1 {
                        archiveMilestoneBadge(
                            stepNumber: (phases.last?.number ?? phases.count) + 1,
                            isArchived: task.archived,
                            l10n: l10n
                        )
                    }
                }
            }

            // Real workflow steps parsed from the active workflow file
            if let currentInspect = inspectedPhaseDef, phases.contains(where: { !$0.steps.isEmpty }) {
                workflowStepsPanel(
                    task: task,
                    phases: phases,
                    inspectedPhase: currentInspect,
                    stepStates: stepStates,
                    l10n: l10n
                )
            }

            if let warning = task.phaseWarning, !warning.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(warning)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.9))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            }

            if parentTask != nil || !childTasks.isEmpty {
                taskHierarchyBar(
                    parent: parentTask,
                    children: childTasks,
                    progress: childrenProgress,
                    activeChildCount: activeChildCount,
                    l10n: l10n
                )
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    artifactChip(l10n.t("PRD", "需求 PRD"), ready: task.artifacts.hasPrd)
                    if task.workflowDefinition.requiresContextCuration || task.artifacts.hasDesign {
                        artifactChip(l10n.t("Design", "设计"), ready: task.artifacts.hasDesign)
                    }
                    if task.workflowDefinition.requiresContextCuration || task.artifacts.hasImplement {
                        artifactChip(l10n.t("Implement", "实施"), ready: task.artifacts.hasImplement)
                    }
                    if task.artifacts.researchCount > 0 {
                        StatusPill(text: l10n.t("Research ×\(task.artifacts.researchCount)", "调研 ×\(task.artifacts.researchCount)"), color: .secondary)
                    }
                    if task.artifacts.implContextCount > 0 {
                        StatusPill(text: l10n.t("Impl Ctx \(task.artifacts.implContextCount)", "实施上下文 \(task.artifacts.implContextCount)"), color: .secondary)
                    }
                    if task.artifacts.checkContextCount > 0 {
                        StatusPill(text: l10n.t("Check Ctx \(task.artifacts.checkContextCount)", "校验上下文 \(task.artifacts.checkContextCount)"), color: .secondary)
                    }
                    if let wtPath = task.resolvedWorktreePath {
                        let wtName = URL(fileURLWithPath: wtPath).lastPathComponent
                        if task.worktreeExists == false {
                            StatusPill(
                                text: l10n.t("WT missing · \(wtName)", "工作树缺失 · \(wtName)"),
                                color: .orange,
                                systemImage: "exclamationmark.triangle"
                            )
                            .help(l10n.t(
                                "Task worktree not found on disk: \(HUDVisuals.abbreviateHome(wtPath))",
                                "任务登记的工作树目录不存在：\(HUDVisuals.abbreviateHome(wtPath))"
                            ))
                        } else {
                            Button {
                                store.revealInFinder(path: wtPath)
                            } label: {
                                StatusPill(
                                    text: l10n.t("WT · \(wtName)", "工作树 · \(wtName)"),
                                    color: .purple,
                                    systemImage: "folder.badge.gearshape"
                                )
                            }
                            .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                            .help(l10n.t(
                                "Task worktree: \(HUDVisuals.abbreviateHome(wtPath)) (Click to reveal in Finder)",
                                "任务工作树：\(HUDVisuals.abbreviateHome(wtPath))（点击在访达中显示）"
                            ))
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
                                text: l10n.t("\(task.committedOnBranchCount) commits · dirty", "已提交 \(task.committedOnBranchCount) · 有改动"),
                                color: .orange,
                                systemImage: "arrow.triangle.branch"
                            )
                        case .none:
                            StatusPill(
                                text: l10n.t("\(task.committedOnBranchCount) on branch", "分支已有 \(task.committedOnBranchCount) 提交"),
                                color: .secondary,
                                systemImage: "arrow.triangle.branch"
                            )
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func workflowCheckButton(l10n: L10n) -> some View {
        let isRunning = store.runningAction == .workflowCheck
        Button {
            store.runWorkflowCheck()
        } label: {
            HStack(spacing: 3) {
                if isRunning {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .foregroundStyle(isRunning ? Color.teal : Color.secondary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background((isRunning ? Color.teal : Color.secondary).opacity(0.15), in: Capsule())
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
        .disabled(store.selectedProject == nil || store.runningAction != nil)
        .help(l10n.t(
            "Run task.py workflow-check to validate W01-W08 workflow contracts",
            "运行 task.py workflow-check 校验 W01-W08 工作流契约"
        ))
    }

    @ViewBuilder
    private func taskHierarchyBar(
        parent: TaskSnapshot?,
        children: [TaskSnapshot],
        progress: TaskChildrenProgress?,
        activeChildCount: Int,
        l10n: L10n
    ) -> some View {
        HStack(spacing: 6) {
            if let parent {
                let parentLabel = parent.record.title.isEmpty ? parent.dir : parent.record.title
                Button {
                    if !parent.archived {
                        store.selectTask(parent.id)
                    } else {
                        store.showToast(l10n.t(
                            "Parent task \"\(parentLabel)\" is archived — view it in History",
                            "父任务「\(parentLabel)」已归档，可在「历史」标签页查看"
                        ))
                        store.selectedTab = .history
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("↑ \(parentLabel)")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 160, alignment: .leading)
                        if parent.archived {
                            Text(l10n.t("archived", "已归档"))
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .foregroundStyle(parent.archived ? Color.secondary : Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background((parent.archived ? Color.secondary : Color.accentColor).opacity(0.12), in: Capsule())
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                .help(parent.archived
                    ? l10n.t("Archived parent task (click to open History)", "已归档父任务（点击前往历史标签页）")
                    : l10n.t("Switch to parent task: \(parentLabel)", "切换到父任务：\(parentLabel)"))
            }

            if let progress {
                StatusPill(
                    text: "\(progress.completed)/\(progress.total)",
                    color: progress.completed == progress.total ? .green : .blue,
                    systemImage: "list.bullet.indent"
                )
            }

            if activeChildCount > 1 {
                StatusPill(
                    text: "\(activeChildCount) \(l10n.t("parallel", "并行"))",
                    color: .teal,
                    systemImage: "arrow.triangle.branch"
                )
            }

            if !children.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(children) { child in
                            let childLabel = child.record.title.isEmpty ? child.dir : child.record.title
                            let dotColor = childStatusDotColor(child)
                            Button {
                                if !child.archived {
                                    store.selectTask(child.id)
                                } else {
                                    store.showToast(l10n.t(
                                        "Child task \"\(childLabel)\" is archived — view it in History",
                                        "子任务「\(childLabel)」已归档，可在「历史」标签页查看"
                                    ))
                                    store.selectedTab = .history
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 5.5, height: 5.5)
                                    if !child.activeSessionIds.isEmpty {
                                        Image(systemName: "bolt.fill")
                                            .font(.system(size: 8.5))
                                            .foregroundStyle(.blue)
                                    }
                                    Text(childLabel)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(child.archived ? .secondary : .primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: 140, alignment: .leading)
                                    if child.archived {
                                        Image(systemName: "archivebox")
                                            .font(.system(size: 8.5))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                            }
                            .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                            .help(child.archived
                                ? l10n.t("\(childLabel) (archived — click to open History)", "\(childLabel)（已归档 — 点击前往历史）")
                                : l10n.t("Switch to child task: \(childLabel) (\(child.record.status))", "切换到子任务：\(childLabel)（\(child.record.status)）"))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func childStatusDotColor(_ child: TaskSnapshot) -> Color {
        if child.isDone { return .green }
        let lower = child.record.status.lowercased()
        if lower == "in_progress" || lower == "review" { return .blue }
        return .secondary
    }

    @ViewBuilder
    private func workflowSourcePill(task: TaskSnapshot, l10n: L10n) -> some View {
        let label = task.workflowDefinition.id ?? l10n.t("default", "默认流程")
        let pill = StatusPill(
            text: label,
            color: task.workflowDefinition.id != nil ? .purple : .secondary,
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
            .help(l10n.t("Open \(task.workflowDefinition.sourcePath)", "打开 \(task.workflowDefinition.sourcePath)"))
        } else {
            pill
                .help(l10n.t("Built-in Trellis workflow fallback", "内置默认 Trellis 工作流"))
        }
    }

    private func archiveMilestoneBadge(stepNumber: Int, isArchived: Bool, l10n: L10n) -> some View {
        HStack(spacing: 5) {
            ZStack {
                Circle()
                    .fill(isArchived ? Color.green.opacity(0.2) : Color.primary.opacity(0.08))
                    .frame(width: 20, height: 20)
                if isArchived {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Text("\(stepNumber)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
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

    private func workflowStepsPanel(
        task: TaskSnapshot,
        phases: [WorkflowPhaseDefinition],
        inspectedPhase: WorkflowPhaseDefinition,
        stepStates: [String: WorkflowStepState],
        l10n: L10n
    ) -> some View {
        let displayedPhases = showAllWorkflowSteps ? phases : [inspectedPhase]
        let isInspectingNonCurrent = !showAllWorkflowSteps && !task.archived && inspectedPhase.mappedPhase != task.phase

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(
                    showAllWorkflowSteps
                        ? l10n.t("All Workflow Steps", "完整工作流步骤")
                        : l10n.t(
                            "Phase \(inspectedPhase.number) · \(l10n.phaseDefinitionLabel(inspectedPhase))",
                            "阶段 \(inspectedPhase.number) · \(l10n.phaseDefinitionLabel(inspectedPhase))"
                        )
                )
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

                if isInspectingNonCurrent {
                    Button {
                        inspectedPhaseId = nil
                    } label: {
                        Text(l10n.t("Back to current", "回到当前阶段"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                    }
                    .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
                }

                Spacer(minLength: 4)

                Button {
                    showAllWorkflowSteps.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text(showAllWorkflowSteps ? l10n.t("Current only", "仅看当前") : l10n.t("All steps", "全部步骤"))
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: showAllWorkflowSteps ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(displayedPhases) { phaseDef in
                    if showAllWorkflowSteps {
                        Text("Phase \(phaseDef.number) · \(l10n.phaseDefinitionLabel(phaseDef))")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(phaseDef.mappedPhase == task.phase && !task.archived ? Color.accentColor : Color.secondary)
                            .padding(.top, phaseDef.id == displayedPhases.first?.id ? 0 : 4)
                    }

                    ForEach(phaseDef.steps) { step in
                        let state = stepStates[step.id] ?? .pending
                        workflowStepRow(step: step, state: state, l10n: l10n)
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func workflowStepRow(step: WorkflowStepDefinition, state: WorkflowStepState, l10n: L10n) -> some View {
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
            iconColor = .secondary
        case .optional:
            iconName = "circle.dashed"
            iconColor = .secondary.opacity(0.65)
        }

        let tooltipText = step.detail.map { "\(step.id) \(step.title) — \($0)" } ?? "\(step.id) \(step.title)"

        return HStack(alignment: .center, spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 10.5))
                .foregroundStyle(iconColor)
                .frame(width: 13)

            Text(step.id)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(state == .active ? Color.accentColor : Color.secondary)
                .frame(minWidth: 26, alignment: .leading)

            Text(step.title)
                .font(.system(size: 11, weight: state == .active ? .semibold : .regular))
                .foregroundStyle(
                    state == .optional
                        ? Color.secondary
                        : (state == .done ? Color.primary.opacity(0.75) : Color.primary)
                )
                .lineLimit(1)

            if let detail = step.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            if let reqText = l10n.stepRequirementLabel(step.requirement) {
                Text(reqText)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(
                        step.requirement == .required && state != .done
                            ? Color.accentColor.opacity(0.9)
                            : Color.secondary.opacity(0.8)
                    )
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        (step.requirement == .required && state != .done ? Color.accentColor : Color.primary)
                            .opacity(0.08),
                        in: Capsule()
                    )
            }
        }
        .padding(.vertical, 1)
        .help(tooltipText)
    }

    private func artifactChip(_ name: String, ready: Bool) -> some View {
        StatusPill(
            text: name,
            color: ready ? .green : .secondary,
            systemImage: ready ? "checkmark.circle.fill" : "circle.dashed"
        )
    }

    // MARK: - Real Markdown Checklist Progress (or Honest Artifact Readiness)

    private func checklistOrArtifactCard(task: TaskSnapshot, l10n: L10n) -> some View {
        let total = task.totalChecklistCount
        let done = task.completedChecklistCount

        return WorkbenchCard(
            title: total > 0
                ? l10n.t("Checklist Progress", "清单完成进度")
                : l10n.t("Task Artifacts & Subtasks", "任务文档与子任务"),
            systemImage: total > 0 ? "checklist" : "doc.text"
        ) {
            if total > 0 {
                Text(l10n.t("\(done) / \(total) completed", "已完成 \(done) / \(total)"))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(done == total ? Color.green : Color.primary)
            } else {
                Text(l10n.t("No markdown checkboxes yet", "暂无 Markdown 复选框"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        } content: {
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                    .tint(done == total ? .green : .accentColor)

                let grouped = Dictionary(grouping: task.checklist, by: \.sourceFile)
                let sortedKeys = grouped.keys.sorted()

                VStack(alignment: .leading, spacing: 6) {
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
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(items) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                                        Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(item.isCompleted ? Color.green : Color.secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            InlineMarkdownText(item.text)
                                                .font(.system(size: 11.5))
                                                .strikethrough(item.isCompleted, color: .secondary.opacity(0.6))
                                                .foregroundStyle(item.isCompleted ? .secondary : .primary)
                                            if let sec = item.section, !sec.isEmpty {
                                                Text("\(sec) · L\(item.lineNumber)")
                                                    .font(.system(size: 9.5, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 1)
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
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if !task.artifacts.documentPaths.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(task.artifacts.documentPaths.prefix(5), id: \.self) { docPath in
                                Button {
                                    store.loadDocument(docPath)
                                    store.docsSubMode = .taskDocs
                                    store.selectedTab = .docsSpecs
                                } label: {
                                    StatusPill(text: docPath, color: .accentColor, systemImage: "doc.plaintext")
                                }
                                .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                            }
                            if task.artifacts.documentPaths.count > 5 {
                                Text("+\(task.artifacts.documentPaths.count - 5)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(l10n.t(
                            "Add `- [ ]` acceptance criteria in prd.md or implement.md to track checklist progress here.",
                            "在 prd.md 或 implement.md 中添加 `- [ ]` 验收项即可在此追踪真实进度。"
                        ))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    }

                    if !task.record.subtasks.isEmpty {
                        Divider().opacity(0.45)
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
    }

    // MARK: - Git Changes & Specs Card (Precomputed O(1) Lookup)

    private func gitAndSpecCard(l10n: L10n) -> some View {
        let git = store.gitStatus
        let specsByModifiedFile: [String: [SpecDocument]] = {
            var map: [String: [SpecDocument]] = [:]
            for spec in store.specs {
                for path in spec.matchedModifiedFiles {
                    map[path, default: []].append(spec)
                }
            }
            return map
        }()

        return WorkbenchCard(
            title: l10n.t("Git Changes & Specs", "Git 改动与关联规范"),
            systemImage: "arrow.triangle.branch"
        ) {
            HStack(spacing: 6) {
                if let git {
                    if let branch = git.branch {
                        StatusPill(
                            text: git.isDetachedHead ? "HEAD \(branch)" : branch,
                            color: .primary,
                            systemImage: "arrow.triangle.branch"
                        )
                    }
                    let isExternalCheckout = store.selectedProject.map {
                        git.projectPath != $0.path
                    } ?? false
                    if git.isWorktree || isExternalCheckout {
                        let wtPath = git.worktreePath ?? git.projectPath
                        let wtName = URL(fileURLWithPath: wtPath).lastPathComponent
                        Button {
                            store.revealInFinder(path: wtPath)
                        } label: {
                            StatusPill(
                                text: l10n.t("WT · \(wtName)", "工作树 · \(wtName)"),
                                color: .purple,
                                systemImage: "folder"
                            )
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                        .help(l10n.t(
                            "Inspecting worktree: \(HUDVisuals.abbreviateHome(wtPath)) (Click to reveal in Finder)",
                            "正在查看工作树：\(HUDVisuals.abbreviateHome(wtPath))（点击在访达中显示）"
                        ))
                    }
                    if git.ahead > 0 || git.behind > 0 {
                        StatusPill(text: "↑\(git.ahead) ↓\(git.behind)", color: .secondary)
                    }
                    StatusPill(
                        text: git.isClean
                            ? l10n.t("Clean", "干净")
                            : l10n.t("\(git.changes.count) dirty", "\(git.changes.count) 处改动"),
                        color: git.isClean ? .green : .orange
                    )
                } else {
                    Text(l10n.t("No git status", "无 Git 状态"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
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
                    .foregroundStyle(.primary.opacity(0.88))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            if let git {
                if git.changes.isEmpty {
                    Text(l10n.t("Working tree is clean. All changes committed.", "工作区干净，所有改动均已提交。"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(git.changes.prefix(12)) { change in
                            let matchedSpecs = specsByModifiedFile[change.path] ?? []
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
                                }
                            }
                        }
                        if git.changes.count > 12 {
                            Text(l10n.t(
                                "…and \(git.changes.count - 12) more modified files",
                                "…以及其余 \(git.changes.count - 12) 个改动文件"
                            ))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        }
                    }
                }
            } else {
                Text(l10n.t(
                    "Select a Git repository to inspect branch changes and related specs.",
                    "选择 Git 仓库以查看分支改动与关联规范。"
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Chronological Tool / Activity Trace

    private func activityTraceCard(l10n: L10n) -> some View {
        let entries = Array(store.currentTaskActivities.prefix(12))

        return WorkbenchCard(
            title: l10n.t("Recent Activity Trace", "最近工具与活动轨迹"),
            systemImage: "list.bullet.rectangle"
        ) {
            Text(l10n.t("\(store.currentTaskActivities.count) events", "\(store.currentTaskActivities.count) 条事件"))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
        } content: {
            if entries.isEmpty {
                Text(l10n.t(
                    "No live tool events yet. Hook events from Claude Code, Codex, Cursor, Pi, OpenCode, or DSH appear here in real time.",
                    "暂无实时工具事件。来自 Claude Code、Codex、Cursor、Pi、OpenCode 或 DSH 的 Hook 事件将实时显示在此。"
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(entries) { entry in
                        HStack(alignment: .center, spacing: 7) {
                            Circle()
                                .fill(HUDVisuals.color(for: entry.outcome))
                                .frame(width: 6.5, height: 6.5)

                            Text(HUDVisuals.shortTime(entry.timestamp))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)

                            Image(systemName: HUDVisuals.icon(for: entry.agent))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .frame(width: 14)

                            if let tool = entry.toolName, !tool.isEmpty {
                                Text(tool)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                            }

                            Text(entry.targetPath.map { "\($0) — \(entry.summary)" } ?? entry.summary)
                                .font(.system(size: 11))
                                .foregroundStyle(.primary.opacity(0.9))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Action Output Drawer & Human-Gate Action Bar

    private func runningActionDrawer(_ action: ActionKind, l10n: L10n) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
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
                Spacer()
                Button {
                    showActionOutput = false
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

    private func humanGateActionBar(l10n: L10n) -> some View {
        HStack(spacing: 8) {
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
                    showActionOutput.toggle()
                } label: {
                    Image(systemName: showActionOutput ? "chevron.down.square" : "doc.text.magnifyingglass")
                        .font(.system(size: 11.5))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 5))
                .help(l10n.t("Toggle last command output", "展开/收起上次命令输出"))
            }

            gateActionButton(title: l10n.t("Validate", "校验"), icon: "checkmark.shield", action: .validate) {
                store.runValidate()
            }
            gateActionButton(title: l10n.t("Start", "激活"), icon: "play.fill", action: .start) {
                store.runStartTask()
            }
            gateActionButton(title: l10n.t("Archive", "归档"), icon: "archivebox", action: .archive, prominent: true) {
                store.runArchiveTask()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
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
        let isDisabled = store.runningAction != nil || store.selectedTask == nil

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
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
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
