import Foundation
import Observation
import TrellisCore

/// Structured result of ingesting a hook event so `HUDStore` can apply cross-domain follow-ups cleanly.
public struct HookEventOutcome: Sendable {
    public let applied: Bool
    public let normalizedProject: String
    public let attentionSession: AgentSessionState?
}

/// Owns live runtime session registry, focus snapshot, activity history, and channel state.
@Observable
@MainActor
public final class HUDRuntimeStore {
    public var focusSnapshot: FocusSnapshot = FocusSnapshot()
    public var activeSessions: [AgentSessionState] = []
    public var recentActivities: [ActivityEntry] = []
    public var channels: [ChannelInfo] = []
    public var selectedChannelId: String?
    public var focusedWorkerId: String?
    public var focusedThreadId: String?
    public var isChannelActionRunning: Bool = false

    private let provider: HUDDataProvider
    private var sessionRegistry: SessionRegistry = SessionRegistry()
    private var alertedSessionTimestamps: [String: Date] = [:]
    private var channelRefreshTask: Task<Void, Never>?
    private var currentFocusKey: String?
    private var currentFocusAcquiredAt: Date?

    private static let maxActivityHistory = 60

    public init(provider: HUDDataProvider) {
        self.provider = provider
    }

    // MARK: Derived Live State

    public var selectedChannel: ChannelInfo? {
        if let id = selectedChannelId, let match = channels.first(where: { $0.id == id }) {
            return match
        }
        return channels.first
    }

    public var attentionSessions: [AgentSessionState] {
        activeSessions.filter { $0.status.isAttentionRequired }
    }

    public var attentionCount: Int {
        attentionSessions.count
    }

    public var activeAgentCount: Int {
        activeSessions.filter { $0.status == .working || $0.status.isAttentionRequired }.count
    }

    /// Counts live, non-terminal, non-ghost channel workers actively executing a turn (`mid-turn`).
    public func liveChannelWorkerCount(projectPath: String? = nil) -> Int {
        let bucket = projectPath.map { ChannelReader.projectKey(for: $0) }
        return channels.reduce(0) { acc, ch in
            if let bucket, ch.scope != .global, ch.projectKey != bucket {
                return acc
            }
            let running = ch.workers.filter { !$0.isTerminal && !$0.isGhostProcess && $0.lifecycle == .running && $0.activity == .midTurn }
            return acc + running.count
        }
    }

    public func ghostChannelWorkerCount(projectPath: String? = nil) -> Int {
        let bucket = projectPath.map { ChannelReader.projectKey(for: $0) }
        return channels.reduce(0) { acc, ch in
            if let bucket, ch.scope != .global, ch.projectKey != bucket {
                return acc
            }
            return acc + ch.ghostWorkers.count
        }
    }

    public func selectChannel(_ id: String?) {
        guard selectedChannelId != id else { return }
        selectedChannelId = id
        focusedWorkerId = nil
        focusedThreadId = nil
    }

    public func applyChannels(_ latest: [ChannelInfo], ensureSelection: Bool = false) {
        if channels != latest {
            channels = latest
        }
        if ensureSelection,
           selectedChannelId == nil || !latest.contains(where: { $0.id == selectedChannelId }) {
            selectedChannelId = latest.first?.id
            focusedWorkerId = nil
            focusedThreadId = nil
        }
        if let ch = selectedChannel {
            if let fid = focusedWorkerId, !ch.workers.contains(where: { $0.workerId == fid }) {
                focusedWorkerId = nil
            }
            if let tid = focusedThreadId, !ch.threads.contains(where: { $0.thread == tid }) {
                focusedThreadId = nil
            }
        }
    }

    public func loadWorkerLog(channel: ChannelInfo, workerId: String) async -> ChannelWorkerLogSnapshot {
        let currentProvider = provider
        let dirPath = channel.dirPath
        return await Task.detached(priority: .userInitiated) {
            currentProvider.loadWorkerLog(dirPath, workerId)
        }.value
    }

