import Foundation

// MARK: - Trellis Channel Schema Models
// Modeled directly after `Trellis/packages/core/src/channel/internal/store/{schema,events,worker-state,thread-state}.ts`.

public enum ChannelScope: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case project
    case global
}

public enum ChannelType: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case chat
    case forum
}

public enum ChannelInboxPolicy: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case explicitOnly
    case broadcastAndExplicit
}

public enum ChannelWorkerLifecycle: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case starting
    case running
    case done
    case error
    case killed
    case crashed

    public var isTerminal: Bool {
        switch self {
        case .done, .error, .killed, .crashed:
            return true
        case .starting, .running:
            return false
        }
    }
}

public enum ChannelWorkerActivity: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case idle
    case midTurn = "mid-turn"
}

public enum ChannelContextEntry: Sendable, Codable, Equatable, Hashable {
    case file(path: String)
    case raw(text: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case path
        case text
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .type)
        switch kind {
        case "file":
            self = .file(path: try c.decode(String.self, forKey: .path))
        case "raw":
            self = .raw(text: try c.decode(String.self, forKey: .text))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown channel context entry type: \(kind)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .file(let path):
            try c.encode("file", forKey: .type)
            try c.encode(path, forKey: .path)
        case .raw(let text):
            try c.encode("raw", forKey: .type)
            try c.encode(text, forKey: .text)
        }
    }
}

public struct ChannelWorkerSidecarInfo: Sendable, Codable, Equatable, Hashable {
    public var supervisorPid: Int?
    public var supervisorAlive: Bool?
    public var workerPid: Int?
    public var workerAlive: Bool?
    public var inboxCursor: Int?
    public var sessionId: String?
    public var threadId: String?
    public var logPath: String?
    public var logByteSize: UInt64?

    public init(
        supervisorPid: Int? = nil,
        supervisorAlive: Bool? = nil,
        workerPid: Int? = nil,
        workerAlive: Bool? = nil,
        inboxCursor: Int? = nil,
        sessionId: String? = nil,
        threadId: String? = nil,
        logPath: String? = nil,
        logByteSize: UInt64? = nil
    ) {
        self.supervisorPid = supervisorPid
        self.supervisorAlive = supervisorAlive
        self.workerPid = workerPid
        self.workerAlive = workerAlive
        self.inboxCursor = inboxCursor
        self.sessionId = sessionId
        self.threadId = threadId
        self.logPath = logPath
        self.logByteSize = logByteSize
    }
}

public struct ChannelWorkerLogEntry: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String
    public var kind: String
    public var summary: String
    public var detail: String?
    public var isError: Bool

    public init(
        id: String,
        kind: String,
        summary: String,
        detail: String? = nil,
        isError: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.detail = detail
        self.isError = isError
    }
}

public struct ChannelWorkerLogSnapshot: Sendable, Codable, Equatable, Hashable {
    public var entries: [ChannelWorkerLogEntry]
    public var rawTail: String
    public var byteSize: UInt64
    public var truncated: Bool

    public init(
        entries: [ChannelWorkerLogEntry] = [],
        rawTail: String = "",
        byteSize: UInt64 = 0,
        truncated: Bool = false
    ) {
        self.entries = entries
        self.rawTail = rawTail
        self.byteSize = byteSize
        self.truncated = truncated
    }
}

