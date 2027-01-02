import SwiftUI
import TrellisCore

struct HistoryTabView: View {
    let store: HUDStore

    private enum SourceFilter: String, CaseIterable, Identifiable {
        case all
        case archived
        case journals
        case mem
        var id: String { rawValue }

        func title(_ l10n: L10n) -> String {
            switch self {
            case .all: return l10n.t("All", "全部")
            case .archived: return l10n.t("Archived Tasks", "已归档任务")
            case .journals: return l10n.t("Journals", "日志")
            case .mem: return l10n.t("Mem Sessions", "会话记忆")
            }
        }
    }

    private enum HistorySelection: Hashable {
        case archived(String)
        case journal(String)
        case memory(String)
    }

    @State private var sourceFilter: SourceFilter = .all
    @State private var platformFilter: MemoryPlatform? = nil
    @State private var selection: HistorySelection? = nil
    @AppStorage("trellisHud.historySidebarCollapsed") private var isSidebarCollapsed: Bool = false

    var body: some View {
        let l10n = store.l10n

        VStack(spacing: 0) {
            filterHeader(l10n: l10n)
            Divider().opacity(0.55)

            DraggableSplitView(
                storageKey: "trellisHud.historySidebarWidth",
                defaultWidth: 220,
                minWidth: 170,
                maxWidth: 360,
                isSidebarCollapsed: $isSidebarCollapsed
            ) {
                historyListPane(l10n: l10n)
            } detail: {
                historyPreviewPane(l10n: l10n)
            }
        }
        .onAppear {
            store.refreshHistoryIfNeeded()
            if !applyPendingTaskSelection() {
                ensureValidSelection()
            }
        }
        .onChange(of: store.pendingHistoryTaskSelectionId) { _, _ in
            _ = applyPendingTaskSelection()
        }
        .onChange(of: store.historyQuery) { _, _ in ensureValidSelection() }
        .onChange(of: platformFilter) { _, _ in ensureValidSelection() }
        .onChange(of: store.archivedTasks) { _, _ in
            if !applyPendingTaskSelection() {
                ensureValidSelection()
            }
        }
        .onChange(of: store.journals) { _, _ in ensureValidSelection() }
        .onChange(of: store.memorySessions) { _, _ in ensureValidSelection() }
    }

    // MARK: - Search + Source + Platform Filter Bar

