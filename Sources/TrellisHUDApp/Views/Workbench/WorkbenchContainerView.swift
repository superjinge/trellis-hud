import SwiftUI
import TrellisCore

public struct WorkbenchContainerView: View {
    let store: HUDStore
    var initialShowLogDrawer: Bool = false
    var initialLogSnapshot: ChannelWorkerLogSnapshot? = nil

    public init(store: HUDStore, initialShowLogDrawer: Bool = false, initialLogSnapshot: ChannelWorkerLogSnapshot? = nil) {
        self.store = store
        self.initialShowLogDrawer = initialShowLogDrawer
        self.initialLogSnapshot = initialLogSnapshot
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        VStack(spacing: 0) {
            WorkbenchTopBarView(store: store)
            Divider().opacity(0.6)
            WorkbenchTabBarView(store: store)
            Divider().opacity(0.55)

            ZStack(alignment: .bottom) {
                WorkbenchTabContentView(store: store, initialShowLogDrawer: initialShowLogDrawer, initialLogSnapshot: initialLogSnapshot)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                WorkbenchToastOverlay(store: store)
            }
        }
        .background {
            ZStack {
                shape.fill(.thickMaterial)
                shape.fill(Color(nsColor: .windowBackgroundColor).opacity(0.88))
            }
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.75)
        )
        .overlay(alignment: .bottomTrailing) {
            ResizeGripAffordance()
        }
        .shadow(color: Color.black.opacity(0.24), radius: 22, x: 0, y: 10)
    }
}

// MARK: - Isolated Top Bar (Prevents Toast / Tab Content Over-Invalidation)

private struct WorkbenchTopBarView: View {
    @Bindable var store: HUDStore

