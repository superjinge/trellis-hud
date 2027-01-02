import SwiftUI
import TrellisCore

struct LiveChannelTabView: View {
    let store: HUDStore

    private enum StreamVerbosity: String, CaseIterable, Identifiable {
        case messages
        case trace
        case all
        var id: String { rawValue }
    }

    private enum ForumThreadStatusFilter: String, CaseIterable, Identifiable {
        case all
        case open
        case closed
        var id: String { rawValue }
    }

    @AppStorage("trellisHud.liveChannelSidebarCollapsed") private var isSidebarCollapsed: Bool = false
    @State private var streamVerbosity: StreamVerbosity = .messages
    @State private var threadStatusFilter: ForumThreadStatusFilter = .all
    @State private var showForumOverview: Bool = false
    @State private var searchQuery: String = ""
    @State private var showLogDrawer: Bool = false
    @State private var showRawLog: Bool = false
    @State private var workerLogSnapshot: ChannelWorkerLogSnapshot? = nil
    @State private var isLoadingLog: Bool = false

    @State private var draftMessage: String = ""
    @State private var draftTargetWorker: String = ""
    @State private var draftSender: String = "hud"
    @State private var draftForumComment: String = ""
    @State private var showInterruptComposer: Bool = false
    @State private var draftInterruptMessage: String = ""
    @State private var expandAllAssignees: Bool = false
    @State private var showOldestFirstInForum: Bool = false

    init(store: HUDStore, initialShowLogDrawer: Bool = false, initialLogSnapshot: ChannelWorkerLogSnapshot? = nil) {
        self.store = store
        self._showLogDrawer = State(initialValue: initialShowLogDrawer)
        self._workerLogSnapshot = State(initialValue: initialLogSnapshot)
    }

    var body: some View {
        let l10n = store.l10n

        GeometryReader { geo in
            let isCompactWidth = geo.size.width < 720

            VStack(spacing: 0) {
                attentionSessionsBar(l10n: l10n)
                Divider().opacity(0.55)

                if store.channels.isEmpty {
                    EmptyStatePlaceholder(
                        systemImage: "antenna.radiowaves.left.and.right.slash",
                        title: l10n.t("No Active Channels", "暂无活跃协作频道"),
                        subtitle: "trellis channel create <name> --type forum"
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DraggableSplitView(
                        storageKey: "trellisHud.liveChannelSidebarWidth",
                        defaultWidth: isCompactWidth ? 188 : 252,
                        minWidth: isCompactWidth ? 168 : 190,
                        maxWidth: isCompactWidth ? 200 : 360,
                        isSidebarCollapsed: $isSidebarCollapsed
                    ) {
                        channelLeftRail(l10n: l10n)
                    } detail: {
                        channelDetailConsole(isCompactWidth: isCompactWidth, l10n: l10n)
                    }
                }
            }
        }
        .onAppear {
            if draftTargetWorker.isEmpty, let wid = store.runtime.focusedWorkerId {
                draftTargetWorker = wid
            }
        }
        .onChange(of: store.selectedChannelId) { _, _ in
            showLogDrawer = false
            workerLogSnapshot = nil
            showInterruptComposer = false
            showForumOverview = false
            draftTargetWorker = ""
            searchQuery = ""
            expandAllAssignees = false
        }
        .onChange(of: store.runtime.focusedThreadId) { _, _ in
            expandAllAssignees = false
        }
        .onChange(of: store.runtime.focusedWorkerId) { _, newWorkerId in
            showInterruptComposer = false
            if let newWorkerId {
                draftTargetWorker = newWorkerId
            }
            if showLogDrawer, let ch = store.selectedChannel, let w = newWorkerId {
                Task { await reloadWorkerLog(channel: ch, workerId: w) }
            } else {
                workerLogSnapshot = nil
            }
        }
        .task(id: logReloadKey) {
            guard showLogDrawer,
                  let ch = store.selectedChannel,
                  let workerId = store.runtime.focusedWorkerId
            else { return }
            if workerLogSnapshot == nil {
                await reloadWorkerLog(channel: ch, workerId: workerId)
            }
        }
    }

    private var logReloadKey: String {
        guard showLogDrawer, let ch = store.selectedChannel, let wid = store.runtime.focusedWorkerId else {
            return "none"
        }
        let logSize = ch.workers.first(where: { $0.workerId == wid })?.sidecar?.logByteSize ?? 0
        return "\(ch.id)|\(wid)|\(logSize)"
    }

    private func reloadWorkerLog(channel: ChannelInfo, workerId: String) async {
        isLoadingLog = true
        let snapshot = await store.loadWorkerLog(channel: channel, workerId: workerId)
        guard !Task.isCancelled else { return }
        workerLogSnapshot = snapshot
        isLoadingLog = false
    }

    // MARK: - 1. Adaptive Top Attention & Hook Sessions Bar

    @ViewBuilder
    private func attentionSessionsBar(l10n: L10n) -> some View {
        let attention = store.activeSessions.filter { $0.status.isAttentionRequired }
        let working = store.activeSessions.filter { $0.status == .working }

        if store.activeSessions.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text(l10n.t("0 Hook Sessions", "0 个实时 Hook 会话"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                if store.activeChannelWorkerCount > 0 {
                    StatusPill(
                        text: l10n.t("\(store.activeChannelWorkerCount) channel worker live", "\(store.activeChannelWorkerCount) 个频道 Worker 运行中"),
                        color: .teal,
                        systemImage: "bolt.fill"
                    )
                }
                if store.ghostChannelWorkerCount > 0 {
                    StatusPill(
                        text: l10n.t("\(store.ghostChannelWorkerCount) ghost", "\(store.ghostChannelWorkerCount) 个幽灵进程"),
                        color: .orange,
                        systemImage: "exclamationmark.triangle.fill"
                    )
                }
                Spacer()
                Button(l10n.t("Configure Hooks…", "配置 Hook…")) {
                    store.openSettings()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
        } else {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: attention.isEmpty ? "bolt.fill" : "bell.badge.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(attention.isEmpty ? Color.blue : Color.orange)
                    Text(l10n.t("Agent Sessions", "活跃 Agent 会话"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                    if !attention.isEmpty {
                        StatusPill(text: l10n.t("\(attention.count) Waiting", "\(attention.count) 待处理"), color: .orange)
                    }
                    if !working.isEmpty {
                        StatusPill(text: l10n.t("\(working.count) Working", "\(working.count) 运行中"), color: .blue)
                    }
                    Spacer()
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.activeSessions.prefix(6)) { session in
                            compactSessionChip(session, l10n: l10n)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                attention.isEmpty
                    ? Color(nsColor: .controlBackgroundColor).opacity(0.45)
                    : Color.orange.opacity(0.08)
            )
        }
    }

    private func compactSessionChip(_ session: AgentSessionState, l10n: L10n) -> some View {
        let color = HUDVisuals.color(for: session.status)
        let projectName = URL(fileURLWithPath: session.projectPath).lastPathComponent
        let detail = session.toolInput?.description ?? session.activity ?? session.toolName ?? session.eventName

        return HStack(spacing: 8) {
            Image(systemName: HUDVisuals.icon(for: session.status))
                .font(.system(size: 11))
                .foregroundStyle(color)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(session.agent.displayName)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(projectName)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.68))
                    if let taskId = session.taskId, !taskId.isEmpty {
                        Button("/ \(taskId)") {
                            store.openTaskReference(taskId, projectHint: session.projectPath)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.88))
                    }
                }
                Text(detail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.primary.opacity(0.75))
                    .lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)
            }

