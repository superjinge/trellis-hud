import Foundation

// MARK: - Dynamic JSON Value

/// Type-safe, Sendable JSON value used for arbitrary `task.json` metadata (`meta`).
public enum AnyJSONValue: Sendable, Codable, Equatable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([AnyJSONValue])
    case object([String: AnyJSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AnyJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: AnyJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .bool(let value): return value ? "true" : "false"
        default: return nil
        }
    }
}

// MARK: - Project Info

public struct ProjectInfo: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var activeTaskCount: Int
    public var archivedTaskCount: Int
    public var lastActivity: Date?
    public var trellisVersion: String?

    public init(
        name: String,
        path: String,
        activeTaskCount: Int = 0,
        archivedTaskCount: Int = 0,
        lastActivity: Date? = nil,
        trellisVersion: String? = nil
    ) {
        self.name = name
        self.path = path
        self.activeTaskCount = activeTaskCount
        self.archivedTaskCount = archivedTaskCount
        self.lastActivity = lastActivity
        self.trellisVersion = trellisVersion
    }
}

/// Pure version drift comparison between a project's `.trellis/.version` and the installed global `trellis` CLI.
public enum TrellisVersionDrift: String, Sendable, Codable, Equatable, Hashable {
    case upToDate
    case outdated
    case ahead
    case differentChannel
    case unknown
}

public enum TrellisVersionComparator: Sendable {
    public static func compare(projectVersion: String?, cliVersion: String?) -> TrellisVersionDrift {
        guard let rawProject = projectVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              let rawCLI = cliVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawProject.isEmpty, !rawCLI.isEmpty,
              rawProject.lowercased() != "unknown" else {
            return .unknown
        }
        if rawProject == rawCLI {
            return .upToDate
        }
        guard let p = parse(rawProject), let c = parse(rawCLI) else {
            return .differentChannel
        }
        if p.core != c.core {
            return compareTuples(p.core, c.core) < 0 ? .outdated : .ahead
        }
        switch (p.prerelease, c.prerelease) {
        case (nil, nil):
            return .upToDate
        case (nil, .some):
            return .ahead
        case (.some, nil):
            return .outdated
        case (.some(let lp), .some(let rc)):
            let cmp = comparePrerelease(lp, rc)
            if cmp < 0 { return .outdated }
            if cmp > 0 { return .ahead }
            return .upToDate
        }
    }

    /// Extracts the final version token from `trellis --version` output (ignoring update banners).
    public static func extractVersion(from cliOutput: String) -> String? {
        let lines = cliOutput
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let pattern = #"^\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"#
        for line in lines.reversed() {
            if line.range(of: pattern, options: .regularExpression) != nil {
                return line
            }
        }
        return nil
    }

    private struct ParsedVersion {
        let core: (Int, Int, Int)
        let prerelease: String?
    }

    private static func parse(_ raw: String) -> ParsedVersion? {
        let trimmed = raw.hasPrefix("v") || raw.hasPrefix("V") ? String(raw.dropFirst()) : raw
        let withoutBuild = trimmed
            .split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? trimmed
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let rawCoreTokens = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard rawCoreTokens.count >= 2, rawCoreTokens.count <= 3 else { return nil }
        var coreTokens: [Int] = []
        coreTokens.reserveCapacity(rawCoreTokens.count)
        for token in rawCoreTokens {
            guard !token.isEmpty,
                  token.allSatisfy(\.isASCII),
                  token.allSatisfy(\.isNumber),
                  let value = Int(token) else {
                return nil
            }
            coreTokens.append(value)
        }
        let major = coreTokens[0]
        let minor = coreTokens[1]
        let patch = coreTokens.count >= 3 ? coreTokens[2] : 0
        if parts.count > 1 {
            guard !parts[1].isEmpty else { return nil }
            return ParsedVersion(core: (major, minor, patch), prerelease: String(parts[1]))
        }
        return ParsedVersion(core: (major, minor, patch), prerelease: nil)
    }