    var body: some View {
        let l10n = store.l10n

        HStack(spacing: 8) {
            projectSelector(l10n: l10n)
            if store.selectedProjectNeedsUpdate || store.hasAnyOutdatedProjects || store.isUpgradePopoverOpen {
                versionDriftButton(l10n: l10n)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            taskSelector(l10n: l10n)

            Spacer(minLength: 8)

            modeToggleButton(l10n: l10n)
            refreshButton(l10n: l10n)
            settingsButton(l10n: l10n)
            collapseButton(l10n: l10n)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func projectSelector(l10n: L10n) -> some View {
        Menu {
            if store.projects.isEmpty {
                Text(l10n.t("No .trellis projects discovered", "未发现 .trellis 项目"))
                Divider()
                Button(l10n.t("Add Watched Folder…", "添加监听目录…")) {
                    store.addRootFolderInteractive()
                }
            } else {
                ForEach(store.projects) { project in
                    let drift = store.versionDrift(for: project)
                    Button {
                        store.selectProject(project.path)
                    } label: {
                        HStack {
                            Text(project.name)
                            if project.activeTaskCount > 0 {
                                Text("(\(project.activeTaskCount))")
                            }
                            if (drift == .outdated || drift == .differentChannel), let ver = project.trellisVersion {
                                Text("↑ \(ver)")
                            }
                            if project.path == store.selectedProject?.path {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button(l10n.t("Add Watched Folder…", "添加监听目录…")) {
                    store.addRootFolderInteractive()
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(HUDVisuals.color(for: store.globalStatus))
                    .frame(width: 7, height: 7)
                Text(store.selectedProject?.name ?? l10n.t("No Project", "未选项目"))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(store.selectedProject.map { HUDVisuals.abbreviateHome($0.path) } ?? l10n.t("Select a Trellis project", "选择 Trellis 项目"))
    }

    private func versionDriftButton(l10n: L10n) -> some View {
        let projectVer = store.selectedProject?.trellisVersion ?? "?"
        let cliVer = store.installedCLIVersion ?? "?"
        let outdatedCount = store.outdatedProjects.count
        let pillLabel: String = {
            if store.selectedProjectNeedsUpdate {
                if outdatedCount > 1 {
                    return l10n.t("Update · \(outdatedCount)", "可升级 · \(outdatedCount)")
                }
                return l10n.t("Update", "可升级")
            }
            if outdatedCount > 0 {
                return l10n.t("\(outdatedCount) outdated", "\(outdatedCount) 项可升")
            }
            return l10n.t("Updated", "已升级")
        }()
        let pillColor: Color = (store.selectedProjectNeedsUpdate || outdatedCount > 0) ? .orange : .green

        return Button {
            store.openUpgradePopover()
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: outdatedCount > 0 ? "arrow.up.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 10))
                Text(pillLabel)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(pillColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(pillColor.opacity(0.16), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(pillColor.opacity(0.35), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(store.selectedProjectNeedsUpdate
            ? l10n.t(
                "Workspace Trellis \(projectVer) → CLI \(cliVer) (\(outdatedCount) outdated total). Click for single or batch update.",
                "当前工作区 Trellis \(projectVer) → 本机 CLI \(cliVer)（共 \(outdatedCount) 个工作区可升级）。点击预览或一键批量升级。"
            )
            : l10n.t(
                "\(outdatedCount) other workspace(s) behind CLI \(cliVer). Click to batch update.",
                "另有 \(outdatedCount) 个工作区落后于本机 CLI \(cliVer)。点击一键批量升级。"
            ))
        .popover(isPresented: $store.isUpgradePopoverOpen, arrowEdge: .bottom) {
            ProjectUpgradePopoverView(store: store)
        }
    }

    private func taskSelector(l10n: L10n) -> some View {
        Menu {
            if store.activeTasks.isEmpty {
                Text(l10n.t("No active tasks", "暂无进行中任务"))
            } else {
                ForEach(store.activeTasks) { task in
                    Button {
                        store.selectTask(task.id)
                    } label: {
                        let baseLabel = task.record.title.isEmpty ? task.dir : task.record.title
                        let hasParent = !(task.record.parent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        let isLiveTask = !task.activeSessionIds.isEmpty || task.id == store.runtimeCurrentTaskId
                        let prefix = (hasParent ? "↳ " : "") + (isLiveTask ? "● " : "")
                        let progressSuffix = TaskHierarchy.childrenProgress(for: task, in: store.allProjectTasks)
                            .map { " [\($0.completed)/\($0.total)]" } ?? ""
                        let activeChildCount = TaskHierarchy.activeChildCount(for: task, in: store.allProjectTasks)
                        let parallelSuffix = activeChildCount > 1
                            ? " · \(activeChildCount) \(l10n.t("parallel", "并行"))"
                            : ""
                        let displayStatus = TaskHierarchy.displayStatus(for: task, allTasks: store.allProjectTasks)
                        let statusSuffix = (displayStatus.lowercased() == "active" && task.phase == .plan)
                            ? " · \(l10n.t("active", "进行中"))"
                            : ""
                        HStack {
                            Text("\(prefix)\(baseLabel)\(progressSuffix) · \(l10n.phaseLabel(task.phase))\(parallelSuffix)\(statusSuffix)")
                            if task.id == store.selectedTask?.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if let task = store.selectedTask {
                    Text(task.record.title.isEmpty ? task.dir : task.record.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 230, alignment: .leading)
                } else {
                    Text(l10n.t("No Active Task", "无进行中任务"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func modeToggleButton(l10n: L10n) -> some View {
        Button {
            store.togglePresentationMode()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: store.presentationMode == .notch ? "rectangle.topthird.inset.filled" : "capsule.portrait.righthalf.filled")
                    .font(.system(size: 11))
                Text(l10n.modeLabel(store.presentationMode))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.primary.opacity(0.85))
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6, baseFill: Color.primary.opacity(0.07)))
        .help(l10n.t("Switch Ambient Mode: Top Bar ↔ Edge Pill (⌘⌥M)", "切换环境模式：顶栏 ↔ 吸边胶囊 (⌘⌥M)"))
    }

    private func refreshButton(l10n: L10n) -> some View {
        Button {
            store.refreshAll(forceVersionProbe: true)
        } label: {
            Group {
                if store.isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .frame(width: 26, height: 26)
            .foregroundStyle(.primary.opacity(0.8))
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6, baseFill: Color.primary.opacity(0.06)))
        .disabled(store.isRefreshing)
        .help(l10n.t("Refresh workspace & channels", "刷新工作区与频道"))
    }

    private func settingsButton(l10n: L10n) -> some View {
        Button {
            store.toggleSettings()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 26, height: 26)
                .foregroundStyle(store.isSettingsOpen ? Color.accentColor : Color.primary.opacity(0.8))
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: store.isSettingsOpen,
            cornerRadius: 6,
            baseFill: Color.primary.opacity(0.06),
            selectedFill: Color.accentColor.opacity(0.18)
        ))
        .help(l10n.t("HUD Settings", "HUD 设置"))
        .popover(isPresented: $store.isSettingsOpen, arrowEdge: .top) {
            SettingsPopoverView(store: store)
        }
    }

    private func collapseButton(l10n: L10n) -> some View {
        Button {
            store.collapse()
        } label: {
            Image(systemName: "chevron.up")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 26, height: 26)
                .foregroundStyle(.primary.opacity(0.8))
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6, baseFill: Color.primary.opacity(0.06)))
        .help(l10n.t("Collapse Workbench (Esc)", "收起工作台 (Esc)"))
    }
}

// MARK: - Isolated 4-Tab Bar (Instant Switch, Full Hit Area)

private struct WorkbenchTabBarView: View {
    let store: HUDStore

    var body: some View {
        let l10n = store.l10n

        HStack(spacing: 4) {
            ForEach(WorkbenchTab.allCases) { tab in
                let isSelected = store.selectedTab == tab
                Button {
                    store.selectedTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        StableWeightLabel(
                            text: l10n.tabTitle(tab),
                            fontSize: 11.5,
                            isSelected: isSelected
                        )

                        if tab == .live {
                            if store.attentionCount > 0 {
                                Text("\(store.attentionCount)")
                                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.black.opacity(0.9))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color(red: 1.0, green: 0.72, blue: 0.22), in: Capsule(style: .circular))
                            } else if store.activeChannelWorkerCount > 0 {
                                HStack(spacing: 2) {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 7.5, weight: .bold))
                                    Text("\(store.activeChannelWorkerCount)")
                                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Color(red: 0.06, green: 0.46, blue: 0.43), in: Capsule(style: .circular))
                            }
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(
                    isSelected: isSelected,
                    cornerRadius: 7,
                    selectedFill: Color.primary.opacity(0.13)
                ))
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

// MARK: - Active Tab Content

private struct WorkbenchTabContentView: View {
    let store: HUDStore
    var initialShowLogDrawer: Bool = false
    var initialLogSnapshot: ChannelWorkerLogSnapshot? = nil

    var body: some View {
        switch store.selectedTab {
        case .flow:
            FlowTabView(store: store)
        case .live:
            LiveChannelTabView(store: store, initialShowLogDrawer: initialShowLogDrawer, initialLogSnapshot: initialLogSnapshot)
        case .docsSpecs:
            DocsSpecTabView(store: store)
        case .history:
            HistoryTabView(store: store)
        }
    }
}

// MARK: - Isolated Toast Overlay

private struct WorkbenchToastOverlay: View {
    let store: HUDStore

    var body: some View {
        Group {
            if let toast = store.statusToast {
                HStack(spacing: 8) {
                    Image(systemName: toast.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(toast.isError ? Color.red : Color.green)
                    Text(toast.message)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        store.dismissToast()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Color(nsColor: .windowBackgroundColor).opacity(0.96),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder((toast.isError ? Color.red : Color(nsColor: .separatorColor)).opacity(0.55), lineWidth: 0.75)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 4)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.statusToast)
    }
}