public struct ChannelWorkerState: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String { "\(channelName)::\(workerId)" }
    public var workerId: String
    public var channelName: String
    public var agent: String?
    public var provider: String?
    public var lifecycle: ChannelWorkerLifecycle
    public var activity: ChannelWorkerActivity
    public var activeTurnId: String?
    public var activeTurnStartedAt: Date?
    public var pendingMessageCount: Int
    public var inboxPolicy: ChannelInboxPolicy
    public var spawnedAt: Date?
    public var updatedAt: Date
    public var startedBy: String?
    public var exitCode: Int?
    public var signal: String?
    public var reason: String?
    public var lastError: String?
    public var idleSince: Date?
    public var lastSeq: Int
    public var pid: Int?
    public var injectedFiles: [String]
    public var injectedManifests: [String]
    public var completedTurnCount: Int
    public var lastTurnOutcome: String?
    public var lastTurnDurationMs: Int?
    public var latestProgressSummary: String?
    public var latestProgressAt: Date?
    public var supervisorWarning: String?
    public var sidecar: ChannelWorkerSidecarInfo?

    public var isTerminal: Bool { lifecycle.isTerminal }

    /// True only when events.jsonl projects a non-terminal worker whose recorded supervisor PID is dead.
    public var isGhostProcess: Bool {
        guard !isTerminal, let sidecar, sidecar.supervisorPid != nil else { return false }
        return sidecar.supervisorAlive == false
    }

    public init(
        workerId: String,
        channelName: String,
        agent: String? = nil,
        provider: String? = nil,
        lifecycle: ChannelWorkerLifecycle = .running,
        activity: ChannelWorkerActivity = .idle,
        activeTurnId: String? = nil,
        activeTurnStartedAt: Date? = nil,
        pendingMessageCount: Int = 0,
        inboxPolicy: ChannelInboxPolicy = .explicitOnly,
        spawnedAt: Date? = nil,
        updatedAt: Date = Date(),
        startedBy: String? = nil,
        exitCode: Int? = nil,
        signal: String? = nil,
        reason: String? = nil,
        lastError: String? = nil,
        idleSince: Date? = nil,
        lastSeq: Int = 0,
        pid: Int? = nil,
        injectedFiles: [String] = [],
        injectedManifests: [String] = [],
        completedTurnCount: Int = 0,
        lastTurnOutcome: String? = nil,
        lastTurnDurationMs: Int? = nil,
        latestProgressSummary: String? = nil,
        latestProgressAt: Date? = nil,
        supervisorWarning: String? = nil,
        sidecar: ChannelWorkerSidecarInfo? = nil
    ) {
        self.workerId = workerId
        self.channelName = channelName
        self.agent = agent
        self.provider = provider
        self.lifecycle = lifecycle
        self.activity = activity
        self.activeTurnId = activeTurnId
        self.activeTurnStartedAt = activeTurnStartedAt
        self.pendingMessageCount = pendingMessageCount
        self.inboxPolicy = inboxPolicy
        self.spawnedAt = spawnedAt
        self.updatedAt = updatedAt
        self.startedBy = startedBy
        self.exitCode = exitCode
        self.signal = signal
        self.reason = reason
        self.lastError = lastError
        self.idleSince = idleSince
        self.lastSeq = lastSeq
        self.pid = pid
        self.injectedFiles = injectedFiles
        self.injectedManifests = injectedManifests
        self.completedTurnCount = completedTurnCount
        self.lastTurnOutcome = lastTurnOutcome
        self.lastTurnDurationMs = lastTurnDurationMs
        self.latestProgressSummary = latestProgressSummary
        self.latestProgressAt = latestProgressAt
        self.supervisorWarning = supervisorWarning
        self.sidecar = sidecar
    }

    private enum CodingKeys: String, CodingKey {
        case workerId, channelName, agent, provider, lifecycle, activity
        case activeTurnId, activeTurnStartedAt, pendingMessageCount, inboxPolicy
        case spawnedAt, updatedAt, startedBy, exitCode, signal, reason, lastError
        case idleSince, lastSeq, pid, injectedFiles, injectedManifests
        case completedTurnCount, lastTurnOutcome, lastTurnDurationMs
        case latestProgressSummary, latestProgressAt, supervisorWarning, sidecar
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workerId = try c.decode(String.self, forKey: .workerId)
        channelName = try c.decode(String.self, forKey: .channelName)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        lifecycle = try c.decodeIfPresent(ChannelWorkerLifecycle.self, forKey: .lifecycle) ?? .running
        activity = try c.decodeIfPresent(ChannelWorkerActivity.self, forKey: .activity) ?? .idle
        activeTurnId = try c.decodeIfPresent(String.self, forKey: .activeTurnId)
        activeTurnStartedAt = try c.decodeIfPresent(Date.self, forKey: .activeTurnStartedAt)
        pendingMessageCount = try c.decodeIfPresent(Int.self, forKey: .pendingMessageCount) ?? 0
        inboxPolicy = try c.decodeIfPresent(ChannelInboxPolicy.self, forKey: .inboxPolicy) ?? .explicitOnly
        spawnedAt = try c.decodeIfPresent(Date.self, forKey: .spawnedAt)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        startedBy = try c.decodeIfPresent(String.self, forKey: .startedBy)
        exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
        signal = try c.decodeIfPresent(String.self, forKey: .signal)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        idleSince = try c.decodeIfPresent(Date.self, forKey: .idleSince)
        lastSeq = try c.decodeIfPresent(Int.self, forKey: .lastSeq) ?? 0
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        injectedFiles = try c.decodeIfPresent([String].self, forKey: .injectedFiles) ?? []
        injectedManifests = try c.decodeIfPresent([String].self, forKey: .injectedManifests) ?? []
        completedTurnCount = try c.decodeIfPresent(Int.self, forKey: .completedTurnCount) ?? 0
        lastTurnOutcome = try c.decodeIfPresent(String.self, forKey: .lastTurnOutcome)
        lastTurnDurationMs = try c.decodeIfPresent(Int.self, forKey: .lastTurnDurationMs)
        latestProgressSummary = try c.decodeIfPresent(String.self, forKey: .latestProgressSummary)
        latestProgressAt = try c.decodeIfPresent(Date.self, forKey: .latestProgressAt)
        supervisorWarning = try c.decodeIfPresent(String.self, forKey: .supervisorWarning)
        sidecar = try c.decodeIfPresent(ChannelWorkerSidecarInfo.self, forKey: .sidecar)
    }
}