            Button {
                store.jumpToSession(session)
            } label: {
                Label(l10n.t("Terminal", "跳终端"), systemImage: "terminal")
                    .font(.system(size: 10, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .tint(session.status.isAttentionRequired ? color : nil)
            .help(l10n.t("Focus matching terminal window", "跳转至对应终端窗口"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            session.status.isAttentionRequired ? color.opacity(0.14) : Color(nsColor: .textBackgroundColor).opacity(0.75),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(color.opacity(session.status.isAttentionRequired ? 0.45 : 0.25), lineWidth: 0.75)
        )
    }

    // MARK: - 2. Left Rail (Channels + Contextual Threads / Workers Roster)

    private func channelLeftRail(l10n: L10n) -> some View {
        let projectBucket = store.selectedProject.map { ChannelReader.projectKey(for: $0.path) }
        let currentProjectChannels = store.channels.filter { ch in
            guard let projectBucket else { return false }
            return ch.scope == .project && ch.projectKey == projectBucket
        }
        let otherChannels = store.channels.filter { ch in
            guard let projectBucket else { return true }
            return !(ch.scope == .project && ch.projectKey == projectBucket)
        }

        return VStack(spacing: 0) {
            HStack {
                Text(l10n.t("CHANNELS", "协作频道"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    store.refreshChannelsOnly()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4))
                .help(l10n.t("Reload ~/.trellis/channels/", "刷新 ~/.trellis/channels/"))
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 5)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !currentProjectChannels.isEmpty {
                        railSection(title: store.selectedProject?.name ?? l10n.t("Current Project", "当前项目")) {
                            ForEach(currentProjectChannels) { ch in
                                channelRailRow(ch, l10n: l10n)
                            }
                        }
                    }

                    if !otherChannels.isEmpty {
                        railSection(title: l10n.t("Global & Other", "全局与其他项目")) {
                            ForEach(otherChannels) { ch in
                                channelRailRow(ch, l10n: l10n)
                            }
                        }
                    }

                    if let channel = store.selectedChannel {
                        Divider().opacity(0.45).padding(.horizontal, 6)

                        if channel.type == .forum {
                            forumThreadRailSection(channel, l10n: l10n)
                        } else {
                            workerRosterRailSection(channel, l10n: l10n)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.42))
    }

    private func railSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary.opacity(0.85))
                .textCase(.uppercase)
                .lineLimit(1)
                .padding(.horizontal, 6)
            content()
        }
    }

    private func channelRailRow(_ ch: ChannelInfo, l10n: L10n) -> some View {
        let isSelected = ch.id == store.selectedChannel?.id
        let liveCount = ch.liveRunningWorkers.filter { $0.activity == .midTurn }.count
        let ghostCount = ch.ghostWorkers.count
        let errCount = ch.workers.filter { $0.lifecycle == .error || $0.lifecycle == .crashed }.count
        let tagColor: Color = ch.type == .forum ? .purple : .teal

        return Button {
            store.selectChannel(ch.id)
        } label: {
            HStack(spacing: 6) {
                Text(ch.type == .forum ? "FRM" : "BUS")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(tagColor)
                    .frame(width: 24)
                    .padding(.vertical, 1.5)
                    .background(tagColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 3.5))

                VStack(alignment: .leading, spacing: 1) {
                    Text(ch.title ?? ch.name)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 4) {
                        if ch.type == .forum {
                            Text("\(ch.threads.count) \(l10n.t("threads", "讨论"))")
                                .font(.system(size: 9.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(ch.workers.count) \(l10n.t("workers", "Worker"))")
                                .font(.system(size: 9.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        if ch.scope == .global {
                            Text("· global")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: 2)

                if liveCount > 0 {
                    Text("\(liveCount)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Color.blue, in: Capsule())
                } else if ghostCount > 0 {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                } else if errCount > 0 {
                    Text("\(errCount)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: isSelected,
            cornerRadius: 7,
            selectedFill: Color.accentColor.opacity(0.16)
        ))
    }

    private func forumThreadRailSection(_ channel: ChannelInfo, l10n: L10n) -> some View {
        let filteredThreads = channel.threads.filter { thread in
            switch threadStatusFilter {
            case .all: return true
            case .open: return thread.status.lowercased() == "open"
            case .closed: return thread.status.lowercased() != "open"
            }
        }
        let activeThreadKey = resolvedForumThread(in: channel)?.thread

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(l10n.t("THREADS", "讨论主题"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.85))
                Spacer()
                Button {
                    showForumOverview.toggle()
                } label: {
                    Text(showForumOverview ? l10n.t("Detail", "详情") : l10n.t("Board", "看板"))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)

            HStack(spacing: 3) {
                ForEach(ForumThreadStatusFilter.allCases) { f in
                    let isSel = threadStatusFilter == f
                    let title: String = switch f {
                    case .all: l10n.t("All", "全部")
                    case .open: l10n.t("Open", "开放")
                    case .closed: l10n.t("Done", "已结")
                    }
                    Button {
                        threadStatusFilter = f
                    } label: {
                        StableWeightLabel(text: title, fontSize: 9.5, isSelected: isSel)
                            .foregroundStyle(isSel ? Color.primary : Color.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(InteractiveSurfaceButtonStyle(isSelected: isSel, isCapsule: true, selectedFill: Color.primary.opacity(0.12)))
                }
            }
            .padding(.horizontal, 4)

            ForEach(filteredThreads) { thread in
                let isSelected = !showForumOverview && activeThreadKey == thread.thread
                let dotColor: Color = thread.status.lowercased() == "open" ? .green : .secondary
                Button {
                    showForumOverview = false
                    store.runtime.focusedThreadId = thread.thread
                } label: {
                    HStack(alignment: .center, spacing: 6) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 5.5, height: 5.5)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(thread.title ?? thread.thread)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("#\(thread.thread)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        Text("\(thread.comments)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .help(l10n.t("\(thread.comments) replies (excludes opening event)", "\(thread.comments) 条回复（不含发起主贴）"))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(
                    isSelected: isSelected,
                    cornerRadius: 6,
                    selectedFill: Color.accentColor.opacity(0.16)
                ))
            }
        }
    }

    private func workerRosterRailSection(_ channel: ChannelInfo, l10n: L10n) -> some View {
        let selectedWorkerId = store.runtime.focusedWorkerId

        return VStack(alignment: .leading, spacing: 4) {
            Text(l10n.t("WORKERS", "工作节点"))
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary.opacity(0.85))
                .padding(.horizontal, 6)

            Button {
                store.runtime.focusedWorkerId = nil
                showLogDrawer = false
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(l10n.t("All Channel Activity", "全部频道动态"))
                        .font(.system(size: 11, weight: selectedWorkerId == nil ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("#\(channel.lastSeq)")
                        .font(.system(size: 9, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4.5)
            }
            .buttonStyle(InteractiveSurfaceButtonStyle(
                isSelected: selectedWorkerId == nil,
                cornerRadius: 6,
                selectedFill: Color.accentColor.opacity(0.16)
            ))

            if channel.workers.isEmpty {
                Text(l10n.t("No spawned workers", "无托管 Worker"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            } else {
                ForEach(channel.workers) { worker in
                    workerRosterRow(worker, isSelected: selectedWorkerId == worker.workerId, l10n: l10n)
                }
            }
        }
    }

    private func workerRosterRow(_ worker: ChannelWorkerState, isSelected: Bool, l10n: L10n) -> some View {
        let dotColor: Color = worker.isGhostProcess
            ? .orange
            : (worker.lifecycle == .running && worker.activity == .midTurn ? .blue : HUDVisuals.color(for: worker.lifecycle))

        return Button {
            store.runtime.focusedWorkerId = worker.workerId
            draftTargetWorker = worker.workerId
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    StatusPulseIndicator(
                        color: dotColor,
                        isBreathing: !worker.isGhostProcess && worker.lifecycle == .running && worker.activity == .midTurn,
                        dotSize: 5.5,
                        haloSize: 10
                    )
                    Text(worker.workerId)
                        .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 2)
                    if worker.isGhostProcess {
                        Text(l10n.t("GHOST", "幽灵"))
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(HUDVisuals.inkOrange)
                    } else if worker.pendingMessageCount > 0 {
                        Text(l10n.t("\(worker.pendingMessageCount)q", "待 \(worker.pendingMessageCount)"))
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HUDVisuals.inkAmber)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(HUDVisuals.inkAmber.opacity(0.14), in: Capsule(style: .circular))
                            .help(l10n.t("\(worker.pendingMessageCount) queued inbox message(s)", "\(worker.pendingMessageCount) 条待消费消息"))
                    }
                }

                HStack(spacing: 4) {
                    Text([worker.provider, worker.agent].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if worker.isGhostProcess {
                        Text(l10n.t("PID dead", "PID 已失联"))
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(HUDVisuals.inkOrange)
                    } else if worker.lifecycle == .running, worker.activity == .midTurn, let startedAt = worker.activeTurnStartedAt {
                        TimelineView(.periodic(from: startedAt, by: 1.0)) { ctx in
                            Text(HUDVisuals.elapsedMMSS(since: startedAt, now: ctx.date))
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(HUDVisuals.inkBlue)
                        }
                    } else {
                        Text(worker.lifecycle == .running ? l10n.t("idle", "空闲") : l10n.workerLifecycleLabel(worker.lifecycle))
                            .font(.system(size: 9))
                            .foregroundStyle(dotColor)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InteractiveSurfaceButtonStyle(
            isSelected: isSelected,
            cornerRadius: 6,
            selectedFill: Color.accentColor.opacity(0.16)
        ))
    }

    // MARK: - 3. Right Detail Console

    @ViewBuilder
    private func channelDetailConsole(isCompactWidth: Bool, l10n: L10n) -> some View {
        if let channel = store.selectedChannel {
            VStack(spacing: 0) {
                channelStickyHeader(channel, l10n: l10n)
                Divider().opacity(0.5)

                if channel.type == .forum {
                    if showForumOverview {
                        forumBoardOverview(channel, l10n: l10n)
                    } else if let thread = resolvedForumThread(in: channel) {
                        forumThreadDetail(channel, thread: thread, l10n: l10n)
                    } else {
                        EmptyStatePlaceholder(
                            systemImage: "rectangle.3.group.bubble",
                            title: l10n.t("No Threads", "暂无讨论主题")
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    chatBusDetail(channel, isCompactWidth: isCompactWidth, l10n: l10n)
                }
            }
        } else {
            EmptyStatePlaceholder(
                systemImage: "bubble.left.and.bubble.right",
                title: l10n.t("Select a Channel", "请选择协作频道")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func channelStickyHeader(_ channel: ChannelInfo, l10n: L10n) -> some View {
        HStack(spacing: 7) {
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

            Text(channel.title ?? channel.name)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            StatusPill(
                text: channel.type == .forum ? "FORUM" : "CHAT",
                color: channel.type == .forum ? .purple : .teal
            )

            if channel.scope == .global {
                StatusPill(text: "global", color: .secondary)
            }

            if let taskRef = channel.taskRef, !taskRef.isEmpty {
                Button {
                    store.openTaskReference(taskRef, projectHint: channel.cwd)
                } label: {
                    StatusPill(
                        text: URL(fileURLWithPath: taskRef).lastPathComponent,
                        color: .accentColor,
                        systemImage: "link"
                    )
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(isCapsule: true))
                .help(l10n.t("Open linked task: \(taskRef)", "打开关联任务：\(taskRef)"))
            }

            Spacer(minLength: 4)

            Text("seq #\(channel.lastSeq)")
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.62))
    }

    // MARK: - 3A. Forum Mode (Board Overview + Canonical Thread Inspector)

    private func resolvedForumThread(in channel: ChannelInfo) -> ChannelThread? {
        if let tid = store.runtime.focusedThreadId,
           let match = channel.threads.first(where: { $0.thread == tid || $0.aliases.contains(tid) }) {
            return match
        }
        return channel.threads.first
    }

    private func forumBoardOverview(_ channel: ChannelInfo, l10n: L10n) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let desc = channel.description, !desc.isEmpty {
                    Text(desc)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                if !channel.context.isEmpty {
                    contextChipsStrip(channel.context, baseCwd: channel.cwd, l10n: l10n)
                }

                VStack(spacing: 0) {
                    ForEach(Array(channel.threads.enumerated()), id: \.element.id) { idx, thread in
                        if idx > 0 { Divider().opacity(0.4) }
                        Button {
                            showForumOverview = false
                            store.runtime.focusedThreadId = thread.thread
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(thread.status.lowercased() == "open" ? Color.green : Color.secondary)
                                    .frame(width: 6.5, height: 6.5)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(thread.title ?? thread.thread)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if let sum = thread.summary ?? thread.description, !sum.isEmpty {
                                        Text(sum)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 6)
                                StatusPill(text: thread.status, color: thread.status.lowercased() == "open" ? .green : .secondary)
                                Text("\(thread.comments)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 22, alignment: .trailing)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 6))
                    }
                }
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .padding(14)
        }
    }

    private func forumThreadDetail(_ channel: ChannelInfo, thread: ChannelThread, l10n: L10n) -> some View {
        let sourceEvents = channel.timelineEvents.isEmpty ? channel.recentMessages : channel.timelineEvents
        let threadEvents = sourceEvents.filter { ev in
            ev.thread == thread.thread || (ev.thread.map { thread.aliases.contains($0) } ?? false)
        }

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Canonical Reading Step 1: Title, Status, Labels, Assignees, Description & Summary
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .top, spacing: 8) {
                            Text(thread.title ?? thread.thread)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            StatusPill(
                                text: l10n.threadStatusLabel(thread.status),
                                color: thread.status.lowercased() == "open" ? .green : .secondary
                            )
                        }

                        let visibleAssignees = (expandAllAssignees || thread.assignees.count <= 2)
                            ? thread.assignees
                            : Array(thread.assignees.prefix(2))
                        FlowLayoutChips(spacing: 5, rowSpacing: 5) {
                            Text("#\(thread.thread)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if !thread.aliases.isEmpty {
                                Text("aka \(thread.aliases.joined(separator: ", "))")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(thread.labels, id: \.self) { label in
                                StatusPill(text: label, color: .secondary)
                            }
                            ForEach(visibleAssignees, id: \.self) { assignee in
                                Button {
                                    store.openTaskReference(assignee, projectHint: channel.cwd)
                                } label: {
                                    StatusPill(text: "@\(assignee)", color: .blue)
                                }
                                .buttonStyle(.plain)
                            }
                            if thread.assignees.count > 2 {
                                Button {
                                    expandAllAssignees.toggle()
                                } label: {
                                    StatusPill(
                                        text: expandAllAssignees
                                            ? l10n.t("less", "收起")
                                            : "+\(thread.assignees.count - 2)",
                                        color: .secondary
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if let desc = thread.description, !desc.isEmpty {
                            Text(desc)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.primary.opacity(0.88))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let summary = thread.summary, !summary.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(l10n.t("RESOLUTION SUMMARY", "结论摘要"))
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.green)
                                MarkdownRendererView(
                                    markdown: summary,
                                    isChinese: l10n.isChinese,
                                    linkContextId: "\(channel.id)/\(thread.thread)/summary"
                                )
                                .equatable()
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        // Canonical Reading Step 2: Deduplicated Channel + Thread Context Entries
                        let combinedContext = deduplicatedContextEntries(channel.context + thread.context)
                        if !combinedContext.isEmpty {
                            contextChipsStrip(combinedContext, baseCwd: channel.cwd, l10n: l10n)
                        }
                    }

                    Divider().opacity(0.45)

                    // Canonical Reading Step 3: Thread Timeline (toggle latest vs chronological)
                    if threadEvents.isEmpty {
                        Text(l10n.t("No timeline entries yet", "暂无讨论时间线"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text(l10n.t("TIMELINE · \(threadEvents.count)", "时间线 · \(threadEvents.count)"))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                showOldestFirstInForum.toggle()
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.system(size: 8.5))
                                    Text(showOldestFirstInForum
                                        ? l10n.t("Oldest first", "最早优先")
                                        : l10n.t("Newest first", "最新优先"))
                                        .font(.system(size: 9.5, weight: .medium))
                                }
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }

                        let orderedEvents = showOldestFirstInForum ? threadEvents : Array(threadEvents.reversed())
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(orderedEvents) { ev in
                                forumTimelineRow(ev, channel: channel, l10n: l10n)
                            }
                        }
                    }
                }
                .padding(14)
            }

            Divider().opacity(0.55)
            forumComposerBar(channel: channel, thread: thread, l10n: l10n)
        }
    }

    private func forumTimelineRow(_ ev: ChannelMessage, channel: ChannelInfo, l10n: L10n) -> some View {
        let actionColor: Color = switch ev.threadAction?.lowercased() {
        case "opened": .blue
        case "summary": .green
        case "status": .orange
        default: .secondary
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("#\(ev.seq)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(ev.by)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
                if ev.kind == "thread" {
                    StatusPill(text: l10n.threadActionLabel(ev.threadAction), color: actionColor)
                }
                Spacer()
                Text(HUDVisuals.shortTime(ev.timestamp))
                    .font(.system(size: 9.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if !ev.text.isEmpty {
                CollapsibleMarkdownBox(
                    markdown: ev.text,
                    isChinese: l10n.isChinese,
                    maxCollapsedLines: 9,
                    maxCollapsedChars: 600,
                    linkContextId: ev.id,
                    onOpenURL: { url in
                        store.handleMarkdownLink(url, baseFilePath: channel.cwd)
                    }
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func deduplicatedContextEntries(_ entries: [ChannelContextEntry]) -> [ChannelContextEntry] {
        var seen = Set<String>()
        var out: [ChannelContextEntry] = []
        for entry in entries {
            let key: String = switch entry {
            case .file(let path): "file:\(ConfigStore.normalizePath(path))"
            case .raw(let text): "raw:\(text.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            if seen.insert(key).inserted {
                out.append(entry)
            }
        }
        return out
    }

    private func contextChipsStrip(_ entries: [ChannelContextEntry], baseCwd: String?, l10n: L10n) -> some View {
        FlowLayoutChips(spacing: 5, rowSpacing: 5) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                switch entry {
                case .file(let path):
                    Button {
                        if path.contains(".trellis/tasks/") {
                            let taskSlug = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
                            store.openTaskReference(taskSlug, projectHint: baseCwd)
                        } else {
                            store.openInEditor(path: path)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 9))
                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                .font(.system(size: 10, design: .monospaced))
                        }
                        .foregroundStyle(.primary.opacity(0.9))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                    }
                    .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 5, baseFill: Color.primary.opacity(0.06)))
                    .help(HUDVisuals.abbreviateHome(path))
                case .raw(let text):
                    Text(text)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    private func forumComposerBar(channel: ChannelInfo, thread: ChannelThread, l10n: L10n) -> some View {
        HStack(spacing: 6) {
            TextField(l10n.t("Post comment to #\(thread.thread)…", "在 #\(thread.thread) 发表评论…"), text: $draftForumComment)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor).opacity(0.75), lineWidth: 0.75))

            Button {
                let nextStatus = thread.status.lowercased() == "open" ? "closed" : "open"
                store.postChannelThread(
                    channel: channel,
                    thread: thread.thread,
                    action: "status",
                    status: nextStatus,
                    asSender: draftSender
                )
            } label: {
                Text(thread.status.lowercased() == "open" ? l10n.t("Close Thread", "结帖") : l10n.t("Reopen", "重开"))
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.runtime.isChannelActionRunning)

            Button {
                let text = draftForumComment
                draftForumComment = ""
                store.postChannelThread(
                    channel: channel,
                    thread: thread.thread,
                    action: "comment",
                    text: text,
                    asSender: draftSender
                )
            } label: {
                Label(l10n.t("Post", "发布"), systemImage: "paperplane.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(PrimaryGateButtonStyle())
            .disabled(draftForumComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.runtime.isChannelActionRunning)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92))
    }

    // MARK: - 3B. Chat / Worker Bus Mode (Forensics Panel + Filterable Timeline + Send Bar)

    private func chatBusDetail(_ channel: ChannelInfo, isCompactWidth: Bool, l10n: L10n) -> some View {
        let focusedWorker = store.runtime.focusedWorkerId.flatMap { wid in
            channel.workers.first(where: { $0.workerId == wid })
        }
        let baseEvents = channel.timelineEvents.isEmpty ? channel.recentMessages : channel.timelineEvents
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filteredEvents = baseEvents.filter { ev in
            if let focusedWorker {
                let involvesWorker = ev.workerId == focusedWorker.workerId
                    || ev.by == focusedWorker.workerId
                    || ev.to.contains(focusedWorker.workerId)
                if !involvesWorker { return false }
            }
            switch streamVerbosity {
            case .messages:
                if ev.isLifecycleEvent { return false }
            case .trace:
                if ev.kind == "progress" { return false }
            case .all:
                break
            }
            if !needle.isEmpty {
                let hay = "\(ev.by) \(ev.to.joined(separator: " ")) \(ev.kind) \(ev.text)".lowercased()
                if !hay.contains(needle) { return false }
            }
            return true
        }

        return VStack(spacing: 0) {
            if let focusedWorker {
                workerForensicsPanel(channel: channel, worker: focusedWorker, isCompactWidth: isCompactWidth, l10n: l10n)
                Divider().opacity(0.5)
            }

            // Filter Toolbar
            HStack(spacing: 6) {
                ForEach(StreamVerbosity.allCases) { mode in
                    let isSel = streamVerbosity == mode
                    let label: String = switch mode {
                    case .messages: l10n.t("Messages", "消息")
                    case .trace: l10n.t("Lifecycle", "含启停")
                    case .all: l10n.t("All + Progress", "全部含进度")
                    }
                    Button {
                        streamVerbosity = mode
                    } label: {
                        StableWeightLabel(text: label, fontSize: 10.5, isSelected: isSel)
                            .foregroundStyle(isSel ? Color.primary : Color.secondary)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(InteractiveSurfaceButtonStyle(isSelected: isSel, isCapsule: true, selectedFill: Color.primary.opacity(0.12)))
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                    TextField(l10n.t("Filter…", "筛选…"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .frame(width: 110)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider().opacity(0.4)

            if showLogDrawer, let focusedWorker {
                workerLogDrawer(channel: channel, worker: focusedWorker, l10n: l10n)
                Divider().opacity(0.5)
            }

            ScrollView {
                if filteredEvents.isEmpty {
                    EmptyStatePlaceholder(
                        systemImage: "line.3.horizontal.decrease.circle",
                        title: l10n.t("No Matching Events", "当前筛选无事件")
                    )
                    .padding(.vertical, 20)
                } else {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredEvents.suffix(80).reversed()) { ev in
                            if ev.isLifecycleEvent {
                                channelLifecycleRow(ev)
                            } else {
                                channelMessageCard(ev, channel: channel, l10n: l10n)
                            }
                        }
                    }
                    .padding(12)
                }
            }

            Divider().opacity(0.55)
            busComposerBar(channel: channel, l10n: l10n)
        }
    }

    private func workerForensicsPanel(channel: ChannelInfo, worker: ChannelWorkerState, isCompactWidth: Bool, l10n: L10n) -> some View {
        let stateColor: Color = worker.isGhostProcess ? HUDVisuals.inkOrange : HUDVisuals.color(for: worker.lifecycle)
        let identityBlock = HStack(spacing: 8) {
            StatusPulseIndicator(
                color: stateColor,
                isBreathing: !worker.isGhostProcess && worker.lifecycle == .running && worker.activity == .midTurn,
                dotSize: 7,
                haloSize: 13
            )

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(worker.workerId)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    StatusPill(
                        text: worker.isGhostProcess
                            ? l10n.t("GHOST PID", "幽灵进程")
                            : (worker.lifecycle == .running && worker.activity == .midTurn
                                ? l10n.t("mid-turn", "执行中")
                                : l10n.workerLifecycleLabel(worker.lifecycle)),
                        color: stateColor
                    )
                    if !isCompactWidth, let provider = worker.provider {
                        Text([provider, worker.agent].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 8) {
                    if let pid = worker.sidecar?.supervisorPid ?? worker.pid {
                        Text("pid \(String(pid))")
                            .font(.system(size: 9.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text("turns \(worker.completedTurnCount)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if let dur = worker.lastTurnDurationMs {
                        Text("last \(HUDVisuals.duration(ms: dur))")
                            .font(.system(size: 9.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if let cursor = worker.sidecar?.inboxCursor {
                        Text("cursor #\(String(cursor))")
                            .font(.system(size: 9.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .help(l10n.t("Last inbox event seq consumed by this worker (channel latest seq #\(channel.lastSeq))", "该 Worker 已消费的收件箱事件序号（频道最新 seq #\(channel.lastSeq)）"))
                    }
                }
            }
        }

        let actionsBlock = HStack(spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    showLogDrawer.toggle()
                }
            } label: {
                Label(l10n.t(".log", "日志"), systemImage: "doc.plaintext")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(showLogDrawer ? .accentColor : nil)

            if !worker.isTerminal && !worker.isGhostProcess {
                Button {
                    showInterruptComposer.toggle()
                } label: {
                    Label(l10n.t("Interrupt", "中断"), systemImage: "hand.raised")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(HUDVisuals.inkOrange)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(HUDVisuals.inkOrange)

                Button {
                    store.killChannelWorker(channel: channel, workerId: worker.workerId, force: false)
                } label: {
                    Label(l10n.t("Kill", "终止"), systemImage: "xmark.octagon")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(HUDVisuals.inkRed)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(HUDVisuals.inkRed)
            } else if worker.isGhostProcess {
                Button(l10n.t("Force Clean", "清理幽灵")) {
                    store.killChannelWorker(channel: channel, workerId: worker.workerId, force: true)
                }
                .buttonStyle(PrimaryGateButtonStyle(tint: .orange))
            }

            if let sid = worker.sidecar?.sessionId, !sid.isEmpty {
                Button {
                    let cmd = "trellis channel spawn \(channel.name) --as \(worker.workerId) --resume \(sid)"
                    HUDVisuals.copyToPasteboard(cmd)
                    store.showToast(l10n.t("Copied --resume command", "已复制 --resume 命令"))
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(l10n.t("Copy resume command", "复制恢复会话命令"))
            }
        }

        return VStack(alignment: .leading, spacing: 8) {
            if isCompactWidth {
                VStack(alignment: .leading, spacing: 6) {
                    identityBlock
                    actionsBlock
                }
            } else {
                HStack(spacing: 8) {
                    identityBlock
                    Spacer(minLength: 4)
                    actionsBlock
                }
            }

            if worker.isGhostProcess, let deadPid = worker.sidecar?.supervisorPid {
                Text(l10n.t(
                    "Supervisor PID \(deadPid) is no longer alive, but events.jsonl still marks this worker active. Run Force Clean to terminate orphan state.",
                    "监控进程 PID \(deadPid) 已退出，但 events.jsonl 仍标记为运行中。点击「清理幽灵」以回收残留状态。"
                ))
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
            }

            if let warn = worker.supervisorWarning, !warn.isEmpty {
                Text("⚠ \(warn)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange)
            }

            if let err = worker.lastError, !err.isEmpty {
                let isHistorical = worker.lifecycle == .killed || worker.lifecycle == .done
                HStack(alignment: .top, spacing: 6) {
                    if isHistorical {
                        Text(l10n.t("PRIOR ERR", "历史异常"))
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
                    }
                    Text(err)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(isHistorical ? Color.secondary : Color.red)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }

            if let progress = worker.latestProgressSummary, !progress.isEmpty, worker.activity == .midTurn {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(progress)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            if showInterruptComposer {
                HStack(spacing: 6) {
                    TextField(l10n.t("Redirect instruction for \(worker.workerId)…", "向 \(worker.workerId) 发送中断重定向指令…"), text: $draftInterruptMessage)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    Button(l10n.t("Send Interrupt", "发送中断")) {
                        let msg = draftInterruptMessage
                        draftInterruptMessage = ""
                        showInterruptComposer = false
                        store.interruptChannelWorker(channel: channel, workerId: worker.workerId, message: msg)
                    }
                    .buttonStyle(PrimaryGateButtonStyle(tint: .orange))
                    .disabled(draftInterruptMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if !worker.injectedFiles.isEmpty || !worker.injectedManifests.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Text(l10n.t("ctx:", "注入:"))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ForEach(worker.injectedManifests + worker.injectedFiles.prefix(6), id: \.self) { file in
                            Button {
                                if let cwd = channel.cwd {
                                    let abs = file.hasPrefix("/") ? file : URL(fileURLWithPath: cwd).appendingPathComponent(file).path
                                    store.openInEditor(path: abs)
                                }
                            } label: {
                                Text(URL(fileURLWithPath: file).lastPathComponent)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                            }
                            .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4, baseFill: Color.primary.opacity(0.06)))
                            .help(file)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
    }

    private func workerLogDrawer(channel: ChannelInfo, worker: ChannelWorkerState, l10n: L10n) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("\(worker.workerId).log")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                if let snap = workerLogSnapshot, snap.byteSize > 0 {
                    Text(HUDVisuals.byteSize(snap.byteSize))
                        .font(.system(size: 9.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if snap.truncated {
                        Text(l10n.t("tail", "末尾切片"))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(showRawLog ? l10n.t("Structured", "结构化") : l10n.t("Raw", "原文")) {
                    showRawLog.toggle()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.accentColor)

                if let logPath = worker.sidecar?.logPath {
                    Button {
                        store.openInEditor(path: logPath)
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    showLogDrawer = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if isLoadingLog {
                ProgressView().controlSize(.mini).padding(.vertical, 6)
            } else if let snap = workerLogSnapshot, !snap.rawTail.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        if showRawLog {
                            Text(snap.rawTail)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.88))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .textSelection(.enabled)
                                .id("log-tail-anchor")
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(snap.entries) { entry in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(entry.kind.uppercased())
                                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(entry.isError ? Color.red : Color.secondary)
                                            .frame(width: 68, alignment: .leading)
                                        Text(entry.summary)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(entry.isError ? Color.red : Color.primary.opacity(0.9))
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                    }
                                    .id(entry.id)
                                }
                                Color.clear.frame(height: 1).id("log-tail-anchor")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .onAppear {
                        proxy.scrollTo("log-tail-anchor", anchor: .bottom)
                    }
                    .onChange(of: snap.entries.count) { _, _ in
                        proxy.scrollTo("log-tail-anchor", anchor: .bottom)
                    }
                }
                .frame(height: 136)
            } else {
                Text(l10n.t("No log output available.", "暂无日志文件输出。"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
    }

    private func channelLifecycleRow(_ ev: ChannelMessage) -> some View {
        let color: Color = switch ev.kind {
        case "killed", "interrupted": .orange
        case "done": .green
        case "turn_finished": ev.outcome == "error" ? .red : .green
        case "spawned", "turn_started": .blue
        default: .secondary
        }
        return HStack(spacing: 6) {
            Text("#\(ev.seq)")
                .font(.system(size: 9, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary.opacity(0.8))
                .frame(minWidth: 26, alignment: .trailing)
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
            Text(ev.kind)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
            Text(ev.text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(HUDVisuals.shortTime(ev.timestamp))
                .font(.system(size: 9, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary.opacity(0.8))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
    }

    private func channelMessageCard(_ msg: ChannelMessage, channel: ChannelInfo, l10n: L10n) -> some View {
        let isError = msg.kind == "error" || msg.kind == "undeliverable"
        let isWarning = msg.kind == "supervisor_warning"
        let accent: Color = isError ? .red : (isWarning ? .orange : .clear)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("#\(msg.seq)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(msg.by)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isError ? Color.red : Color.primary)
                if !msg.to.isEmpty {
                    Text("→ \(msg.to.joined(separator: ", "))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                }
                if isError || isWarning {
                    StatusPill(text: msg.kind, color: isError ? .red : .orange)
                }
                Spacer()
                Text(HUDVisuals.shortTime(msg.timestamp))
                    .font(.system(size: 9.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if !msg.text.isEmpty {
                CollapsibleMarkdownBox(
                    markdown: msg.text,
                    isChinese: l10n.isChinese,
                    maxCollapsedLines: 6,
                    maxCollapsedChars: 380,
                    linkContextId: msg.id,
                    onOpenURL: { url in
                        store.handleMarkdownLink(url, baseFilePath: channel.cwd)
                    }
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isError
                ? Color.red.opacity(0.09)
                : (isWarning ? Color.orange.opacity(0.09) : Color(nsColor: .controlBackgroundColor).opacity(0.55)),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(accent.opacity(isError || isWarning ? 0.35 : 0), lineWidth: 0.75)
        )
    }

    private func busComposerBar(channel: ChannelInfo, l10n: L10n) -> some View {
        let isBroadcast = draftTargetWorker.isEmpty
        return HStack(spacing: 6) {
            Menu {
                Button(l10n.t("Broadcast (\(channel.workers.count))", "广播 (\(channel.workers.count) 节点)")) {
                    draftTargetWorker = ""
                }
                if !channel.workers.isEmpty {
                    Divider()
                    ForEach(channel.workers) { worker in
                        Button("@\(worker.workerId)") {
                            draftTargetWorker = worker.workerId
                        }
                    }
                }
            } label: {
                Text(isBroadcast
                    ? l10n.t("Broadcast", "广播")
                    : "→ \(String(draftTargetWorker.prefix(12)))")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(isBroadcast && !channel.workers.isEmpty ? HUDVisuals.inkOrange : Color.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background((isBroadcast && !channel.workers.isEmpty ? HUDVisuals.inkOrange : Color.primary).opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            TextField(
                isBroadcast
                    ? l10n.t("Broadcast to all \(channel.workers.count) worker(s) in \(channel.name)…", "向 \(channel.name) 全部 \(channel.workers.count) 个节点广播…")
                    : l10n.t("Direct message to \(draftTargetWorker)…", "私信给 \(draftTargetWorker)…"),
                text: $draftMessage
            )
            .textFieldStyle(.plain)
            .font(.system(size: 11.5))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        isBroadcast && !channel.workers.isEmpty
                            ? HUDVisuals.inkOrange.opacity(0.45)
                            : Color(nsColor: .separatorColor).opacity(0.75),
                        lineWidth: 0.75
                    )
            )

            Button {
                let text = draftMessage
                let targets = draftTargetWorker.isEmpty ? [] : [draftTargetWorker]
                draftMessage = ""
                store.sendChannelMessage(channel: channel, toWorkers: targets, text: text, asSender: draftSender)
            } label: {
                Label(l10n.t("Send", "发送"), systemImage: "paperplane.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(PrimaryGateButtonStyle())
            .disabled(draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.runtime.isChannelActionRunning)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92))
    }
}