    private static func compareTuples(_ lhs: (Int, Int, Int), _ rhs: (Int, Int, Int)) -> Int {
        if lhs.0 != rhs.0 { return lhs.0 < rhs.0 ? -1 : 1 }
        if lhs.1 != rhs.1 { return lhs.1 < rhs.1 ? -1 : 1 }
        if lhs.2 != rhs.2 { return lhs.2 < rhs.2 ? -1 : 1 }
        return 0
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        let lParts = lhs.split(separator: ".").map(String.init)
        let rParts = rhs.split(separator: ".").map(String.init)
        for i in 0..<min(lParts.count, rParts.count) {
            let l = lParts[i]
            let r = rParts[i]
            if l == r { continue }
            if let li = Int(l), let ri = Int(r) {
                return li < ri ? -1 : 1
            }
            return l < r ? -1 : 1
        }
        if lParts.count != rParts.count {
            return lParts.count < rParts.count ? -1 : 1
        }
        return 0
    }
}

// MARK: - Task Subtasks (Canonical v0.7 String + Legacy Object)

public struct LegacySubtask: Sendable, Codable, Equatable, Hashable {
    public var name: String
    public var status: String?

    public init(name: String, status: String? = nil) {
        self.name = name
        self.status = status
    }
}

/// Supports both canonical Trellis v0.7 `subtasks: [String]` and legacy `[{name, status}]`.
public enum TaskSubtask: Sendable, Codable, Equatable, Hashable {
    case text(String)
    case legacy(LegacySubtask)

    public var name: String {
        switch self {
        case .text(let value): return value
        case .legacy(let item): return item.name
        }
    }

    public var status: String? {
        switch self {
        case .text: return nil
        case .legacy(let item): return item.status
        }
    }

    public var isCompleted: Bool {
        guard let status = status?.lowercased() else { return false }
        return status == "completed" || status == "done"
    }

    public init(from decoder: any Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let text = try? single.decode(String.self) {
            self = .text(text)
            return
        }
        let legacy = try single.decode(LegacySubtask.self)
        self = .legacy(legacy)
    }

    public func encode(to encoder: any Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try single.encode(text)
        case .legacy(let legacy):
            try single.encode(legacy)
        }
    }
}

// MARK: - Task Record (`task.json`)