    public func refreshChannelsOnly() {
        channelRefreshTask?.cancel()
        let currentProvider = provider
        channelRefreshTask = Task { [weak self] in
            let latest = await Task.detached(priority: .utility) {
                currentProvider.scanChannels()
            }.value
            guard !Task.isCancelled, let self else { return }
            self.applyChannels(latest, ensureSelection: true)
        }
    }

    // MARK: Hook Event Ingestion & Pruning

    public func ingestHookEvent(
        _ event: HookEvent,
        normalizedProject: String,
        activeTasks: [TaskSnapshot],
        selectedTaskId: String?
    ) -> HookEventOutcome {
        var normalizedEvent = event
        normalizedEvent.project = normalizedProject

        let applied = sessionRegistry.apply(normalizedEvent)
        guard applied else {
            return HookEventOutcome(applied: false, normalizedProject: normalizedProject, attentionSession: nil)
        }

        rebuildSessionSnapshot(activeTasks: activeTasks, selectedTaskId: selectedTaskId)

        var alertSession: AgentSessionState?
        if let session = activeSessions.first(where: { $0.sessionId == normalizedEvent.sessionId }),
           session.status.isAttentionRequired {
            let eventDate = session.updatedAt
            if let lastAlert = alertedSessionTimestamps[session.sessionId] {
                if eventDate.timeIntervalSince(lastAlert) > 5 {
                    alertedSessionTimestamps[session.sessionId] = eventDate
                    alertSession = session
                }
            } else {
                alertedSessionTimestamps[session.sessionId] = eventDate
                alertSession = session
            }
        }

        return HookEventOutcome(
            applied: true,
            normalizedProject: normalizedProject,
            attentionSession: alertSession
        )
    }

    @discardableResult
    public func pruneStaleSessions(
        now: Date = Date(),
        activeTasks: [TaskSnapshot],
        selectedTaskId: String?
    ) -> Bool {
        let before = sessionRegistry.allSessionsSorted()
        sessionRegistry.prune(now: now)
        let after = sessionRegistry.allSessionsSorted()
        let liveIds = Set(after.map(\.sessionId))
        alertedSessionTimestamps = alertedSessionTimestamps.filter { liveIds.contains($0.key) }
        guard before != after else { return false }
        rebuildSessionSnapshot(activeTasks: activeTasks, selectedTaskId: selectedTaskId, now: now)
        return true
    }

    public func rebuildSessionSnapshot(
        activeTasks: [TaskSnapshot],
        selectedTaskId: String?,
        now: Date = Date()
    ) {
        let acquiredAt = (currentFocusKey == selectedTaskId) ? currentFocusAcquiredAt : nil
        let snapshot = FocusEngine.buildFocusSnapshot(
            tasks: activeTasks,
            registry: sessionRegistry,
            previousFocusKey: selectedTaskId,
            now: now,
            focusAcquiredAt: acquiredAt
        )
        if currentFocusKey != snapshot.focusedTaskKey {
            currentFocusKey = snapshot.focusedTaskKey
            currentFocusAcquiredAt = (snapshot.focusedTaskKey != nil) ? now : nil
        }
        let nextActivities = Array(snapshot.recentActivities.prefix(Self.maxActivityHistory))
        if activeSessions != snapshot.activeSessions {
            activeSessions = snapshot.activeSessions
        }
        if recentActivities != nextActivities {
            recentActivities = nextActivities
        }
        if focusSnapshot.focusedTaskKey != snapshot.focusedTaskKey
            || focusSnapshot.focusedProjectPath != snapshot.focusedProjectPath
            || focusSnapshot.focusedSessionId != snapshot.focusedSessionId
            || focusSnapshot.status != snapshot.status
            || focusSnapshot.attentionCount != snapshot.attentionCount
            || focusSnapshot.activeSessions != snapshot.activeSessions
            || focusSnapshot.recentActivities != snapshot.recentActivities {
            focusSnapshot = snapshot
        }
    }
}
