import AppKit
import SwiftUI
import TrellisCore

// MARK: - Safe Workspace Trellis Upgrade Popover

struct ProjectUpgradePopoverView: View {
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
                if let cliVer = store.installedCLIVersion,
                   store.upgradePopoverMode == .batch || !store.selectedProjectNeedsUpdate {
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
                singleProjectContent(showProjectName: !showModeSwitcher, l10n: l10n)
            case .batch:
                batchProjectsContent(l10n: l10n)
            }
        }
        .padding(14)
        .frame(width: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: showModeSwitcher) { _, shown in
            if !shown && store.upgradePopoverMode == .batch {
                store.upgradePopoverMode = .current
            }
        }
    }

    @ViewBuilder
    private func singleProjectContent(showProjectName: Bool, l10n: L10n) -> some View {
        let projectName = store.selectedProject?.name ?? "-"
        let projectVersion = store.selectedProject?.trellisVersion ?? "unknown"
        let cliVersion = store.installedCLIVersion ?? "unknown"
        let previewConflicts = store.upgradeConflictPaths
        let createdNewPaths = store.upgradeCreatedNewPaths

        HStack(spacing: 6) {
            if showProjectName {
                Text(projectName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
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
            if !createdNewPaths.isEmpty {
                StatusPill(
                    text: l10n.t("\(createdNewPaths.count) .new", "\(createdNewPaths.count) 份 .new"),
                    color: .orange,
                    systemImage: "sparkles"
                )
            } else if !previewConflicts.isEmpty {
                StatusPill(
                    text: l10n.t("\(previewConflicts.count) modified", "\(previewConflicts.count) 处冲突"),
                    color: .orange,
                    systemImage: "exclamationmark.circle"
                )
            }
        }

        HStack(spacing: 6) {
            Button {
                store.runUpdateDryRun()
            } label: {
                Label(l10n.t("Preview Diff", "预览差异"), systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isAnyMutationRunning)
            .help(l10n.t(
                "Inspect unified diffs without modifying files on disk",
                "只读查看所有冲突文件的 unified diff，不修改磁盘文件"
            ))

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
            .disabled(store.isAnyMutationRunning || !store.selectedProjectNeedsUpdate)
            .help(l10n.t(
                "Update unmodified templates, write .new copies beside modified files, and copy an AI merge prompt",
                "更新未修改模板，在本地修改文件旁写入 .new 副本并自动复制 AI 合并提示词"
            ))

            Button {
                store.runSafeProjectUpdate()
            } label: {
                Label(l10n.t("Skip Modified", "跳过冲突升级"), systemImage: "arrow.down.circle")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isAnyMutationRunning || !store.selectedProjectNeedsUpdate)
            .help(l10n.t(
                "Update unmodified templates only and skip locally modified files",
                "仅更新未修改的模板文件，跳过所有本地冲突文件"
            ))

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
            upgradeResultBox(result: result, createdNewPaths: createdNewPaths, l10n: l10n)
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
            .disabled(store.isAnyMutationRunning || selectedCount == 0)
            .help(l10n.t(
                "Run `trellis update --create-new --migrate` on checked workspaces and copy a combined AI merge prompt",
                "按序对勾选工作区执行 `trellis update --create-new --migrate`，生成 .new 副本并自动复制跨项目 AI 合并提示词"
            ))

            Button {
                store.runBatchUpgrade(createNew: false)
            } label: {
                Label(l10n.t("Skip Modified", "全部跳过冲突"), systemImage: "arrow.down.circle")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isAnyMutationRunning || selectedCount == 0)
            .help(l10n.t(
                "Update unmodified templates only across checked workspaces and skip conflicts",
                "仅更新勾选工作区中未修改的模板文件，跳过所有冲突"
            ))

            Spacer()

            if !store.batchUpdateItems.isEmpty && !store.isRunningBatchUpgrade {
                Button {
                    store.resetBatchUpgrade()
                } label: {
                    Label(
                        l10n.t("Reset", "重新选择"),
                        systemImage: "arrow.counterclockwise"
                    )
                    .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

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
                createdNewPaths: item.conflictPaths,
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
                    .help(batchStateLabel(item.state, l10n: l10n))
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
                case .pending, .running, .succeededClean:
                    EmptyView()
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

    private func batchStateLabel(_ state: BatchProjectUpdateState, l10n: L10n) -> String {
        switch state {
        case .pending: return l10n.t("Pending", "等待中")
        case .running: return l10n.t("Updating", "升级中")
        case .succeededClean: return l10n.t("Clean", "无冲突完成")
        case .succeededWithNewFiles: return l10n.t("Updated with .new files", "已升级并生成 .new 副本")
        case .failed: return l10n.t("Failed", "失败")
        }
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
        createdNewPaths: [String],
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
        let canCopyMergePrompt = result.action == .trellisUpdateCreateNew && !createdNewPaths.isEmpty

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
            if canCopyMergePrompt {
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