/// Canonical Trellis `task.json` record with tolerant decoding for older partial records.
public struct TaskRecord: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var title: String
    public var description: String
    public var status: String
    public var devType: String?
    public var scope: String?
    public var package: String?
    public var priority: String
    public var creator: String?
    public var assignee: String?
    public var createdAt: String?
    public var completedAt: String?
    public var branch: String?
    public var baseBranch: String?
    public var startCommit: String?
    public var worktreePath: String?
    public var commit: String?
    public var prUrl: String?
    public var subtasks: [TaskSubtask]
    public var children: [String]
    public var parent: String?
    public var relatedFiles: [String]
    public var notes: String
    public var meta: [String: AnyJSONValue]
    public var workflow: String?

    public init(
        id: String,
        name: String? = nil,
        title: String = "",
        description: String = "",
        status: String = "planning",
        devType: String? = nil,
        scope: String? = nil,
        package: String? = nil,
        priority: String = "P2",
        creator: String? = nil,
        assignee: String? = nil,
        createdAt: String? = nil,
        completedAt: String? = nil,
        branch: String? = nil,
        baseBranch: String? = nil,
        startCommit: String? = nil,
        worktreePath: String? = nil,
        commit: String? = nil,
        prUrl: String? = nil,
        subtasks: [TaskSubtask] = [],
        children: [String] = [],
        parent: String? = nil,
        relatedFiles: [String] = [],
        notes: String = "",
        meta: [String: AnyJSONValue] = [:],
        workflow: String? = nil
    ) {
        self.id = id
        self.name = name ?? id
        self.title = title.isEmpty ? id : title
        self.description = description
        self.status = status
        self.devType = devType
        self.scope = scope
        self.package = package
        self.priority = priority
        self.creator = creator
        self.assignee = assignee
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.branch = branch
        self.baseBranch = baseBranch
        self.startCommit = startCommit
        self.worktreePath = worktreePath
        self.commit = commit
        self.prUrl = prUrl
        self.subtasks = subtasks
        self.children = children
        self.parent = parent
        self.relatedFiles = relatedFiles
        self.notes = notes
        self.meta = meta
        self.workflow = workflow
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case title
        case description
        case status
        case devType = "dev_type"
        case devTypeCamel = "devType"
        case scope
        case package
        case priority
        case creator
        case assignee
        case createdAt
        case createdAtSnake = "created_at"
        case completedAt
        case completedAtSnake = "completed_at"
        case branch
        case baseBranch = "base_branch"
        case baseBranchCamel = "baseBranch"
        case startCommit = "start_commit"
        case startCommitCamel = "startCommit"
        case worktreePath = "worktree_path"
        case worktreePathCamel = "worktreePath"
        case commit
        case prUrl = "pr_url"
        case prUrlCamel = "prUrl"
        case subtasks
        case children
        case parent
        case relatedFiles
        case relatedFilesSnake = "related_files"
        case notes
        case meta
        case workflow
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try c.decodeIfPresent(String.self, forKey: .id)
        let decodedName = try c.decodeIfPresent(String.self, forKey: .name)
        let resolvedId = decodedId ?? decodedName ?? ""
        self.id = resolvedId
        self.name = decodedName ?? resolvedId
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? resolvedId
        self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "planning"
        self.devType = try c.decodeIfPresent(String.self, forKey: .devType)
            ?? c.decodeIfPresent(String.self, forKey: .devTypeCamel)
        self.scope = try c.decodeIfPresent(String.self, forKey: .scope)
        self.package = try c.decodeIfPresent(String.self, forKey: .package)
        self.priority = try c.decodeIfPresent(String.self, forKey: .priority) ?? "P2"
        self.creator = try c.decodeIfPresent(String.self, forKey: .creator)
        self.assignee = try c.decodeIfPresent(String.self, forKey: .assignee)
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
            ?? c.decodeIfPresent(String.self, forKey: .createdAtSnake)
        self.completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt)
            ?? c.decodeIfPresent(String.self, forKey: .completedAtSnake)
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch)
        self.baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch)
            ?? c.decodeIfPresent(String.self, forKey: .baseBranchCamel)
        self.startCommit = try c.decodeIfPresent(String.self, forKey: .startCommit)
            ?? c.decodeIfPresent(String.self, forKey: .startCommitCamel)
        self.worktreePath = try c.decodeIfPresent(String.self, forKey: .worktreePath)
            ?? c.decodeIfPresent(String.self, forKey: .worktreePathCamel)
        self.commit = try c.decodeIfPresent(String.self, forKey: .commit)
        self.prUrl = try c.decodeIfPresent(String.self, forKey: .prUrl)
            ?? c.decodeIfPresent(String.self, forKey: .prUrlCamel)
        self.subtasks = (try? c.decodeIfPresent([TaskSubtask].self, forKey: .subtasks)) ?? []
        self.children = (try? c.decodeIfPresent([String].self, forKey: .children)) ?? []
        self.parent = try c.decodeIfPresent(String.self, forKey: .parent)
        self.relatedFiles = (try? c.decodeIfPresent([String].self, forKey: .relatedFiles))
            ?? (try? c.decodeIfPresent([String].self, forKey: .relatedFilesSnake))
            ?? []
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        self.meta = (try? c.decodeIfPresent([String: AnyJSONValue].self, forKey: .meta)) ?? [:]
        self.workflow = try c.decodeIfPresent(String.self, forKey: .workflow)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(title, forKey: .title)
        try c.encode(description, forKey: .description)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(devType, forKey: .devType)
        try c.encodeIfPresent(scope, forKey: .scope)
        try c.encodeIfPresent(package, forKey: .package)
        try c.encode(priority, forKey: .priority)
        try c.encodeIfPresent(creator, forKey: .creator)
        try c.encodeIfPresent(assignee, forKey: .assignee)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(completedAt, forKey: .completedAt)
        try c.encodeIfPresent(branch, forKey: .branch)
        try c.encodeIfPresent(baseBranch, forKey: .baseBranch)
        try c.encodeIfPresent(startCommit, forKey: .startCommit)
        try c.encodeIfPresent(worktreePath, forKey: .worktreePath)
        try c.encodeIfPresent(commit, forKey: .commit)
        try c.encodeIfPresent(prUrl, forKey: .prUrl)
        try c.encode(subtasks, forKey: .subtasks)
        try c.encode(children, forKey: .children)
        try c.encodeIfPresent(parent, forKey: .parent)
        try c.encode(relatedFiles, forKey: .relatedFiles)
        try c.encode(notes, forKey: .notes)
        try c.encode(meta, forKey: .meta)
        try c.encodeIfPresent(workflow, forKey: .workflow)
    }
}