public struct ChannelThread: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String { thread }
    public var thread: String
    public var title: String?
    public var status: String
    public var labels: [String]
    public var assignees: [String]
    public var description: String?
    public var summary: String?
    public var context: [ChannelContextEntry]
    public var openedAt: Date?
    public var updatedAt: Date?
    public var lastSeq: Int
    public var comments: Int
    public var aliases: [String]

    public init(
        thread: String,
        title: String? = nil,
        status: String = "open",
        labels: [String] = [],
        assignees: [String] = [],
        description: String? = nil,
        summary: String? = nil,
        context: [ChannelContextEntry] = [],
        openedAt: Date? = nil,
        updatedAt: Date? = nil,
        lastSeq: Int = 0,
        comments: Int = 0,
        aliases: [String] = []
    ) {
        self.thread = thread
        self.title = title
        self.status = status
        self.labels = labels
        self.assignees = assignees
        self.description = description
        self.summary = summary
        self.context = context
        self.openedAt = openedAt
        self.updatedAt = updatedAt
        self.lastSeq = lastSeq
        self.comments = comments
        self.aliases = aliases
    }
}

public struct ChannelMessage: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String { "\(channelName)#\(seq)" }
    public var channelName: String
    public var seq: Int
    public var timestamp: Date
    public var kind: String
    public var by: String
    public var to: [String]
    public var text: String
    public var thread: String?
    public var origin: String?
    public var threadAction: String?
    public var threadStatus: String?
    public var workerId: String?
    public var turnId: String?
    public var outcome: String?
    public var durationMs: Int?
    public var detailSummary: String?

    public var isLifecycleEvent: Bool {
        switch kind {
        case "spawned", "respawned", "killed", "turn_started", "turn_finished",
             "done", "interrupted", "interrupt_requested", "progress":
            return true
        default:
            return false
        }
    }

    public init(
        channelName: String,
        seq: Int,
        timestamp: Date,
        kind: String,
        by: String,
        to: [String] = [],
        text: String = "",
        thread: String? = nil,
        origin: String? = nil,
        threadAction: String? = nil,
        threadStatus: String? = nil,
        workerId: String? = nil,
        turnId: String? = nil,
        outcome: String? = nil,
        durationMs: Int? = nil,
        detailSummary: String? = nil
    ) {
        self.channelName = channelName
        self.seq = seq
        self.timestamp = timestamp
        self.kind = kind
        self.by = by
        self.to = to
        self.text = text
        self.thread = thread
        self.origin = origin
        self.threadAction = threadAction
        self.threadStatus = threadStatus
        self.workerId = workerId
        self.turnId = turnId
        self.outcome = outcome
        self.durationMs = durationMs
        self.detailSummary = detailSummary
    }

    private enum CodingKeys: String, CodingKey {
        case channelName, seq, timestamp, kind, by, to, text, thread, origin
        case threadAction, threadStatus, workerId, turnId, outcome, durationMs, detailSummary
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channelName = try c.decode(String.self, forKey: .channelName)
        seq = try c.decode(Int.self, forKey: .seq)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        kind = try c.decode(String.self, forKey: .kind)
        by = try c.decode(String.self, forKey: .by)
        to = try c.decodeIfPresent([String].self, forKey: .to) ?? []
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        thread = try c.decodeIfPresent(String.self, forKey: .thread)
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
        threadAction = try c.decodeIfPresent(String.self, forKey: .threadAction)
        threadStatus = try c.decodeIfPresent(String.self, forKey: .threadStatus)
        workerId = try c.decodeIfPresent(String.self, forKey: .workerId)
        turnId = try c.decodeIfPresent(String.self, forKey: .turnId)
        outcome = try c.decodeIfPresent(String.self, forKey: .outcome)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        detailSummary = try c.decodeIfPresent(String.self, forKey: .detailSummary)
    }
}