    private func filterHeader(l10n: L10n) -> some View {
        let queryBinding = Binding<String>(
            get: { store.historyQuery },
            set: { store.searchHistory($0) }
        )

        return VStack(spacing: 7) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField(
                        l10n.t("Search…", "搜索…"),
                        text: queryBinding
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    if !store.historyQuery.isEmpty {
                        Button {
                            store.searchHistory("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.75)
                )

                if sourceFilter == .all || sourceFilter == .mem {
                    Menu {
                        Button {
                            platformFilter = nil
                        } label: {
                            HStack {
                                Text(l10n.t("All Platforms", "全部平台"))
                                if platformFilter == nil { Image(systemName: "checkmark") }
                            }
                        }
                        Divider()
                        ForEach(MemoryPlatform.allCases.filter { $0 != .unknown }, id: \.self) { platform in
                            Button {
                                platformFilter = platform
                            } label: {
                                HStack {
                                    Text(HUDVisuals.displayName(for: platform, l10n: l10n))
                                    if platformFilter == platform { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                                .font(.system(size: 11))
                            Text(platformFilter.map { HUDVisuals.displayName(for: $0, l10n: l10n) } ?? l10n.t("Platform", "平台"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(platformFilter == nil ? Color.primary.opacity(0.8) : Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                Button {
                    store.refreshHistory()
                } label: {
                    Group {
                        if store.isLoadingHistory {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11))
                        }
                    }
                    .frame(width: 24, height: 24)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6, baseFill: Color.primary.opacity(0.06)))
                .disabled(store.isLoadingHistory)
                .help(l10n.t("Refresh history", "刷新历史记录"))
            }

            HStack(spacing: 5) {
                ForEach(SourceFilter.allCases) { filter in
                    let isSelected = sourceFilter == filter
                    Button {
                        sourceFilter = filter
                        ensureValidSelection()
                    } label: {
                        HStack(spacing: 4) {
                            Text(filter.title(l10n))
                                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            Text("\(countFor(filter))")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(InteractiveSurfaceButtonStyle(
                        isSelected: isSelected,
                        isCapsule: true,
                        selectedFill: Color.primary.opacity(0.13)
                    ))
                }
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Filtered Collections

    private var normalizedQuery: String {
        store.historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredArchived: [TaskSnapshot] {
        let q = normalizedQuery
        guard !q.isEmpty else { return store.archivedTasks }
        return store.archivedTasks.filter { task in
            task.record.title.lowercased().contains(q)
                || task.dir.lowercased().contains(q)
                || task.record.description.lowercased().contains(q)
                || task.excerpt.lowercased().contains(q)
        }
    }

    private var filteredJournals: [WorkspaceJournal] {
        let q = normalizedQuery
        guard !q.isEmpty else { return store.journals }
        return store.journals.filter { j in
            j.developer.lowercased().contains(q)
                || j.fileName.lowercased().contains(q)
                || (j.latestHeading?.lowercased().contains(q) ?? false)
                || j.preview.lowercased().contains(q)
                || j.content.lowercased().contains(q)
        }
    }

    private var filteredMemory: [MemorySessionItem] {
        let q = normalizedQuery
        let tokens = q.split(whereSeparator: \.isWhitespace).map(String.init)
        let matchesBackendQuery = (q == store.completedMemoryQuery)
        return store.memorySessions.filter { item in
            if let pf = platformFilter, item.platform != pf {
                return false
            }
            guard !tokens.isEmpty else { return true }
            if matchesBackendQuery && item.matchCount > 0 { return true }
            let haystack = [
                item.title ?? "",
                item.id,
                item.cwd ?? "",
                item.excerpts.map(\.snippet).joined(separator: "\n"),
            ].joined(separator: "\n").lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }
    }

    private func memoryKey(for session: MemorySessionItem) -> String {
        "\(session.platform.rawValue)::\(session.id)"
    }

    private func countFor(_ filter: SourceFilter) -> Int {
        switch filter {
        case .all:
            return filteredArchived.count + filteredJournals.count + filteredMemory.count
        case .archived:
            return filteredArchived.count
        case .journals:
            return filteredJournals.count
        case .mem:
            return filteredMemory.count
        }
    }

    // MARK: - Left Pane List

    private func historyListPane(l10n: L10n) -> some View {
        let showArchived = sourceFilter == .all || sourceFilter == .archived
        let showJournals = sourceFilter == .all || sourceFilter == .journals
        let showMem = sourceFilter == .all || sourceFilter == .mem

        let hasAny = (showArchived && !filteredArchived.isEmpty)
            || (showJournals && !filteredJournals.isEmpty)
            || (showMem && !filteredMemory.isEmpty)

        return Group {
            if store.isLoadingHistory && !hasAny {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !hasAny {
                EmptyStatePlaceholder(
                    systemImage: "clock.arrow.circlepath",
                    title: l10n.t("No Matching History", "暂无匹配记录")
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if showArchived && !filteredArchived.isEmpty {
                            let grouped = Dictionary(grouping: filteredArchived) { archiveMonth(for: $0, l10n: l10n) }
                            let months = grouped.keys.sorted(by: >)
                            ForEach(months, id: \.self) { month in
                                sectionHeader(
                                    sourceFilter == .archived
                                        ? month
                                        : l10n.t("Archived · \(month)", "归档 · \(month)"),
                                    count: grouped[month]?.count ?? 0
                                )
                                ForEach(grouped[month] ?? []) { task in
                                    archivedRow(task, l10n: l10n)
                                }
                            }
                        }

                        if showJournals && !filteredJournals.isEmpty {
                            if sourceFilter == .all {
                                sectionHeader(l10n.t("Workspace Journals", "开发日志"), count: filteredJournals.count)
                            }
                            ForEach(filteredJournals) { journal in
                                journalRow(journal, l10n: l10n)
                            }
                        }

                        if showMem && !filteredMemory.isEmpty {
                            if sourceFilter == .all {
                                sectionHeader(l10n.t("Trellis Mem Sessions", "Trellis Mem 会话"), count: filteredMemory.count)
                            }
                            ForEach(filteredMemory) { session in
                                memoryRow(session, l10n: l10n)
                            }
                        }
                    }
                    .padding(8)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.42))
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer()
            Text("\(count)")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
    }

    private func archivedRow(_ task: TaskSnapshot, l10n: L10n) -> some View {
        let isSelected = selection == .archived(task.id)
        let shortDate: String = {
            if let completed = task.record.completedAt, completed.count >= 10 {
                return String(completed.dropFirst(5))
            }
            return task.record.completedAt ?? HUDVisuals.relativeTime(task.mtime, l10n: l10n)
        }()
        let docCount = task.artifacts.documentPaths.count
        return Button {
            selection = .archived(task.id)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: "archivebox.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(task.record.title.isEmpty ? task.dir : task.record.title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(URL(fileURLWithPath: task.dir).lastPathComponent)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if docCount > 0 {
                        Text(docCount == 1 ? "1 doc" : "\(docCount) docs")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(shortDate)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: isSelected,
            cornerRadius: 7,
            selectedFill: Color.accentColor.opacity(0.18)
        ))
    }

    private func journalRow(_ journal: WorkspaceJournal, l10n: L10n) -> some View {
        let isSelected = selection == .journal(journal.id)
        return Button {
            selection = .journal(journal.id)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: "book.closed.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.blue)
                    Text("\(journal.developer) / \(journal.fileName)")
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if let heading = journal.latestHeading, !heading.isEmpty {
                    Text(heading)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack {
                    Text("\(journal.lineCount)L")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(HUDVisuals.relativeTime(journal.mtime, l10n: l10n))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: isSelected,
            cornerRadius: 7,
            selectedFill: Color.accentColor.opacity(0.18)
        ))
    }

    private func memoryRow(_ session: MemorySessionItem, l10n: L10n) -> some View {
        let key = memoryKey(for: session)
        let isSelected = selection == .memory(key)
        return Button {
            selection = .memory(key)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    StatusPill(text: HUDVisuals.displayName(for: session.platform, l10n: l10n), color: .purple)
                    Text(session.title?.isEmpty == false ? session.title! : session.id)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if let snippet = session.excerpts.first?.snippet, !snippet.isEmpty {
                    Text(snippet)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack {
                    if let cwd = session.cwd, !cwd.isEmpty {
                        Text(URL(fileURLWithPath: cwd).lastPathComponent)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if session.matchCount > 0 {
                        Text(l10n.t("\(session.matchCount) hits", "\(session.matchCount) 命中"))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text(HUDVisuals.relativeTime(session.updatedAt ?? session.createdAt, l10n: l10n))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: isSelected,
            cornerRadius: 7,
            selectedFill: Color.accentColor.opacity(0.18)
        ))
    }

    // MARK: - Right Preview Pane

    @ViewBuilder
    private func historyPreviewPane(l10n: L10n) -> some View {
        switch selection {
        case .archived(let id):
            if let task = filteredArchived.first(where: { $0.id == id }) {
                ArchivedTaskPreviewPane(
                    store: store,
                    task: task,
                    isSidebarCollapsed: $isSidebarCollapsed,
                    defaultToOverview: store.archivedTasks.count > 0 && TaskHierarchy.isUmbrellaParent(task, in: store.allProjectTasks)
                )
                .id(task.id)
            } else {
                emptyPreview(l10n: l10n)
            }
        case .journal(let id):
            if let journal = filteredJournals.first(where: { $0.id == id }) {
                journalPreview(journal, l10n: l10n)
            } else {
                emptyPreview(l10n: l10n)
            }
        case .memory(let key):
            if let session = filteredMemory.first(where: { memoryKey(for: $0) == key }) {
                MemorySessionPreviewPane(
                    store: store,
                    session: session,
                    hasSearchQuery: !normalizedQuery.isEmpty,
                    isSidebarCollapsed: $isSidebarCollapsed
                )
                .id(key)
            } else {
                emptyPreview(l10n: l10n)
            }
        case nil:
            emptyPreview(l10n: l10n)
        }
    }

    private func sidebarToggleButton(l10n: L10n) -> some View {
        HistorySidebarToggleButton(isSidebarCollapsed: $isSidebarCollapsed, l10n: l10n)
    }

    private func emptyPreview(l10n: L10n) -> some View {
        VStack(spacing: 0) {
            HStack {
                sidebarToggleButton(l10n: l10n)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            EmptyStatePlaceholder(
                systemImage: "doc.text.magnifyingglass",
                title: l10n.t("Select an Entry", "选择历史记录")
            )
            .frame(maxHeight: .infinity)
        }
    }

    private func journalPreview(_ journal: WorkspaceJournal, l10n: L10n) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                sidebarToggleButton(l10n: l10n)
                Text("\(journal.developer) · \(journal.fileName)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text("\(journal.lineCount)L")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button {
                    store.openInEditor(path: journal.filePath)
                } label: {
                    Label(l10n.t("Open", "打开"), systemImage: "square.and.pencil")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))

            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(HUDVisuals.shortDate(journal.mtime))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(HUDVisuals.abbreviateHome(journal.filePath))

                    MarkdownRendererView(
                        markdown: journal.content.isEmpty ? journal.preview : journal.content,
                        isChinese: l10n.isChinese,
                        linkContextId: journal.filePath,
                        onOpenURL: { url in
                            store.handleMarkdownLink(
                                url,
                                baseFilePath: journal.filePath,
                                currentTask: nil,
                                onSelectTaskDoc: nil
                            )
                        }
                    )
                    .equatable()
                }
                .padding(14)
            }
        }
    }

    // MARK: - Helpers

    private func archiveMonth(for task: TaskSnapshot, l10n: L10n) -> String {
        let parts = task.dir.split(separator: "/")
        if parts.count >= 2, parts[0] == "archive" {
            return String(parts[1])
        }
        if let completed = task.record.completedAt, completed.count >= 7 {
            return String(completed.prefix(7))
        }
        return task.mtime == .distantPast ? l10n.t("Earlier", "更早") : HUDVisuals.yearMonth(task.mtime)
    }

    private func applyPendingTaskSelection() -> Bool {
        guard let target = store.pendingHistoryTaskSelectionId, !target.isEmpty else {
            return false
        }
        let lower = target.lowercased()
        let match = store.archivedTasks.first { task in
            task.id == target
                || task.dir.lowercased() == lower
                || (task.dir as NSString).lastPathComponent.lowercased() == lower
                || task.record.id.lowercased() == lower
        }
        guard let match else { return false }
        sourceFilter = .all
        selection = .archived(match.id)
        store.pendingHistoryTaskSelectionId = nil
        return true
    }

    private func ensureValidSelection() {
        switch selection {
        case .archived(let id) where filteredArchived.contains(where: { $0.id == id }):
            return
        case .journal(let id) where filteredJournals.contains(where: { $0.id == id }):
            return
        case .memory(let key) where filteredMemory.contains(where: { memoryKey(for: $0) == key }):
            return
        default:
            break
        }

        if (sourceFilter == .all || sourceFilter == .archived), let first = filteredArchived.first {
            selection = .archived(first.id)
        } else if (sourceFilter == .all || sourceFilter == .journals), let first = filteredJournals.first {
            selection = .journal(first.id)
        } else if (sourceFilter == .all || sourceFilter == .mem), let first = filteredMemory.first {
            selection = .memory(memoryKey(for: first))
        } else {
            selection = nil
        }
    }
}

// MARK: - Archived Task Multi-Document Preview Pane (Compact Sticky Header + 85%+ Reading Area)

private struct ArchivedTaskPreviewPane: View {
    let store: HUDStore
    let task: TaskSnapshot
    @Binding var isSidebarCollapsed: Bool

    private enum DocChoice: Hashable {
        case overview
        case document(String)
    }

    @State private var selectedChoice: DocChoice
    @State private var loadedContent: String = ""
    @State private var isLoading: Bool = false

    init(store: HUDStore, task: TaskSnapshot, isSidebarCollapsed: Binding<Bool>, defaultToOverview: Bool = false) {
        self.store = store
        self.task = task
        self._isSidebarCollapsed = isSidebarCollapsed
        let docs = orderedTaskDocs(for: task, l10n: store.l10n)
        if defaultToOverview {
            self._selectedChoice = State(initialValue: .overview)
        } else if let first = docs.first {
            self._selectedChoice = State(initialValue: .document(first.path))
        } else {
            self._selectedChoice = State(initialValue: .overview)
        }
    }

    var body: some View {
        let l10n = store.l10n
        let docs = orderedTaskDocs(for: task, l10n: l10n)

        VStack(alignment: .leading, spacing: 0) {
            // Single compact sticky bar: Sidebar toggle + Doc pills + Open / Finder
            HStack(spacing: 6) {
                HistorySidebarToggleButton(isSidebarCollapsed: $isSidebarCollapsed, l10n: l10n)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        docPill(
                            choice: .overview,
                            label: l10n.t("Overview", "概览"),
                            icon: "info.circle"
                        )
                        ForEach(docs) { doc in
                            docPill(
                                choice: .document(doc.path),
                                label: doc.label,
                                icon: doc.icon
                            )
                        }
                    }
                }

                Spacer(minLength: 4)

                if case .document(let relPath) = selectedChoice {
                    Button {
                        store.openDocumentInEditor(for: task, relativePath: relPath)
                    } label: {
                        Label(l10n.t("Open", "打开"), systemImage: "square.and.pencil")
                            .font(.system(size: 10.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(l10n.t("Open in Editor", "用编辑器打开"))
                }

                Button {
                    store.revealInFinder(path: task.taskDirectoryPath)
                } label: {
                    Label(l10n.t("Finder", "访达"), systemImage: "folder")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(l10n.t("Reveal in Finder", "在访达中显示"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))

            Divider().opacity(0.5)

            // Full scrollable reading area (task header scrolls with Markdown body!)
            switch selectedChoice {
            case .overview:
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        scrollableTaskHeader(l10n: l10n)
                        Divider().opacity(0.45)
                        overviewContent(l10n: l10n)
                    }
                    .padding(14)
                }

            case .document(let relPath):
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let baseFilePath = URL(fileURLWithPath: task.taskDirectoryPath)
                        .appendingPathComponent(relPath)
                        .path
                    ScrollView {
                        MarkdownRendererView(
                            markdown: loadedContent,
                            isChinese: l10n.isChinese,
                            linkContextId: baseFilePath,
                            onOpenURL: { url in
                                store.handleMarkdownLink(
                                    url,
                                    baseFilePath: baseFilePath,
                                    currentTask: task,
                                    onSelectTaskDoc: { targetRelPath in
                                        selectedChoice = .document(targetRelPath)
                                    }
                                )
                            }
                        )
                        .equatable()
                        .padding(14)
                    }
                }
            }
        }
        .task(id: selectedChoice) {
            guard case .document(let relPath) = selectedChoice else {
                isLoading = false
                return
            }
            isLoading = true
            let content = await store.loadDocument(for: task, relativePath: relPath)
            guard !Task.isCancelled else { return }
            loadedContent = content
            isLoading = false
        }
    }

    private func scrollableTaskHeader(l10n: L10n) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(task.record.title.isEmpty ? task.dir : task.record.title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Text(task.dir)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            let childProgress = TaskHierarchy.childrenProgress(for: task, in: store.allProjectTasks)
            let showChecklistFraction: Bool = {
                guard task.totalChecklistCount > 0 else { return false }
                if task.archived, let childProgress, childProgress.total > 0,
                   childProgress.completed == childProgress.total, task.completedChecklistCount == 0 {
                    return false
                }
                return true
            }()
            let metaParts: [String] = [
                task.record.completedAt.flatMap { $0.isEmpty ? nil : $0 },
                childProgress.map { l10n.t("\($0.completed)/\($0.total) subtasks", "\($0.completed)/\($0.total) 子任务") },
                showChecklistFraction
                    ? l10n.t(
                        "checklist \(task.completedChecklistCount)/\(task.totalChecklistCount)",
                        "清单 \(task.completedChecklistCount)/\(task.totalChecklistCount)"
                    )
                    : nil,
            ].compactMap { $0 }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    StatusPill(text: task.record.priority, color: .secondary)
                    if let branch = task.record.branch, !branch.isEmpty {
                        StatusPill(text: branch, color: .blue, systemImage: "arrow.triangle.branch")
                    }
                    if !metaParts.isEmpty {
                        Text(metaParts.joined(separator: " · "))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func docPill(choice: DocChoice, label: String, icon: String) -> some View {
        let isSelected = selectedChoice == choice
        return Button {
            selectedChoice = choice
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(label)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: isSelected,
            isCapsule: true,
            baseFill: Color.primary.opacity(0.06),
            selectedFill: Color.accentColor.opacity(0.18),
            selectedBorder: Color.accentColor.opacity(0.45)
        ))
    }

    @ViewBuilder
    private func overviewContent(l10n: L10n) -> some View {
        let linkHandler: (URL) -> Bool = { url in
            store.handleMarkdownLink(
                url,
                baseFilePath: task.taskDirectoryPath,
                currentTask: task,
                onSelectTaskDoc: { targetRelPath in
                    selectedChoice = .document(targetRelPath)
                }
            )
        }

        if !task.record.description.isEmpty {
            MarkdownRendererView(
                markdown: task.record.description,
                isChinese: l10n.isChinese,
                linkContextId: "\(task.taskDirectoryPath)::desc",
                onOpenURL: linkHandler
            )
            .equatable()
        }

        let parentTask = TaskHierarchy.parentTask(for: task, in: store.allProjectTasks)
        let children = TaskHierarchy.childTasks(for: task, in: store.allProjectTasks)
        let linkedChannels = TaskExecutionProjector.linkedChannels(
            for: task,
            allTasks: store.allProjectTasks,
            channels: store.channels
        )

        if !linkedChannels.isEmpty {
            WorkbenchCard(title: l10n.t("Linked Channels", "关联协作频道"), systemImage: "bubble.left.and.bubble.right") {
                FlowLayoutChips(spacing: 6) {
                    ForEach(linkedChannels) { summary in
                        Button {
                            store.openChannelInLiveTab(summary.channel.id)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: summary.channel.type == .forum ? "rectangle.3.group.bubble" : "bubble.left.and.bubble.right")
                                    .font(.system(size: 10))
                                    .foregroundStyle(summary.channel.type == .forum ? Color.purple : Color.teal)
                                Text(summary.channel.title ?? summary.channel.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.primary)
                                if summary.channel.type == .forum {
                                    Text("\(summary.channel.threads.count) \(l10n.t("threads", "讨论"))")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("\(summary.channel.workers.count) \(l10n.t("workers", "Worker"))")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(
                            isCapsule: true,
                            baseFill: Color.primary.opacity(0.06)
                        ))
                    }
                }
            }
        }

        if parentTask != nil || !children.isEmpty {
            let progress = TaskHierarchy.childrenProgress(for: task, in: store.allProjectTasks)
            WorkbenchCard(
                title: l10n.t("Task Hierarchy", "任务层级"),
                systemImage: "list.bullet.indent"
            ) {
                if let progress {
                    Text("\(progress.completed)/\(progress.total)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(progress.completed == progress.total ? Color.green : Color.secondary)
                }
            } content: {
                VStack(alignment: .leading, spacing: 5) {
                    if let parentTask {
                        Button {
                            store.openTaskReference(parentTask.dir, projectHint: parentTask.projectPath)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.turn.left.up")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color.accentColor)
                                Text(parentTask.record.title.isEmpty ? parentTask.dir : parentTask.record.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6, baseFill: Color.accentColor.opacity(0.08)))
                    }

                    ForEach(children) { child in
                        Button {
                            store.openTaskReference(child.dir, projectHint: child.projectPath)
                        } label: {
                            HStack(alignment: .center, spacing: 8) {
                                Image(systemName: child.isDone ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(child.isDone ? HUDVisuals.inkGreen : Color.secondary)
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(child.record.title.isEmpty ? (child.dir as NSString).lastPathComponent : child.record.title)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Text((child.dir as NSString).lastPathComponent)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 8)
                                if let branch = child.record.branch, !branch.isEmpty {
                                    Text(branch)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6, baseFill: Color.primary.opacity(0.035)))
                    }
                }
            }
        }
        if !task.excerpt.isEmpty {
            WorkbenchCard(title: l10n.t("Summary Excerpt", "摘要"), systemImage: "text.alignleft") {
                MarkdownRendererView(
                    markdown: task.excerpt,
                    isChinese: l10n.isChinese,
                    linkContextId: "\(task.taskDirectoryPath)::excerpt",
                    onOpenURL: linkHandler
                )
                .equatable()
            }
        }
        if !task.checklist.isEmpty {
            WorkbenchCard(
                title: l10n.t(
                    "Checklist (\(task.completedChecklistCount)/\(task.totalChecklistCount))",
                    "清单 (\(task.completedChecklistCount)/\(task.totalChecklistCount))"
                ),
                systemImage: "checklist"
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(task.checklist.prefix(20)) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11))
                                .foregroundStyle(item.isCompleted ? .green : .secondary)
                            InlineMarkdownText(item.text)
                                .font(.system(size: 11.5))
                                .foregroundStyle(item.isCompleted ? .secondary : .primary)
                        }
                    }
                }
            }
        }
        if !task.record.notes.isEmpty {
            WorkbenchCard(title: l10n.t("Notes", "备注"), systemImage: "note.text") {
                MarkdownRendererView(
                    markdown: task.record.notes,
                    isChinese: l10n.isChinese,
                    linkContextId: "\(task.taskDirectoryPath)::notes",
                    onOpenURL: linkHandler
                )
                .equatable()
            }
        }
        if task.record.description.isEmpty && task.excerpt.isEmpty && task.record.notes.isEmpty && task.checklist.isEmpty {
            EmptyStatePlaceholder(
                systemImage: "doc.text",
                title: l10n.t("No Summary", "暂无摘要")
            )
        }
    }
}

// MARK: - Shared History Sidebar Toggle Button

private struct HistorySidebarToggleButton: View {
    @Binding var isSidebarCollapsed: Bool
    let l10n: L10n

    var body: some View {
        Button {
            isSidebarCollapsed.toggle()
        } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isSidebarCollapsed ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 22)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: isSidebarCollapsed,
            cornerRadius: 5,
            baseFill: Color.primary.opacity(0.05),
            selectedFill: Color.accentColor.opacity(0.16)
        ))
        .help(isSidebarCollapsed
            ? l10n.t("Show history sidebar", "展开左侧历史列表")
            : l10n.t("Hide history sidebar for full-width reading", "收起左侧列表以全宽阅读"))
    }
}

// MARK: - Memory Session On-Demand Transcript Preview Pane

private struct MemorySessionPreviewPane: View {
    let store: HUDStore
    let session: MemorySessionItem
    let hasSearchQuery: Bool
    @Binding var isSidebarCollapsed: Bool

    @State private var transcriptTurns: [MemoryExcerpt] = []
    @State private var isLoading: Bool = false
    @State private var showMatchesOnly: Bool = false

    private var displayedExcerpts: [MemoryExcerpt] {
        if hasSearchQuery && showMatchesOnly && !session.excerpts.isEmpty {
            return session.excerpts
        }
        return transcriptTurns.isEmpty ? session.excerpts : transcriptTurns
    }

    var body: some View {
        let l10n = store.l10n

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HistorySidebarToggleButton(isSidebarCollapsed: $isSidebarCollapsed, l10n: l10n)

                StatusPill(text: HUDVisuals.displayName(for: session.platform, l10n: l10n), color: .purple)
                Text(session.title?.isEmpty == false ? session.title! : session.id)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)

                if hasSearchQuery && !session.excerpts.isEmpty && !transcriptTurns.isEmpty {
                    Button {
                        showMatchesOnly.toggle()
                    } label: {
                        Text(showMatchesOnly
                            ? l10n.t("Full Dialogue", "完整对话")
                            : l10n.t("Matches (\(session.excerpts.count))", "命中片段 (\(session.excerpts.count))"))
                            .font(.system(size: 10.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !session.filePath.isEmpty {
                    Button {
                        store.openInEditor(path: session.filePath)
                    } label: {
                        Label(l10n.t("Open", "打开"), systemImage: "doc.text")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))

            Divider().opacity(0.5)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    let sessionMeta: [String] = [
                        session.cwd.flatMap { $0.isEmpty ? nil : HUDVisuals.abbreviateHome($0) },
                        (session.updatedAt ?? session.createdAt).map { HUDVisuals.shortDate($0) },
                        !transcriptTurns.isEmpty ? l10n.t("\(transcriptTurns.count) turns", "\(transcriptTurns.count) 轮对话") : nil,
                    ].compactMap { $0 }

                    if !sessionMeta.isEmpty {
                        Text(sessionMeta.joined(separator: " · "))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(session.id)

                        Divider().opacity(0.4)
                    }

                    if isLoading && displayedExcerpts.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.vertical, 12)
                    } else if displayedExcerpts.isEmpty {
                        Text(l10n.t("No messages", "暂无对话内容"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(displayedExcerpts.enumerated()), id: \.offset) { idx, excerpt in
                            let roleLower = excerpt.role.lowercased()
                            let roleLabel: String = switch roleLower {
                            case "user": l10n.t("USER", "用户")
                            case "assistant": l10n.t("ASSISTANT", "助手")
                            case "match": l10n.t("MATCH", "命中")
                            default: excerpt.role.uppercased()
                            }
                            let roleColor: Color = switch roleLower {
                            case "user": .blue
                            case "match": .orange
                            default: .secondary
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                Text(roleLabel)
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(roleColor)
                                MarkdownRendererView(
                                    markdown: excerpt.snippet,
                                    isChinese: l10n.isChinese,
                                    linkContextId: session.filePath.isEmpty ? session.id : session.filePath,
                                    onOpenURL: { url in
                                        store.handleMarkdownLink(
                                            url,
                                            baseFilePath: session.filePath.isEmpty ? nil : session.filePath,
                                            currentTask: nil,
                                            onSelectTaskDoc: nil
                                        )
                                    }
                                )
                                .equatable()
                            }
                            .id("\(showMatchesOnly)-\(idx)")
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.75)
                            )
                        }
                    }
                }
                .padding(14)
            }
        }
        .task(id: "\(session.id)|\(session.filePath)") {
            showMatchesOnly = hasSearchQuery && !session.excerpts.isEmpty
            isLoading = true
            let turns = await store.loadMemorySession(for: session)
            guard !Task.isCancelled else { return }
            transcriptTurns = turns
            isLoading = false
        }
        .onChange(of: hasSearchQuery) { _, newValue in
            if !newValue {
                showMatchesOnly = false
            }
        }
    }
}