// MARK: - Workflow Phase, Dynamic Workflow Definition, Checklists, Artifacts & Snapshot

/// Canonical Trellis task lifecycle phases:
/// `Plan (Phase 1) → Execute (Phase 2) → Finish (Phase 3) → Archive`.
public enum WorkflowPhase: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case plan
    case execute
    case finish
    case archive

    public var label: String {
        switch self {
        case .plan: return "Plan"
        case .execute: return "Execute"
        case .finish: return "Finish"
        case .archive: return "Archive"
        }
    }

    public var order: Int {
        switch self {
        case .plan: return 0
        case .execute: return 1
        case .finish: return 2
        case .archive: return 3
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "plan", "explore":
            self = .plan
        case "execute", "implement", "check":
            self = .execute
        case "finish":
            self = .finish
        case "archive":
            self = .archive
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown WorkflowPhase value: \(raw)"
            )
        }
    }
}

public enum WorkflowStepRequirement: String, Sendable, Codable, Equatable, Hashable {
    case required
    case optional
    case onDemand = "on_demand"
    case info
}

public enum WorkflowStepState: String, Sendable, Codable, Equatable, Hashable {
    case done
    case active
    case pending
    case optional
}

public struct WorkflowStepDefinition: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var detail: String?
    public var requirement: WorkflowStepRequirement
    public var isRepeatable: Bool

    public init(
        id: String,
        title: String,
        detail: String? = nil,
        requirement: WorkflowStepRequirement = .info,
        isRepeatable: Bool = false
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.requirement = requirement
        self.isRepeatable = isRepeatable
    }
}

public struct WorkflowPhaseDefinition: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String
    public var number: Int
    public var title: String
    public var mappedPhase: WorkflowPhase
    public var steps: [WorkflowStepDefinition]

    public init(
        id: String? = nil,
        number: Int,
        title: String,
        mappedPhase: WorkflowPhase,
        steps: [WorkflowStepDefinition] = []
    ) {
        self.id = id ?? "phase-\(number)"
        self.number = number
        self.title = title
        self.mappedPhase = mappedPhase
        self.steps = steps
    }
}

public struct WorkflowFrontmatterCapabilities: Sendable, Codable, Equatable, Hashable {
    public var requireContextManifests: Bool?
    public var requireBranchOnArchive: Bool?
    public var subagents: Bool?

    public init(
        requireContextManifests: Bool? = nil,
        requireBranchOnArchive: Bool? = nil,
        subagents: Bool? = nil
    ) {
        self.requireContextManifests = requireContextManifests
        self.requireBranchOnArchive = requireBranchOnArchive
        self.subagents = subagents
    }
}