public struct ChannelInfo: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String { "\(projectKey)/\(name)" }
    public var name: String
    public var scope: ChannelScope
    public var projectKey: String
    public var dirPath: String
    public var type: ChannelType
    public var title: String?
    public var description: String?
    public var taskRef: String?
    public var cwd: String?
    public var labels: [String]
    public var context: [ChannelContextEntry]
    public var workers: [ChannelWorkerState]
    public var threads: [ChannelThread]
    public var recentMessages: [ChannelMessage]
    public var timelineEvents: [ChannelMessage]
    public var lastSeq: Int
    public var updatedAt: Date?

    public var activeWorkers: [ChannelWorkerState] {
        workers.filter { !$0.isTerminal }
    }

    public var liveRunningWorkers: [ChannelWorkerState] {
        workers.filter { !$0.isTerminal && !$0.isGhostProcess }
    }

    public var ghostWorkers: [ChannelWorkerState] {
        workers.filter(\.isGhostProcess)
    }

    public init(
        name: String,
        scope: ChannelScope = .project,
        projectKey: String,
        dirPath: String,
        type: ChannelType = .chat,
        title: String? = nil,
        description: String? = nil,
        taskRef: String? = nil,
        cwd: String? = nil,
        labels: [String] = [],
        context: [ChannelContextEntry] = [],
        workers: [ChannelWorkerState] = [],
        threads: [ChannelThread] = [],
        recentMessages: [ChannelMessage] = [],
        timelineEvents: [ChannelMessage] = [],
        lastSeq: Int = 0,
        updatedAt: Date? = nil
    ) {
        self.name = name
        self.scope = scope
        self.projectKey = projectKey
        self.dirPath = dirPath
        self.type = type
        self.title = title
        self.description = description
        self.taskRef = taskRef
        self.cwd = cwd
        self.labels = labels
        self.context = context
        self.workers = workers
        self.threads = threads
        self.recentMessages = recentMessages
        self.timelineEvents = timelineEvents
        self.lastSeq = lastSeq
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case name, scope, projectKey, dirPath, type, title, description, taskRef, cwd
        case labels, context, workers, threads, recentMessages, timelineEvents, lastSeq, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        scope = try c.decodeIfPresent(ChannelScope.self, forKey: .scope) ?? .project
        projectKey = try c.decode(String.self, forKey: .projectKey)
        dirPath = try c.decode(String.self, forKey: .dirPath)
        type = try c.decodeIfPresent(ChannelType.self, forKey: .type) ?? .chat
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        taskRef = try c.decodeIfPresent(String.self, forKey: .taskRef)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
        context = try c.decodeIfPresent([ChannelContextEntry].self, forKey: .context) ?? []
        workers = try c.decodeIfPresent([ChannelWorkerState].self, forKey: .workers) ?? []
        threads = try c.decodeIfPresent([ChannelThread].self, forKey: .threads) ?? []
        recentMessages = try c.decodeIfPresent([ChannelMessage].self, forKey: .recentMessages) ?? []
        timelineEvents = try c.decodeIfPresent([ChannelMessage].self, forKey: .timelineEvents) ?? []
        lastSeq = try c.decodeIfPresent(Int.self, forKey: .lastSeq) ?? 0
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}
