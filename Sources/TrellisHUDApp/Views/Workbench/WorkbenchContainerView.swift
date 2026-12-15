import SwiftUI
import TrellisCore

public struct WorkbenchContainerView: View {
    let store: HUDStore

    public init(store: HUDStore) {
        self.store = store
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        VStack(spacing: 0) {
            WorkbenchTopBarView(store: store)
            Divider().opacity(0.6)
            WorkbenchTabBarView(store: store)
            Divider().opacity(0.55)

            ZStack(alignment: .bottom) {
                WorkbenchTabContentView(store: store)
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
        .onExitCommand {
            store.collapse()
        }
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
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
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
                        let label = task.record.title.isEmpty ? task.dir : task.record.title
                        HStack {
                            Text("\(label) · \(l10n.phaseLabel(task.phase))")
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
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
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
        .help(l10n.t("Switch Notch ↔ Edge Pill (⌘⌥M)", "切换刘海 ↔ 吸边胶囊 (⌘⌥M)"))
    }

    private func refreshButton(l10n: L10n) -> some View {
        Button {
            store.refreshAll()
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
        .keyboardShortcut(.escape, modifiers: [])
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
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                        Text(l10n.tabTitle(tab))
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))

                        if tab == .live && store.attentionCount > 0 {
                            Text("\(store.attentionCount)")
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange, in: Capsule())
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

    var body: some View {
        switch store.selectedTab {
        case .flow:
            FlowTabView(store: store)
        case .live:
            LiveChannelTabView(store: store)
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

// MARK: - Safe Workspace Trellis Upgrade Popover

private struct ProjectUpgradePopoverView: View {
    @Bindable var store: HUDStore

    var body: some View {
        let l10n = store.l10n
        let outdatedCount = store.outdatedProjects.count
        let showModeSwitcher = outdatedCount > 1 || !store.selectedProjectNeedsUpdate || !store.batchUpdateItems.isEmpty

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(
                    l10n.t("Workspace Trellis Update", "工作区 Trellis 升级"),
                    systemImage: "arrow.up.circle.fill"
                )
                .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if let cliVer = store.installedCLIVersion {
                    StatusPill(text: "CLI \(cliVer)", color: .green)
                }
                Button {
                    store.isUpgradePopoverOpen = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if showModeSwitcher {
                Picker("", selection: $store.upgradePopoverMode) {
                    Text(l10n.t(
                        "Current (\(store.selectedProject?.name ?? "-"))",
                        "当前项目 (\(store.selectedProject?.name ?? "-"))"
                    ))
                    .tag(UpgradePopoverMode.current)
                    Text(l10n.t(
                        "Batch All (\(max(outdatedCount, store.batchUpdateItems.count)))",
                        "一键批量升级 (\(max(outdatedCount, store.batchUpdateItems.count)))"
                    ))
                    .tag(UpgradePopoverMode.batch)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            switch store.upgradePopoverMode {
            case .current:
                singleProjectContent(l10n: l10n)
            case .batch:
                batchProjectsContent(l10n: l10n)
            }
        }
        .padding(14)
        .frame(width: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func singleProjectContent(l10n: L10n) -> some View {
        let projectName = store.selectedProject?.name ?? "-"
        let projectVersion = store.selectedProject?.trellisVersion ?? "unknown"
        let cliVersion = store.installedCLIVersion ?? "unknown"
        let conflicts = store.upgradeConflictPaths

        HStack(spacing: 6) {
            Text(projectName)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            StatusPill(
                text: projectVersion,
                color: store.selectedProjectNeedsUpdate ? .orange : .green
            )
            if store.selectedProjectNeedsUpdate {
                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                StatusPill(text: cliVersion, color: .green)
            } else {
                StatusPill(text: l10n.t("Up to date", "已是最新"), color: .green)
            }
            if !conflicts.isEmpty {
                StatusPill(
                    text: l10n.t("\(conflicts.count) modified", "\(conflicts.count) 处冲突"),
                    color: .orange,
                    systemImage: "exclamationmark.circle"
                )
            }
        }

        Text(l10n.t(
            "Preview Diff inspects unified diffs without touching disk. Update + .new updates unmodified templates, writes `.new` copies beside your modified files, and copies an AI merge prompt.",
            "「预览差异」只读展示所有冲突文件的 unified diff；「升级并生成 .new」在保留本地修改的同时写入 `.new` 副本并自动复制 AI 合并提示词；「跳过冲突升级」仅更新未改文件。"
        ))
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        HStack(spacing: 6) {
            Button {
                store.runUpdateDryRun()
            } label: {
                Label(l10n.t("Preview Diff", "预览差异"), systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isRunningUpgradeAction || store.isRunningBatchUpgrade)

            Button {
                store.runCreateNewAndCopyMergePrompt()
            } label: {
                if store.isRunningUpgradeAction {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 90)
                } else {
                    Label(l10n.t("Update + .new", "升级并生成 .new"), systemImage: "sparkles")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(store.isRunningUpgradeAction || store.isRunningBatchUpgrade || !store.selectedProjectNeedsUpdate)

            Button {
                store.runSafeProjectUpdate()
            } label: {
                Label(l10n.t("Skip Modified", "跳过冲突升级"), systemImage: "arrow.down.circle")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isRunningUpgradeAction || store.isRunningBatchUpgrade || !store.selectedProjectNeedsUpdate)

            Spacer()

            Button {
                store.copyInteractiveUpdateCommand()
            } label: {
                Image(systemName: "terminal")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(l10n.t(
                "Copy interactive terminal command (`trellis update --migrate`, supports [d] Show diff)",
                "复制终端交互升级命令（`trellis update --migrate`，支持按 [d] 查看 diff）"
            ))
        }

        if let result = store.upgradeActionResult {
            Divider().opacity(0.5)
            upgradeResultBox(result: result, conflicts: conflicts, l10n: l10n)
        }
    }

    @ViewBuilder
    private func batchProjectsContent(l10n: L10n) -> some View {
        let outdated = store.outdatedProjects
        let selectedCount = store.selectedBatchProjects.count
        let conflictItems = store.batchConflictItems
        let displayRows: [(projectPath: String, name: String, version: String?, item: BatchProjectUpdateItem?)] = {
            if !store.batchUpdateItems.isEmpty && (store.isRunningBatchUpgrade || outdated.isEmpty) {
                return store.batchUpdateItems.map { ($0.projectPath, $0.projectName, $0.fromVersion, $0) }
            }
            let byPath = Dictionary(uniqueKeysWithValues: store.batchUpdateItems.map { ($0.projectPath, $0) })
            var rows = outdated.map { ($0.path, $0.name, $0.trellisVersion, byPath[$0.path]) }
            let seen = Set(rows.map(\.0))
            for item in store.batchUpdateItems where !seen.contains(item.projectPath) {
                rows.append((item.projectPath, item.projectName, item.fromVersion, item))
            }
            return rows
        }()

        Text(l10n.t(
            "One-click batch upgrade runs `trellis update --create-new --migrate` across all checked workspaces: untouched templates auto-update, modified files get `.new` copies, and a combined AI merge prompt (with absolute paths) is copied automatically.",
            "点击「一键全部升级」将按序对所有勾选工作区执行 `trellis update --create-new --migrate`：无冲突项目直接升级完成，有本地修改的文件生成 `.new` 副本，并自动复制带绝对路径的跨项目 AI 合并提示词交给 AI 统一决策。"
        ))
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        HStack(spacing: 6) {
            Button {
                store.runBatchUpgrade(createNew: true)
            } label: {
                if store.isRunningBatchUpgrade {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(l10n.t("Upgrading…", "批量升级中…"))
                            .font(.system(size: 11, weight: .medium))
                    }
                } else {
                    Label(
                        l10n.t("Update All + .new (\(selectedCount))", "一键全部升级 (\(selectedCount))"),
                        systemImage: "sparkles"
                    )
                    .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(store.isRunningBatchUpgrade || store.isRunningUpgradeAction || selectedCount == 0)

            Button {
                store.runBatchUpgrade(createNew: false)
            } label: {
                Label(l10n.t("Skip Modified", "全部跳过冲突"), systemImage: "arrow.down.circle")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isRunningBatchUpgrade || store.isRunningUpgradeAction || selectedCount == 0)

            Spacer()

            if !conflictItems.isEmpty {
                Button {
                    store.copyBatchMergeNewFilesPrompt()
                } label: {
                    Label(
                        l10n.t("Copy All AI Merge", "复制跨项目 AI 合并"),
                        systemImage: "doc.on.doc"
                    )
                    .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }

        if displayRows.isEmpty {
            Text(l10n.t("All watched workspaces are up to date.", "所有监听工作区均已是最新 Trellis 版本。"))
                .font(.system(size: 11))
                .foregroundStyle(.green)
                .padding(.vertical, 8)
        } else {
            let listHeight = min(210.0, max(76.0, Double(displayRows.count) * 38.0 + 8.0))
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(displayRows, id: \.projectPath) { row in
                        batchProjectRow(row: row, l10n: l10n)
                    }
                }
                .padding(6)
            }
            .frame(height: listHeight)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5)
            )
        }

        if let inspectedPath = store.inspectedBatchProjectPath,
           let item = store.batchUpdateItems.first(where: { $0.projectPath == inspectedPath }),
           let result = item.result {
            Divider().opacity(0.5)
            upgradeResultBox(
                result: result,
                conflicts: item.conflictPaths,
                titleOverride: item.projectName,
                onCopySingleMerge: item.conflictPaths.isEmpty ? nil : {
                    store.copySingleBatchItemMergePrompt(item)
                },
                l10n: l10n
            )
        }
    }

    private func batchProjectRow(
        row: (projectPath: String, name: String, version: String?, item: BatchProjectUpdateItem?),
        l10n: L10n
    ) -> some View {
        let isOutdated = store.outdatedProjects.contains { $0.path == row.projectPath }
        let isChecked = !store.batchExcludedProjectPaths.contains(row.projectPath)
        let isInspected = store.inspectedBatchProjectPath == row.projectPath

        return HStack(spacing: 8) {
            if let item = row.item {
                batchStateIcon(item.state)
                    .frame(width: 16)
            } else if isOutdated {
                Button {
                    store.toggleBatchProjectSelection(row.projectPath)
                } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 12))
                        .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(store.isRunningBatchUpgrade)
                .frame(width: 16)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text(row.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    if let ver = row.version {
                        Text(ver)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(HUDVisuals.abbreviateHome(row.projectPath))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if let item = row.item {
                switch item.state {
                case .pending:
                    StatusPill(text: l10n.t("Pending", "等待中"), color: .secondary)
                case .running:
                    StatusPill(text: l10n.t("Updating", "升级中"), color: .blue)
                case .succeededClean:
                    StatusPill(text: l10n.t("Clean", "无冲突完成"), color: .green)
                case .succeededWithNewFiles:
                    StatusPill(
                        text: l10n.t("\(item.conflictPaths.count) .new", "\(item.conflictPaths.count) 份 .new"),
                        color: .orange
                    )
                    Button {
                        store.copySingleBatchItemMergePrompt(item)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help(l10n.t("Copy AI merge prompt for this project", "复制此项目的 AI 合并提示词"))
                case .failed:
                    StatusPill(text: l10n.t("Failed", "失败"), color: .red)
                }

                if item.result != nil {
                    Button {
                        store.inspectedBatchProjectPath = isInspected ? nil : item.projectPath
                    } label: {
                        Image(systemName: isInspected ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(l10n.t("Toggle log output", "展开 / 收起执行日志"))
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            isInspected ? Color.accentColor.opacity(0.10) : Color(nsColor: .windowBackgroundColor).opacity(0.65),
            in: RoundedRectangle(cornerRadius: 6)
        )
    }

    @ViewBuilder
    private func batchStateIcon(_ state: BatchProjectUpdateState) -> some View {
        switch state {
        case .pending:
            Image(systemName: "clock")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .succeededClean:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.green)
        case .succeededWithNewFiles:
            Image(systemName: "sparkles")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func upgradeResultBox(
        result: ActionResult,
        conflicts: [String],
        titleOverride: String? = nil,
        onCopySingleMerge: (() -> Void)? = nil,
        l10n: L10n
    ) -> some View {
        let combined = [result.stdout, result.stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let text = combined.isEmpty ? result.message : combined
        let lines = text.components(separatedBy: .newlines)
        let boxHeight = min(260.0, max(100.0, Double(lines.count) * 15.0 + 18.0))

        HStack(spacing: 6) {
            let badgeText: String = {
                if let titleOverride {
                    return result.success ? titleOverride : "\(titleOverride) · \(l10n.t("Failed", "失败"))"
                }
                switch result.action {
                case .trellisUpdateDryRun:
                    return l10n.t("Diff Preview", "差异预览")
                case .trellisUpdateCreateNew:
                    return result.success ? l10n.t("Updated (.new)", "已升级并生成 .new") : l10n.t("Failed", "执行失败")
                default:
                    return result.success ? l10n.t("Updated", "升级完成") : l10n.t("Failed", "执行失败")
                }
            }()
            StatusPill(text: badgeText, color: result.success ? .green : .red)
            Text("\(result.durationMs) ms")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            if !conflicts.isEmpty {
                Button {
                    if let onCopySingleMerge {
                        onCopySingleMerge()
                    } else {
                        store.copyMergeNewFilesPrompt()
                    }
                } label: {
                    Label(l10n.t("Copy AI Merge", "复制 AI 合并提示"), systemImage: "doc.on.doc")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }

        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    UpgradeDiffLineRow(line: line)
                }
            }
            .padding(8)
            .textSelection(.enabled)
        }
        .frame(height: boxHeight)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5)
        )
    }
}

private struct UpgradeDiffLineRow: View {
    let line: String

    var body: some View {
        let style = lineStyle(for: line)
        Text(line.isEmpty ? " " : line)
            .font(.system(size: 10.5, weight: style.weight, design: .monospaced))
            .foregroundStyle(style.foreground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.vertical, 0.5)
            .background(style.background, in: RoundedRectangle(cornerRadius: 2))
    }

    private func lineStyle(for raw: String) -> (foreground: Color, background: Color, weight: Font.Weight) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if raw.hasPrefix("--- ") || raw.hasPrefix("+++ ") {
            return (.primary, Color.primary.opacity(0.06), .semibold)
        }
        if raw.hasPrefix("@@ ") {
            return (.blue, Color.blue.opacity(0.08), .medium)
        }
        if raw.hasPrefix("+") {
            return (.green, Color.green.opacity(0.11), .regular)
        }
        if raw.hasPrefix("-") {
            return (.red, Color.red.opacity(0.11), .regular)
        }
        if trimmed.hasPrefix("? ") {
            return (.orange, Color.orange.opacity(0.10), .medium)
        }
        if trimmed.hasPrefix("↑ ") || trimmed.hasPrefix("+ ") || trimmed.hasPrefix("✓ ") {
            return (.green, .clear, .regular)
        }
        return (.primary.opacity(0.86), .clear, .regular)
    }
}