public struct WorkflowDefinition: Sendable, Codable, Equatable, Hashable {
    public var id: String?
    public var sourcePath: String
    public var phases: [WorkflowPhaseDefinition]
    public var inProgressFlowSummary: String?
    public var isParsedFromFile: Bool
    public var warning: String?
    public var capabilities: WorkflowFrontmatterCapabilities

    /// Returns `true` when Phase 1 (`.plan`) requires context curation (`1.3`).
    /// Honors explicit frontmatter `require_context_manifests` first; otherwise fails safe to `true`
    /// if Phase 1 has no parsed steps, treats untagged `.info` step `1.3` as required, and only returns
    /// `false` when Phase 1 has parsed steps and omits `1.3` (or marks it optional/on-demand).
    public var requiresContextCuration: Bool {
        if let explicit = capabilities.requireContextManifests {
            return explicit
        }
        let planSteps = phases
            .filter { $0.mappedPhase == .plan }
            .flatMap(\.steps)
        guard !planSteps.isEmpty else { return true }
        return planSteps.contains {
            $0.id.lowercased() == "1.3" && $0.requirement != .optional && $0.requirement != .onDemand
        }
    }

    /// Returns `true` unless workflow frontmatter explicitly sets `require_branch_on_archive: false`.
    public var requiresBranchOnArchive: Bool {
        capabilities.requireBranchOnArchive ?? true
    }

    public init(
        id: String? = nil,
        sourcePath: String = ".trellis/workflow.md",
        phases: [WorkflowPhaseDefinition],
        inProgressFlowSummary: String? = nil,
        isParsedFromFile: Bool = false,
        warning: String? = nil,
        capabilities: WorkflowFrontmatterCapabilities = WorkflowFrontmatterCapabilities()
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.phases = phases
        self.inProgressFlowSummary = inProgressFlowSummary
        self.isParsedFromFile = isParsedFromFile
        self.warning = warning
        self.capabilities = capabilities
    }

    public static let canonicalFallback = WorkflowDefinition(
        id: nil,
        sourcePath: ".trellis/workflow.md",
        phases: [
            WorkflowPhaseDefinition(
                number: 1,
                title: "Plan",
                mappedPhase: .plan,
                steps: [
                    WorkflowStepDefinition(id: "1.0", title: "Create task", requirement: .required),
                    WorkflowStepDefinition(id: "1.1", title: "Requirement exploration", requirement: .required, isRepeatable: true),
                    WorkflowStepDefinition(id: "1.2", title: "Research", requirement: .optional, isRepeatable: true),
                    WorkflowStepDefinition(id: "1.3", title: "Configure context", requirement: .required),
                    WorkflowStepDefinition(id: "1.4", title: "Activate task", requirement: .required),
                ]
            ),
            WorkflowPhaseDefinition(
                number: 2,
                title: "Execute",
                mappedPhase: .execute,
                steps: [
                    WorkflowStepDefinition(id: "2.1", title: "Implement", requirement: .required, isRepeatable: true),
                    WorkflowStepDefinition(id: "2.2", title: "Quality check", requirement: .required, isRepeatable: true),
                    WorkflowStepDefinition(id: "2.3", title: "Rollback", requirement: .onDemand),
                ]
            ),
            WorkflowPhaseDefinition(
                number: 3,
                title: "Finish",
                mappedPhase: .finish,
                steps: [
                    WorkflowStepDefinition(id: "3.2", title: "Debug retrospective", requirement: .onDemand),
                    WorkflowStepDefinition(id: "3.3", title: "Spec update", requirement: .required),
                    WorkflowStepDefinition(id: "3.4", title: "Commit changes", requirement: .required),
                    WorkflowStepDefinition(id: "3.5", title: "Wrap-up reminder", requirement: .info),
                ]
            ),
        ],
        inProgressFlowSummary: nil,
        isParsedFromFile: false
    )
}

public struct ChecklistItem: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String
    public var text: String
    public var isCompleted: Bool
    public var sourceFile: String
    public var lineNumber: Int
    public var section: String?

    public init(
        id: String? = nil,
        text: String,
        isCompleted: Bool,
        sourceFile: String,
        lineNumber: Int,
        section: String? = nil
    ) {
        self.id = id ?? "\(sourceFile):\(lineNumber)"
        self.text = text
        self.isCompleted = isCompleted
        self.sourceFile = sourceFile
        self.lineNumber = lineNumber
        self.section = section
    }
}

public enum ContextEntryKind: String, Sendable, Codable, Equatable, Hashable {
    case spec
    case research
    case skill
    case other
}

public struct ContextManifestItem: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: String { "\(sourceManifest)::\(file)" }
    public var sourceManifest: String
    public var file: String
    public var reason: String
    public var kind: ContextEntryKind
    public var existsOnDisk: Bool
    public var resolvedPath: String

    public init(
        sourceManifest: String,
        file: String,
        reason: String,
        kind: ContextEntryKind,
        existsOnDisk: Bool,
        resolvedPath: String
    ) {
        self.sourceManifest = sourceManifest
        self.file = file
        self.reason = reason
        self.kind = kind
        self.existsOnDisk = existsOnDisk
        self.resolvedPath = resolvedPath
    }
}

public struct TaskArtifacts: Sendable, Codable, Equatable, Hashable {
    public var hasPrd: Bool
    public var hasDesign: Bool
    public var hasImplement: Bool
    public var hasImplContextManifest: Bool
    public var hasCheckContextManifest: Bool
    public var researchCount: Int
    public var implContextCount: Int
    public var checkContextCount: Int
    public var reportCount: Int
    public var documentPaths: [String]
    public var specRefs: [String]
    public var fileRefs: [String]
    public var prdRefs: [String]

    public init(
        hasPrd: Bool = false,
        hasDesign: Bool = false,
        hasImplement: Bool = false,
        hasImplContextManifest: Bool = false,
        hasCheckContextManifest: Bool = false,
        researchCount: Int = 0,
        implContextCount: Int = 0,
        checkContextCount: Int = 0,
        reportCount: Int = 0,
        documentPaths: [String] = [],
        specRefs: [String] = [],
        fileRefs: [String] = [],
        prdRefs: [String] = []
    ) {
        self.hasPrd = hasPrd
        self.hasDesign = hasDesign
        self.hasImplement = hasImplement
        self.hasImplContextManifest = hasImplContextManifest
        self.hasCheckContextManifest = hasCheckContextManifest
        self.researchCount = researchCount
        self.implContextCount = implContextCount
        self.checkContextCount = checkContextCount
        self.reportCount = reportCount
        self.documentPaths = documentPaths
        self.specRefs = specRefs
        self.fileRefs = fileRefs
        self.prdRefs = prdRefs
    }
}

public struct TaskSnapshot: Sendable, Codable, Equatable, Identifiable, Hashable {
    /// Stable identity key: `<projectPath>::<dir>`.
    public var id: String
    public var projectName: String
    public var projectPath: String
    /// Directory relative to `.trellis/tasks/` (e.g. `10-22-foo` or `archive/2026-10/10-22-foo`).
    public var dir: String
    public var archived: Bool
    public var record: TaskRecord
    public var phase: WorkflowPhase
    public var phaseWarning: String?
    public var workflowDefinition: WorkflowDefinition
    public var committedOnBranchCount: Int
    public var isTaskBranchClean: Bool?
    /// Normalized absolute path for `record.worktreePath` (resolved once off the UI render path).
    public var resolvedWorktreePath: String?
    /// Whether `resolvedWorktreePath` exists on disk as a directory (`nil` when no worktree is configured).
    public var worktreeExists: Bool?
    public var checklist: [ChecklistItem]
    public var progress: Double
    public var artifacts: TaskArtifacts
    public var excerpt: String
    public var mtime: Date
    public var activeSessionIds: [String]

    public var completedChecklistCount: Int {
        checklist.filter(\.isCompleted).count
    }

    public var totalChecklistCount: Int {
        checklist.count
    }

    public var isDone: Bool {
        archived || record.status == "completed" || record.status == "done"
    }

    public var taskDirectoryPath: String {
        let joined = (projectPath as NSString).appendingPathComponent(".trellis/tasks/\(dir)")
        return ConfigStore.normalizePath(joined)
    }

    /// Normalized worktree path only when verified to exist on disk during scanning.
    public var existingWorktreePath: String? {
        guard worktreeExists == true else { return nil }
        return resolvedWorktreePath
    }

    public init(
        projectName: String,
        projectPath: String,
        dir: String,
        archived: Bool = false,
        record: TaskRecord,
        phase: WorkflowPhase = .plan,
        phaseWarning: String? = nil,
        workflowDefinition: WorkflowDefinition = .canonicalFallback,
        committedOnBranchCount: Int = 0,
        isTaskBranchClean: Bool? = nil,
        resolvedWorktreePath: String? = nil,
        worktreeExists: Bool? = nil,
        checklist: [ChecklistItem] = [],
        progress: Double = 0.0,
        artifacts: TaskArtifacts = TaskArtifacts(),
        excerpt: String = "",
        mtime: Date = .distantPast,
        activeSessionIds: [String] = []
    ) {
        self.id = "\(projectPath)::\(dir)"
        self.projectName = projectName
        self.projectPath = projectPath
        self.dir = dir
        self.archived = archived
        self.record = record
        self.phase = phase
        self.phaseWarning = phaseWarning
        self.workflowDefinition = workflowDefinition
        self.committedOnBranchCount = committedOnBranchCount
        self.isTaskBranchClean = isTaskBranchClean
        self.resolvedWorktreePath = resolvedWorktreePath ?? ConfigStore.resolvePath(record.worktreePath, relativeTo: projectPath)
        self.worktreeExists = worktreeExists
        self.checklist = checklist
        self.progress = progress
        self.artifacts = artifacts
        self.excerpt = excerpt
        self.mtime = mtime
        self.activeSessionIds = activeSessionIds
    }
}

// MARK: - HUD Presentation & Config

public enum PresentationMode: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case notch
    case edgePill
}

public enum EdgeAnchor: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case left
    case right
    case bottomRight
    case bottomLeft
}

public enum AppLanguage: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case system
    case zhHans = "zh-Hans"
    case en
}

/// Compatible with `~/.config/trellis-card/config.json` plus new native HUD preferences.
public struct HUDConfig: Sendable, Codable, Equatable {
    public var roots: [String]
    public var dynamicProjects: [String]
    public var initialized: Bool
    public var alwaysOnTop: Bool
    public var wslDistro: String?
    public var presentationMode: PresentationMode
    public var edgeAnchor: EdgeAnchor
    public var edgeVerticalRatio: Double
    public var autoFollowFocus: Bool
    public var showArchived: Bool
    public var selectedProjectPath: String?
    public var launchAtLogin: Bool
    public var language: AppLanguage

    public init(
        roots: [String] = [],
        dynamicProjects: [String] = [],
        initialized: Bool = false,
        alwaysOnTop: Bool = true,
        wslDistro: String? = nil,
        presentationMode: PresentationMode = .notch,
        edgeAnchor: EdgeAnchor = .right,
        edgeVerticalRatio: Double = 0.35,
        autoFollowFocus: Bool = true,
        showArchived: Bool = false,
        selectedProjectPath: String? = nil,
        launchAtLogin: Bool = false,
        language: AppLanguage = .system
    ) {
        self.roots = roots
        self.dynamicProjects = dynamicProjects
        self.initialized = initialized
        self.alwaysOnTop = alwaysOnTop
        self.wslDistro = wslDistro
        self.presentationMode = presentationMode
        self.edgeAnchor = edgeAnchor
        self.edgeVerticalRatio = edgeVerticalRatio
        self.autoFollowFocus = autoFollowFocus
        self.showArchived = showArchived
        self.selectedProjectPath = selectedProjectPath
        self.launchAtLogin = launchAtLogin
        self.language = language
    }

    private enum CodingKeys: String, CodingKey {
        case roots
        case dynamicProjects
        case initialized
        case alwaysOnTop
        case wslDistro
        case presentationMode
        case edgeAnchor
        case edgeVerticalRatio
        case autoFollowFocus
        case showArchived
        case selectedProjectPath
        case launchAtLogin
        case language
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.roots = try c.decodeIfPresent([String].self, forKey: .roots) ?? []
        self.dynamicProjects = try c.decodeIfPresent([String].self, forKey: .dynamicProjects) ?? []
        self.initialized = try c.decodeIfPresent(Bool.self, forKey: .initialized) ?? false
        self.alwaysOnTop = try c.decodeIfPresent(Bool.self, forKey: .alwaysOnTop) ?? true
        self.wslDistro = try c.decodeIfPresent(String.self, forKey: .wslDistro)
        self.presentationMode = try c.decodeIfPresent(PresentationMode.self, forKey: .presentationMode) ?? .notch
        self.edgeAnchor = try c.decodeIfPresent(EdgeAnchor.self, forKey: .edgeAnchor) ?? .right
        self.edgeVerticalRatio = try c.decodeIfPresent(Double.self, forKey: .edgeVerticalRatio) ?? 0.35
        self.autoFollowFocus = try c.decodeIfPresent(Bool.self, forKey: .autoFollowFocus) ?? true
        self.showArchived = try c.decodeIfPresent(Bool.self, forKey: .showArchived) ?? false
        self.selectedProjectPath = try c.decodeIfPresent(String.self, forKey: .selectedProjectPath)
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        self.language = (try? c.decodeIfPresent(AppLanguage.self, forKey: .language)) ?? .system
    }
}

/// Width of each wing beside the hardware camera cutout, in points.
public enum NotchEarWidth: Sendable {
    public static let defaultPoints: Double = 96
    public static let minimumPoints: Double = 72
    public static let maximumPoints: Double = 160

    public static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return defaultPoints }
        return min(max(value, minimumPoints), maximumPoints)
    }
}

/// Collapsed Notch HUD cutout. Hardware screens use the camera hole; others get a simulated top-center notch.
public enum NotchHUDMetrics: Sendable {
    public static let simulatedCutoutWidth: Double = 180
    public static let minimumHeight: Double = 32

    public static func cutout(
        hasHardwareNotch: Bool,
        hardwareWidth: Double,
        hardwareHeight: Double
    ) -> (width: Double, height: Double) {
        if hasHardwareNotch {
            return (hardwareWidth, max(hardwareHeight, minimumHeight))
        }
        return (simulatedCutoutWidth, minimumHeight)
    }
}

/// Messages posted by the offscreen mermaid page. A mismatched token is ignored so a timed-out
/// render cannot complete the next diagram.
public enum MermaidRenderSignal: Equatable, Sendable {
    case ready
    case diagram(width: Double, height: Double)
    case failed(String)
    case ignore
}

public enum MermaidRenderSignalParser {
    public static func parse(
        type: String,
        width: Double,
        height: Double,
        message: String,
        token: Int,
        activeToken: Int
    ) -> MermaidRenderSignal {
        if type == "ready" {
            return .ready
        }
        guard token == activeToken else { return .ignore }
        switch type {
        case "size":
            guard width >= 24, height >= 24 else { return .failed("empty diagram") }
            return .diagram(width: width, height: height)
        case "error":
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(trimmed.isEmpty ? "render failed" : trimmed)
        default:
            return .ignore
        }
    }
}
